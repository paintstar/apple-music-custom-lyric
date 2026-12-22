import Foundation
import Testing
import ShinAppleKit
@testable import ShinAppleData

// Backup v4 测试套件：
// 1) v1 / v2 / v3 历史备份向后兼容无损导入；
// 2) v4 确定性全字段往返（.ttml / .qrc / .krc / .yrc / .lrc + endMs / wordSpans / agentId /
//    isBackground / parentLineId + 学习注记 + 生词本）与并发解析安全；
// 3) 拒绝矩阵（schemaVersion=5、非法 wordSpan 各类边界、maxWordSpansPerLine /
//    maxTotalWordSpans 超限、导出与恢复超 maxBytes 一致拒绝）；
// 4) exportPreOpenBackup 紧凑快照解析恢复与超限 soft-fail；
// 5) 旧版 v0.1.9 结构体解码新版 payload 兼容性边界核验。

@Suite("Backup v4：模型、往返、快照与兼容性")
struct BackupV4Tests {

    @Test("v4 常量与默认容量上限配置正确")
    func v4SchemaVersionAndStandardLimits() {
        #expect(BackupFile.currentSchemaVersion == 4)
        #expect(BackupFile.oldestSupportedSchemaVersion == 1)
        #expect(BackupLimits.standard.maxBytes == 32 * 1024 * 1024)
        #expect(BackupLimits.standard.maxWordSpansPerLine == 1_000)
        #expect(BackupLimits.standard.maxTotalWordSpans == 500_000)
    }

    @Test("v1 / v2 / v3 历史备份向后兼容解析并无损导入")
    func backwardCompatibleWithV1V2AndV3Backups() async throws {
        let dir = try TestEnv.makeTempDirectory()
        defer { TestEnv.cleanup(dir) }
        let store = try TestEnv.makeStore(dir)
        let ts = Fixture.fixedTimestamp

        let doc1 = UUID()
        let v1Data = BackupV4Fixture.makeHistoricalBackupJSON(
            schemaVersion: 1, documentId: doc1, lineId: UUID(),
            bindingJSON: """
            {"trackKey": "apple-music:catalog:us:70001",
             "track": {"storefront": "us", "catalogSongId": "70001"},
             "lyricDocumentId": "\(doc1)", "userDelayMs": 0, "updatedAt": "\(ts)"}
            """
        )

        let doc2 = UUID()
        let pid2 = "00112233445566AA"
        let v2Data = BackupV4Fixture.makeHistoricalBackupJSON(
            schemaVersion: 2, documentId: doc2, lineId: UUID(),
            bindingJSON: """
            {"trackKey": "\(SongBinding.trackKey(persistentID: pid2))", "persistentId": "\(pid2)",
             "lyricDocumentId": "\(doc2)", "userDelayMs": -100, "updatedAt": "\(ts)"}
            """
        )

        let (doc3, line3, entry3, occ3, pid3) = (UUID(), UUID(), UUID(), UUID(), "FFEEDDCCBBAA0099")
        let v3Data = BackupV4Fixture.makeHistoricalBackupJSON(
            schemaVersion: 3, documentId: doc3, lineId: line3,
            bindingJSON: """
            {"trackKey": "\(SongBinding.trackKey(persistentID: pid3))", "persistentId": "\(pid3)",
             "lyricDocumentId": "\(doc3)", "userDelayMs": 50, "updatedAt": "\(ts)"}
            """,
            lineExtraJSON: """
            , "pronunciation": {"style": "romaji", "text": "rekishi",
              "source": {"kind": "manual"}, "needsReview": false},
              "studyNote": {"grammarSummary": "v3 历史学习笔记",
              "source": {"kind": "manual"}, "needsReview": false, "updatedAt": "\(ts)"}
            """,
            rootExtraJSON: """
            , "vocabularyEntries": [{
              "id": "\(entry3)", "surface": "歴史", "lemma": "歴史", "language": "ja",
              "generalMeaning": "历史", "examples": [], "mastery": "learning",
              "createdAt": "\(ts)", "updatedAt": "\(ts)"
            }],
            "vocabularyOccurrences": [{
              "id": "\(occ3)", "entryId": "\(entry3)", "lyricDocumentId": "\(doc3)",
              "lineId": "\(line3)", "utf16Location": 0, "utf16Length": 2,
              "surfaceInLine": "歴史", "contextualMeaning": "历史版本",
              "lineTextSnapshot": "历史版本测试歌词", "createdAt": "\(ts)"
            }]
            """
        )

        for (expectedVersion, rawData) in [(1, v1Data), (2, v2Data), (3, v3Data)] {
            let parsed = try store.parseBackup(rawData)
            #expect(parsed.warnings.isEmpty)
            #expect(parsed.file.schemaVersion == expectedVersion)
            try await store.importBackup(parsed)
        }

        for id in [doc1, doc2, doc3] {
            let line = try #require(try await store.document(id: id)?.lines.first)
            #expect(line.endMs == nil)
            #expect(line.wordSpans == nil)
            #expect(line.agentId == nil)
            #expect(line.isBackground == nil)
            #expect(line.parentLineId == nil)
        }
        #expect(try await store.document(id: doc3)?.lines.first?.studyNote?.grammarSummary == "v3 历史学习笔记")
        #expect(try await store.allVocabularyEntries().map(\.id) == [entry3])
        #expect(try await store.allVocabularyOccurrences().map(\.id) == [occ3])
    }

