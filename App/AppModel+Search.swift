import Foundation
import ShinAppleKit

/// `AppModel` 的 Mock 目录搜索扩展（防抖 + 序号防旧覆盖新；真实模式无目录搜索）。
@MainActor
extension AppModel {
    func scheduleSearch() {
        guard !isTerminating, searchService != nil else { return }
        debounceTask?.cancel()
        let query = searchText
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            searchSequence += 1
            results = []
            searchMessage = nil
            lastSearchHadNoResults = false
            isSearching = false
            return
        }
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000) // 300ms 防抖
            guard !Task.isCancelled else { return }
            await self?.runSearch(query: query)
        }
    }

    private func runSearch(query: String) async {
        guard let searchService else { return }
        searchSequence += 1
        let sequence = searchSequence
        isSearching = true
        searchMessage = nil
        lastSearchHadNoResults = false
        defer {
            if sequence == searchSequence {
                isSearching = false
            }
        }
        do {
            let found = try await searchService.searchSongs(term: query, limit: 25)
            // 旧响应不得覆盖新结果。
            guard sequence == searchSequence, !Task.isCancelled else { return }
            results = found
            lastSearchHadNoResults = found.isEmpty
            if found.isEmpty {
                searchMessage = "没有找到相关歌曲。"
            }
        } catch let error as CatalogSearchError {
            guard sequence == searchSequence else { return }
            if case .emptyTerm = error {
                results = []
            } else {
                searchMessage = searchErrorText(error)
            }
        } catch is CancellationError {
        } catch {
            guard sequence == searchSequence else { return }
            searchMessage = "搜索失败：\(String(describing: error))"
        }
    }
}
