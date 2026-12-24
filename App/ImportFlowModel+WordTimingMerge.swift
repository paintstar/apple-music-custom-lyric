import Foundation
import ShinAppServices

// 导入流程状态机的无损合并与替换译文继承操作扩展。

@MainActor
extension ImportFlowModel {

    /// 切换导入提交模式（仅补充逐字时间轴 / 替换为新歌词）；带代序号防竞态。
    func setCommitMode(_ mode: ImportCommitMode) async {
        guard commitMode != mode, !isRecomputingBilingual else { return }
        guard case .ready = phase else { return }
        openGenerationIncrement()
        let currentGeneration = operationGeneration
        let preview = await service.setCommitMode(mode)
        guard currentGeneration == operationGeneration, let preview else { return }
        applyReadyPreview(preview, existing: currentReadyExisting)
    }

    /// 切换 `.replaceBinding` 模式下是否从原绑定歌词自动保留匹配译文；带代序号防竞态。
    func setInheritExistingTranslationsOnReplace(_ inherit: Bool) async {
        guard !isRecomputingBilingual, inheritExistingTranslationsOnReplace != inherit else { return }
        guard case .ready = phase else { return }
        setInheritExistingTranslationsLocally(inherit)
        openGenerationIncrement()
        let currentGeneration = operationGeneration
        let preview = await service.setInheritExistingTranslationsOnReplace(inherit)
        guard currentGeneration == operationGeneration, let preview else { return }
        applyReadyPreview(preview, existing: currentReadyExisting)
    }
}