    @Test("v4 确定性全字段往返（含 .ttml/.qrc/.krc/.lrc、逐字与声部、生词本及后台并发解析）")
    func v4DeterministicFullFieldRoundTrip() async throws {
        let dirA = try TestEnv.makeTempDirectory()
        defer { TestEnv.cleanup(dirA) }
        let dirB = try TestEnv.makeTempDirectory()
        defer { TestEnv.cleanup(dirB) }

        let storeA = try TestEnv.makeStore(dirA)
        let seeded = try await BackupV4Fixture.seedRichLibrary(in: storeA)

        let exportData = try await storeA.exportBackup(at: Fixture.fixedDate)
        let exported = try JSONDecoder().decode(BackupFile.self, from: exportData)
        #expect(exported.schemaVersion == 4)
        #expect(exported.documents.count == 4)

        // 验证 BackupParser.parse 可安全脱离 @MainActor 在后台线程独立解析。
        let parsed = try await Task.detached { try BackupParser.parse(exportData, configuration: .standard) }.value
        #expect(parsed.warnings.isEmpty)

        let storeB = try TestEnv.makeStore(dirB)
        try await storeB.importBackup(parsed)

        #expect(try await storeB.allDocuments() == (try await storeA.allDocuments()))
        #expect(try await storeB.allBindings() == (try await storeA.allBindings()))
        #expect(try await storeB.allVocabularyEntries() == [seeded.entry])
        #expect(try await storeB.allVocabularyOccurrences() == [seeded.occurrence])

        let ttmlRestored = try #require(try await storeB.document(id: seeded.documents[0].id))
        #expect(ttmlRestored.sourceFormat == .ttml)
        #expect(ttmlRestored.lines[0].endMs == 2_500)
        #expect(ttmlRestored.lines[0].wordSpans?.count == 3)
        #expect(ttmlRestored.lines[0].agentId == "v1")
        #expect(ttmlRestored.lines[1].isBackground == true)
        #expect(ttmlRestored.lines[1].parentLineId == ttmlRestored.lines[0].id)

        // 相同 Date 再次导出字节完全一致（确定性输出）。
        let exportB = try await storeB.exportBackup(at: Fixture.fixedDate)
        #expect(exportB == exportData)

        // wordSpan 含未知键时产出精确路径 warning，白名单字段仍无损解析。
        let patched = try BackupV4Fixture.patchJSON(exportData) { root in
            var docs = root["documents"] as? [[String: Any]] ?? []
            if let docIndex = docs.firstIndex(where: { ($0["sourceFormat"] as? String) == "ttml" }),
               var lines = docs[docIndex]["lines"] as? [[String: Any]],
               var spans = lines[0]["wordSpans"] as? [[String: Any]] {
                spans[0]["pitchHz"] = 440
                lines[0]["wordSpans"] = spans
                docs[docIndex]["lines"] = lines
                root["documents"] = docs
            }
        }
        let parsedWithWarning = try storeB.parseBackup(patched)
        #expect(parsedWithWarning.warnings.contains { warning in
            if case let .unknownKey(path, key) = warning {
                return path.hasSuffix(".lines[0].wordSpans[0]") && key == "pitchHz"
            }
            return false
        })
    }

    @Test("v4 确定性往返：.yrc 文档（含 wordSpans / endMs / translations / pronunciation）")
    func v4DeterministicYRCDocumentRoundTrip() async throws {
        let dirA = try TestEnv.makeTempDirectory()
        defer { TestEnv.cleanup(dirA) }
        let dirB = try TestEnv.makeTempDirectory()
        defer { TestEnv.cleanup(dirB) }

        let line = LyricLine(
            startMs: 1_200, text: "夜風と紙飛行機",
            translations: ["zh-Hans": Translation(text: "夜风与纸飞机", source: .imported, needsReview: false)],
            pronunciation: LinePronunciation(style: .romaji, text: "yokaze to kamihikouki", source: .imported(), needsReview: false),
            endMs: 3_100,
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 1_200, endMs: 1_800),
                LyricWordSpan(utf16Location: 2, utf16Length: 1, startMs: 1_800, endMs: 2_100),
                LyricWordSpan(utf16Location: 3, utf16Length: 4, startMs: 2_100, endMs: 3_100)
            ]
        )
        let yrcDoc = LyricDocument(
            revision: 2, sourceLanguage: "ja", sourceFormat: .yrc, sourceOffsetMs: -50,
            originalText: "[1200,1900](1200,600,0)夜風(1800,300,0)と(2100,1000,0)紙飛行機",
            originalFilename: "fixture-v4.yrc",
            metadata: ["ti": ["虚构 YRC 曲目"], "ar": ["虚构乐队"]],
            lines: [line], createdAt: Fixture.fixedTimestamp, updatedAt: Fixture.fixedTimestamp
        )
        let binding = SongBinding(persistentID: "2233445566778899", lyricDocumentId: yrcDoc.id, userDelayMs: 75, titleHint: "虚构 YRC 曲目")

        let storeA = try TestEnv.makeStore(dirA)
        try await storeA.save(document: yrcDoc, binding: binding)
        let exportA = try await storeA.exportBackup(at: Fixture.fixedDate)
        let exportedFile = try JSONDecoder().decode(BackupFile.self, from: exportA)
        #expect(exportedFile.schemaVersion == 4)
        #expect(exportedFile.documents.map(\.sourceFormat) == [.yrc])

        let parsed = try BackupParser.parse(exportA, configuration: .standard)
        #expect(parsed.warnings.isEmpty)

        let storeB = try TestEnv.makeStore(dirB)
        try await storeB.importBackup(parsed)
        let restored = try #require(try await storeB.document(id: yrcDoc.id))
        #expect(restored == yrcDoc)
        #expect(restored.sourceFormat == .yrc)
        #expect(restored.lines[0].endMs == 3_100)
        #expect(restored.lines[0].wordSpans == line.wordSpans)
        #expect(restored.lines[0].translations == line.translations)
        #expect(restored.lines[0].pronunciation == line.pronunciation)
        #expect(try await storeB.allBindings() == [binding])
        #expect(try await storeB.exportBackup(at: Fixture.fixedDate) == exportA)
    }

    @Test("exportPreOpenBackup：紧凑快照体积更小、零 warning 无损恢复，超 maxBytes 时 soft-fail")
    func preOpenBackupCompactSnapshotRoundTripAndLimit() async throws {
        let dirA = try TestEnv.makeTempDirectory()
        defer { TestEnv.cleanup(dirA) }
        let dirB = try TestEnv.makeTempDirectory()
        defer { TestEnv.cleanup(dirB) }

        let pathA = TestEnv.storePath(in: dirA)
        let storeA = try GRDBLyricsStore(path: pathA)
        _ = try await BackupV4Fixture.seedRichLibrary(in: storeA)

        let prettyData = try await storeA.exportBackup(at: Fixture.fixedDate)
        let preopenURL = URL(fileURLWithPath: dirA + "/lyrics.preopen.json")
        let exportedOK = await GRDBLyricsStore.exportPreOpenBackup(at: pathA, to: preopenURL)
        #expect(exportedOK)

        let compactData = try Data(contentsOf: preopenURL)
        let compactText = try #require(String(data: compactData, encoding: .utf8))
        #expect(!compactText.contains("\n  "), "启动前快照应为紧凑 JSON，不含 prettyPrinted 缩进")
        #expect(compactData.count < prettyData.count)

        let storeB = try TestEnv.makeStore(dirB)
        let parsed = try BackupParser.parse(compactData)
        #expect(parsed.warnings.isEmpty)
        try await storeB.importBackup(parsed)
        #expect(try await storeB.allDocuments() == (try await storeA.allDocuments()))
        #expect(try await storeB.allBindings() == (try await storeA.allBindings()))
        #expect(try await storeB.allVocabularyEntries() == (try await storeA.allVocabularyEntries()))
        #expect(try await storeB.allVocabularyOccurrences() == (try await storeA.allVocabularyOccurrences()))

        // 超 maxBytes 时 best-effort soft-fail，不产出不可恢复的超限文件。
        let tinyURL = URL(fileURLWithPath: dirA + "/lyrics.preopen.too-small.json")
        let failed = await GRDBLyricsStore.exportPreOpenBackup(at: pathA, to: tinyURL, backupConfiguration: limitsWith(maxBytes: 64))
        #expect(failed == false)
        #expect(!FileManager.default.fileExists(atPath: tinyURL.path))
    }

    @Test("旧版 v0.1.9 解码边界：.ttml/.qrc/.krc 明确报错，.lrc 未知字段被忽略")
    func legacyV019DecoderCompatibilityBoundary() throws {
        // 局部测试结构体模拟 v0.1.9 旧版 App 的 Codable 契约。
        enum LegacySourceFormat: String, Decodable {
            case lrc, text
            case nativeJSON = "native-json"
        }
        struct LegacyLyricLine: Decodable {
            let id: UUID
            let startMs: Int64?
            let text: String
            let translations: [String: Translation]
            let pronunciation: LinePronunciation?
            let studyNote: LineStudyNote?
        }
        struct LegacyLyricDocument: Decodable {
            let schemaVersion: Int
            let id: UUID
            let revision: Int
            let sourceFormat: LegacySourceFormat
            let sourceOffsetMs: Int64
            let lines: [LegacyLyricLine]
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        // .ttml / .qrc / .krc 新枚举值在旧版解码器必然抛出 DecodingError.dataCorrupted，不会静默覆盖。
        for richDoc in [BackupV4Fixture.makeTTMLDocument(), BackupV4Fixture.makeQRCDocument(), BackupV4Fixture.makeKRCDocument()] {
            let payload = try encoder.encode(richDoc)
            do {
                _ = try JSONDecoder().decode(LegacyLyricDocument.self, from: payload)
                Issue.record("旧版解码器对 \(richDoc.sourceFormat.rawValue) 应当明确报错")
            } catch let error as DecodingError {
                guard case .dataCorrupted = error else {
                    Issue.record("期望 DecodingError.dataCorrupted，实际：\(error)")
                    return
                }
            }
        }

        // .lrc 携带全部 v4 扩展字段时，旧版解码器忽略未知字段且完整读出 v0.1.9 既有字段。
        var enhancedLRC = BackupV4Fixture.makeEnhancedLRCDocument()
        enhancedLRC.lines[0].agentId = "v1"
        enhancedLRC.lines[0].isBackground = true
        enhancedLRC.lines[0].parentLineId = UUID()
        let lrcPayload = try encoder.encode(enhancedLRC)
        let decodedLegacy = try JSONDecoder().decode(LegacyLyricDocument.self, from: lrcPayload)
        #expect(decodedLegacy.sourceFormat == .lrc)
        #expect(decodedLegacy.id == enhancedLRC.id)
        #expect(decodedLegacy.lines.count == 2)
        #expect(decodedLegacy.lines[0].text == "Paper boat sails")
        #expect(decodedLegacy.lines[0].startMs == 800)
        #expect(decodedLegacy.lines[0].translations["zh-Hans"]?.text == "纸船启航")
    }
}

