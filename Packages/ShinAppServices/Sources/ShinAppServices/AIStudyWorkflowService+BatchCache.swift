import Foundation
import ShinAIProvider
import ShinAppleData
import ShinAppleKit

/// 批次缓存单行结果：保存有效生成文本，或记录 AI 跳过 / 与原文相同原因。
struct CachedBatchLineResult: Codable, Equatable, Sendable {
    let text: String
    let skipReason: LyricSkipReason?

    var isValid: Bool {
        AIStudyWorkflowService.normalizedNonEmpty(text) != nil || skipReason != nil
    }
}

// 单次预览冻结服务配置与输入语言；缓存键不含凭据和时间轴。
struct AIStudyBatchCacheContext {
    let documentID: UUID
    let sourceLanguage: String?
    let task: AIStudyBatchTaskKind
    let configuration: AIConfiguration

    func key(for batch: [LyricLine], isProjectionIndex: Bool = false) -> String {
        let taskName: String
        let option: String
        switch task {
        case .pronunciation(let style):
            taskName = "batchPronunciation"
            option = style.rawValue
        case .translation:
            taskName = "batchTranslation"
            option = configuration.preferredTargetLanguage
        }
        let inputs = [isProjectionIndex ? "projectionIndex" : "requestedLines",
                      documentID.uuidString, option, sourceLanguage ?? "自动识别"]
            + batch.flatMap { [$0.id.uuidString, $0.text] }
        return AIStudyCacheKey.make(task: taskName, configuration: configuration, inputs: inputs)
    }
}

struct BatchFetchRequest {
    let missing: [LyricLine]
    let projectionKey: String
    let context: AIStudyBatchCacheContext
    let refreshCache: AIStudyPreviewCache?
    let apiKey: String?
    let cacheGeneration: UUID?
}

extension AIStudyWorkflowService {
    func loadCachedBatchResult(
        for batch: [LyricLine],
        group: [LyricLine],
        projectionKey: String,
        context: AIStudyBatchCacheContext,
        refreshCache: AIStudyPreviewCache?
    ) async -> [UUID: CachedBatchLineResult] {
        let ids = Set(batch.map(\.id))
        let key = context.key(for: batch)
        let exact = await cachedBatch(for: ids, key: key, documentID: context.documentID, from: refreshCache)
        var batchResult = exact ?? [:]
        if refreshCache == nil {
            let projected = await projectedResults(
                for: ids, from: group, key: projectionKey, exact: exact, context: context
            )
            batchResult.merge(projected) { _, newer in newer }
        }
        return batchResult
    }

    func fetchAndCacheBatch(_ request: BatchFetchRequest) async throws -> [UUID: CachedBatchLineResult] {
        try Self.checkCancellation()
        let pairs = try await fetchBatch(
            batch: request.missing,
            task: request.context.task,
            sourceLanguage: request.context.sourceLanguage,
            configuration: request.context.configuration,
            apiKey: request.apiKey
        )
        try Self.checkCancellation()
        let validated = Self.validatedItems(pairs, for: request.missing, task: request.context.task)
        if validated.count == request.missing.count,
           let payload = try? JSONEncoder().encode(validated) {
            let resultKey = request.context.key(for: request.missing)
            let inputIDs = Set(request.missing.map(\.id))
            await request.refreshCache?.save(payload, for: resultKey)
            await saveBatch(
                payload,
                inputIDs: inputIDs,
                keys: (resultKey, request.projectionKey),
                documentID: request.context.documentID,
                generation: request.cacheGeneration
            )
        }
        return validated
    }

    private func cachePayload(key: String, documentID: UUID, from session: AIStudyPreviewCache? = nil) async -> Data? {
        if let cache = session ?? draftCache {
            return await cache.payload(for: key)
        }
        return try? await store.aiStudyCachePayload(documentID: documentID, key: key)
    }

    func cachedBatch(
        for ids: Set<UUID>, key: String, documentID: UUID, from session: AIStudyPreviewCache? = nil
    ) async -> [UUID: CachedBatchLineResult]? {
        guard let payload = await cachePayload(key: key, documentID: documentID, from: session),
              let result = try? JSONDecoder().decode([UUID: CachedBatchLineResult].self, from: payload),
              Set(result.keys) == ids,
              result.values.allSatisfy(\.isValid) else { return nil }
        return result
    }

    /// 候选行可来自多次请求。每行指向最近一次完整响应的输入，已写入的行不会取预览候选。
    private struct BatchProjection: Codable {
        let inputIDs: Set<UUID>
        var candidateIDs: Set<UUID>
    }

    func projectedResults(
        for ids: Set<UUID>,
        from group: [LyricLine],
        key: String,
        exact: [UUID: CachedBatchLineResult]?,
        context: AIStudyBatchCacheContext
    ) async -> [UUID: CachedBatchLineResult] {
        let indexPayload = await cachePayload(key: key, documentID: context.documentID)
        let projections = Self.batchProjections(from: indexPayload)
        var resolved: [UUID: CachedBatchLineResult] = [:]
        for projection in projections {
            let candidateIDs = ids.intersection(projection.candidateIDs)
            guard !candidateIDs.isEmpty, !Task.isCancelled else { continue }
            let previousInput = group.filter { projection.inputIDs.contains($0.id) }
            guard previousInput.count == projection.inputIDs.count else { continue }
            let cached: [UUID: CachedBatchLineResult]?
            if projection.inputIDs == ids, let exact {
                cached = exact
            } else {
                let resultKey = context.key(for: previousInput)
                cached = await cachedBatch(for: projection.inputIDs, key: resultKey, documentID: context.documentID)
            }
            for lineID in candidateIDs {
                resolved[lineID] = cached?[lineID]
            }
        }
        return resolved
    }

    private static func batchProjections(from payload: Data?) -> [BatchProjection] {
        guard let payload, let projections = try? JSONDecoder().decode([BatchProjection].self, from: payload) else { return [] }
        return projections
    }

    func saveBatch(
        _ data: Data, inputIDs: Set<UUID>, keys: (batch: String, index: String), documentID: UUID, generation: UUID?
    ) async {
        let updateIndex: @Sendable (Data?) -> Data? = { payload in
            var projections = Self.batchProjections(from: payload)
            // 一行只留一个最新候选，每组至多保留与原文行数相同的指向。
            for index in projections.indices {
                projections[index].candidateIDs.subtract(inputIDs)
            }
            projections.removeAll { $0.candidateIDs.isEmpty }
            projections.append(BatchProjection(inputIDs: inputIDs, candidateIDs: inputIDs))
            return try? JSONEncoder().encode(projections)
        }
        if let draftCache {
            await draftCache.saveBatch(data, key: keys.batch, indexKey: keys.index, generation: generation, updateIndex: updateIndex)
        } else if let generation {
            try? await store.saveAIStudyCacheBatch(
                data, documentID: documentID, keys: keys, generation: generation, updateIndex: updateIndex
            )
        }
    }
}