@Suite("Backup v4：拒绝矩阵与容量一致性")
struct BackupV4RejectionTests {

    @Test("未来版本 schemaVersion = 5：明确以 unsupportedSchemaVersion(5) 拒绝且原库不变")
    func futureSchemaVersion5Rejected() async throws {
        let dir = try TestEnv.makeTempDirectory()
        defer { TestEnv.cleanup(dir) }
        let store = try TestEnv.makeStore(dir)
        let before = try await seedBackupFixture(store)

        let v5Data = try await patchExport(store) { $0["schemaVersion"] = 5 }
        await expectBackupRejection(v5Data, from: store, equals: .unsupportedSchemaVersion(found: 5), librarySnapshot: before)
    }

    @Test("非法 wordSpan 与声部字段拒绝矩阵：越界/低代理项/倒挂时间/非整数/类型错误")
    func invalidWordSpansAndVoiceFieldsRejected() async throws {
        let dir = try TestEnv.makeTempDirectory()
        defer { TestEnv.cleanup(dir) }
        let store = try TestEnv.makeStore(dir)
        let doc = BackupV4Fixture.makeTTMLDocument()
        let binding = SongBinding(persistentID: BackupV4Fixture.scriptPidTTML, lyricDocumentId: doc.id)
        try await store.save(document: doc, binding: binding)
        let before = try await store.currentSnapshot()
        let baseData = try await store.exportBackup(at: Fixture.fixedDate)
        let firstLineId = doc.lines[0].id

        // 1) UTF-16 越界
        let outOfBounds = try mutateFirstLine(baseData) { line in
            line["wordSpans"] = [["utf16Location": 4, "utf16Length": 10, "startMs": 1_000, "endMs": 1_500]]
        }
        expectSchemaIssuesRejection(outOfBounds, in: store)

        // 2) UTF-16 低代理项切破（"🎵晴风吹过" 中 🎵 占 [0, 2)，location=1 或 end=1 落于低代理项）
        let brokenSurrogateStart = try mutateFirstLine(baseData) { line in
            line["wordSpans"] = [["utf16Location": 1, "utf16Length": 2, "startMs": 1_000, "endMs": 1_500]]
        }
        expectSchemaIssuesRejection(brokenSurrogateStart, in: store)

        let brokenSurrogateEnd = try mutateFirstLine(baseData) { line in
            line["wordSpans"] = [["utf16Location": 0, "utf16Length": 1, "startMs": 1_000, "endMs": 1_500]]
        }
        expectSchemaIssuesRejection(brokenSurrogateEnd, in: store)

        // 3) wordSpan endMs < startMs、重叠/逆序、空数组、未打轴行带 wordSpans
        let reversedSpanTime = try mutateFirstLine(baseData) { line in
            line["wordSpans"] = [["utf16Location": 0, "utf16Length": 2, "startMs": 1_500, "endMs": 1_200]]
        }
        expectSchemaIssuesRejection(reversedSpanTime, in: store)

        let overlappingSpans = try mutateFirstLine(baseData) { line in
            line["wordSpans"] = [
                ["utf16Location": 2, "utf16Length": 2, "startMs": 1_000, "endMs": 1_400],
                ["utf16Location": 3, "utf16Length": 2, "startMs": 1_400, "endMs": 1_800]
            ]
        }
        expectSchemaIssuesRejection(overlappingSpans, in: store)

        let emptySpans = try mutateFirstLine(baseData) { $0["wordSpans"] = [[String: Any]]() }
        expectSchemaIssuesRejection(emptySpans, in: store)

        let untimedWithSpans = try mutateFirstLine(baseData) { line in
            line["startMs"] = NSNull()
            line["endMs"] = NSNull()
        }
        expectSchemaIssuesRejection(untimedWithSpans, in: store)

        // 4) 非整数：utf16Location 为小数 → wrongType；wordSpan.startMs 为小数 → fractionalMilliseconds
        let fractionalUTF16 = try mutateFirstLine(baseData) { line in
            line["wordSpans"] = [["utf16Location": 1.5, "utf16Length": 2, "startMs": 1_000, "endMs": 1_500]]
        }
        await expectBackupRejection(
            fractionalUTF16, from: store,
            equals: .wrongType(path: "root.documents[0].lines[0].wordSpans[0].utf16Location", expected: "整数"), librarySnapshot: before
        )

        let fractionalSpanMs = try mutateFirstLine(baseData) { line in
            line["wordSpans"] = [["utf16Location": 0, "utf16Length": 2, "startMs": 1_000.5, "endMs": 1_500]]
        }
        guard case let .schemaIssues(fractionalIssues) = firstBackupRejection(fractionalSpanMs, store) else {
            Issue.record("小数 wordSpan.startMs 应被 schemaIssues 拒绝")
            return
        }
        #expect(fractionalIssues.contains(.fractionalMilliseconds(lineId: firstLineId)))

        // 5) 空 agentId、非布尔 isBackground、非法 UUID parentLineId、行级 endMs < startMs
        let emptyAgent = try mutateFirstLine(baseData) { $0["agentId"] = "   " }
        expectSchemaIssuesRejection(emptyAgent, in: store)

        let badBackground = try mutateFirstLine(baseData) { $0["isBackground"] = 1 }
        await expectBackupRejection(
            badBackground, from: store,
            equals: .wrongType(path: "root.documents[0].lines[0].isBackground", expected: "布尔或 null"), librarySnapshot: before
        )

        let badParentId = try mutateFirstLine(baseData) { $0["parentLineId"] = "not-a-uuid" }
        await expectBackupRejection(
            badParentId, from: store,
            equals: .invalidUUID(path: "root.documents[0].lines[0].parentLineId", value: "not-a-uuid"), librarySnapshot: before
        )

        let reversedLineEnd = try mutateFirstLine(baseData) { $0["endMs"] = 900 }
        expectSchemaIssuesRejection(reversedLineEnd, in: store)
        #expect(try await store.currentSnapshot() == before)
    }

    @Test("wordSpans 上限拒绝：单行 maxWordSpansPerLine 与全库累计 maxTotalWordSpans")
    func wordSpanPerLineAndTotalLimitsRejected() async throws {
        let dir = try TestEnv.makeTempDirectory()
        defer { TestEnv.cleanup(dir) }
        let store = try TestEnv.makeStore(dir)
        _ = try await BackupV4Fixture.seedRichLibrary(in: store)
        let before = try await store.currentSnapshot()
        let data = try await store.exportBackup(at: Fixture.fixedDate)
        let decoded = try JSONDecoder().decode(BackupFile.self, from: data)

        // 单行最多 3 个 wordSpan（ttml/krc/lrc 均含 3 个）：设 maxWordSpansPerLine = 2 即被拒绝。
        let firstDocWithThree = try #require(decoded.documents.firstIndex { ($0.lines.first?.wordSpans?.count ?? 0) == 3 })
        await expectBackupRejection(
            data, from: store, configuration: limitsWith(maxWordSpansPerLine: 2, maxTotalWordSpans: 100),
            equals: .oversizedArray(path: "root.documents[\(firstDocWithThree)].lines[0].wordSpans", count: 3, limit: 2),
            librarySnapshot: before
        )

        // 全库总计 10 个 wordSpans（ttml 3+2=5, qrc 2, krc 3, lrc 3 → 共 13 个）；
        // 设 maxWordSpansPerLine = 10、maxTotalWordSpans = 6，单行均合法但全库累计超限。
        let totalLimit = 6
        let totalConfig = limitsWith(maxWordSpansPerLine: 10, maxTotalWordSpans: totalLimit)
        do {
            _ = try store.parseBackup(data, configuration: totalConfig)
            Issue.record("全库 wordSpans 总量超限应当被拒绝")
        } catch let error as ShinAppleDataError {
            guard case let .invalidBackup(.oversizedArray(path, count, limit)) = error else {
                Issue.record("期望 oversizedArray，实际：\(error)")
                return
            }
            #expect(path.hasSuffix(".wordSpans"))
            #expect(count > totalLimit)
            #expect(limit == totalLimit)
        }
        #expect(try await store.currentSnapshot() == before)
    }

    @Test("导出与恢复超 maxBytes 采用一致的类型化错误拒绝")
    func exportAndRestoreEnforceConsistentMaxBytes() async throws {
        let dir = try TestEnv.makeTempDirectory()
        defer { TestEnv.cleanup(dir) }

        let largeStore = try TestEnv.makeStore(dir)
        _ = try await BackupV4Fixture.seedRichLibrary(in: largeStore)
        let validData = try await largeStore.exportBackup(at: Fixture.fixedDate)

        let tightLimit = validData.count - 1
        let tightConfig = limitsWith(maxBytes: tightLimit)
        let tightStore = try TestEnv.makeStore(dir, configuration: tightConfig)

        // 1) 导出超限：拒绝并抛出与解析一致的 ShinAppleDataError.invalidBackup(.tooLarge)。
        do {
            _ = try await tightStore.exportBackup(at: Fixture.fixedDate)
            Issue.record("超过 maxBytes 的导出应当抛出类型化错误")
        } catch let error as ShinAppleDataError {
            #expect(error == .invalidBackup(.tooLarge(bytes: validData.count, limit: tightLimit)))
        }

        // 2) 恢复超限：抛出完全一致的错误。
        await expectBackupRejection(validData, from: tightStore, equals: .tooLarge(bytes: validData.count, limit: tightLimit))
    }

    private func mutateFirstLine(_ data: Data, mutate: (inout [String: Any]) -> Void) throws -> Data {
        try BackupV4Fixture.patchJSON(data) { root in
            var docs = root["documents"] as? [[String: Any]] ?? []
            if !docs.isEmpty {
                var lines = docs[0]["lines"] as? [[String: Any]] ?? []
                if !lines.isEmpty {
                    mutate(&lines[0])
                    docs[0]["lines"] = lines
                }
                root["documents"] = docs
            }
        }
    }

    private func expectSchemaIssuesRejection(
        _ data: Data, in store: GRDBLyricsStore, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard case let .schemaIssues(issues) = firstBackupRejection(data, store, sourceLocation: sourceLocation) else {
            Issue.record("期望 schemaIssues 拒绝", sourceLocation: sourceLocation)
            return
        }
        #expect(!issues.isEmpty, sourceLocation: sourceLocation)
    }
}
