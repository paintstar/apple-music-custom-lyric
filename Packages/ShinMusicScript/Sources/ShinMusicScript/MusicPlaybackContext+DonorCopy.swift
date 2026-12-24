import Foundation
import ShinAppleKit

/// 新建托管歌单时的多源复制片段：连续长度 >= 2 的已有缓存片段走 donor 区间整批复制，其余回退 primarySource。
enum MusicPlaybackCopySegment: Equatable, Sendable {
    case donor(MusicPlaybackContextOwnership, donorRange: ClosedRange<Int>, ids: [String])
    case primary(MusicLibrarySource, ids: [String])
}

extension MusicPlaybackContextExecuting {
    func appendFromDonor(
        _ ids: [String],
        donorRange: ClosedRange<Int>,
        from donor: MusicPlaybackContextOwnership,
        to ownership: MusicPlaybackContextOwnership,
        checkCancellation: () throws -> Void
    ) throws -> [String]? {
        nil
    }
}

extension MusicPlaybackContext {
    /// 在现有托管歌单中选出连续区间节省最多的 donor，将目标序列切分为 donor（1-based 闭区间）与 primary 片段。
    static func planCopySegments(
        targetIDs: [String],
        primarySource: MusicLibrarySource,
        donors: [MusicPlaybackContextOwnership]
    ) -> [MusicPlaybackCopySegment] {
        guard !targetIDs.isEmpty else { return [] }
        var bestSegments: [MusicPlaybackCopySegment]?
        var bestSavings = 0
        var seenDonorIDs = Set<String>()
        for donor in donors.reversed() {
            guard donor.trackIDs.count >= 2,
                  SongBinding.isValidPersistentID(donor.playlistID),
                  primarySource != .playlist(id: donor.playlistID),
                  seenDonorIDs.insert(donor.playlistID).inserted else {
                continue
            }
            guard let candidate = segmentTarget(targetIDs, primarySource: primarySource, donor: donor),
                  candidate.savings > bestSavings else {
                continue
            }
            bestSavings = candidate.savings
            bestSegments = candidate.segments
        }
        return bestSegments ?? [.primary(primarySource, ids: targetIDs)]
    }

    static func isNonRecoverableDonorError(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let contextError = error as? MusicPlaybackContextError,
           let code = contextError.appleEventCode,
           code == -1743 || code == -600 || code == -1712 {
            return true
        }
        if let scriptFailure = error as? MusicScriptFailure {
            switch scriptFailure {
            case .permissionDenied, .musicNotRunning, .timeout:
                return true
            default:
                return false
            }
        }
        if let playbackError = error as? PlaybackError {
            switch playbackError {
            case .unauthorized, .musicNotRunning:
                return true
            default:
                return false
            }
        }
        return false
    }

    private struct BuildState {
        let expectedAllIDs: [String]
        let fallbackSource: MusicLibrarySource
        let ownershipIndex: Int
        var ownership: MusicPlaybackContextOwnership
        var failedDonorIDs: Set<String> = []
    }

    func build(
        _ ids: [String],
        in source: MusicLibrarySource,
        checkCancellation: () throws -> Void
    ) throws -> MusicPlaybackContextOwnership {
        let donors = owned
        let token = UUID()
        let playlistID = try executor.create(token: token, checkCancellation: checkCancellation)
        guard SongBinding.isValidPersistentID(playlistID) else { throw MusicPlaybackContextError(stage: .create) }
        let ownership = MusicPlaybackContextOwnership(
            playlistID: playlistID,
            token: token,
            trackIDs: [],
            usesUniqueName: true
        )
        var state = BuildState(
            expectedAllIDs: ids,
            fallbackSource: source,
            ownershipIndex: owned.count,
            ownership: ownership
        )
        owned.append(ownership)
        save()
        let segments = Self.planCopySegments(targetIDs: ids, primarySource: source, donors: donors)
        for segment in segments {
            switch segment {
            case let .primary(primarySource, segmentIDs):
                try appendFromPrimary(segmentIDs, from: primarySource, state: &state, checkCancellation: checkCancellation)
            case let .donor(donor, donorRange, segmentIDs):
                try appendSegmentFromDonor(
                    segmentIDs, donorRange: donorRange, from: donor, state: &state, checkCancellation: checkCancellation
                )
            }
        }
        return state.ownership
    }

    /// 清理所有非播放且不在进程内待确认宽限期内的托管歌单；不停止或干扰正在播放的上下文。
    func clearIdleManagedPlaylists(
        checkCancellation: () throws -> Void
    ) throws -> MusicManagedPlaylistCleanupSummary {
        try checkCancellation()
        guard !owned.isEmpty else {
            return MusicManagedPlaylistCleanupSummary(removedCount: 0, skippedPlayingCount: 0)
        }
        var removedCount = 0
        var skippedPlayingCount = 0
        var firstError: (any Error)?
        let snapshot = owned
        for ownership in snapshot {
            try checkCancellation()
            if isPinnedPlaylist(ownership.playlistID) || isWithinRecentPlaybackGraceWindow(ownership) {
                skippedPlayingCount += 1
                continue
            }
            do {
                if try executor.remove(ownership, allowStoppedCurrent: false, checkCancellation: checkCancellation) {
                    owned.removeAll { $0.playlistID == ownership.playlistID && $0.token == ownership.token }
                    clearRecentPlaybackRequest(for: ownership.token)
                    save()
                    removedCount += 1
                } else {
                    skippedPlayingCount += 1
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
                if Self.isNonRecoverableDonorError(error) { break }
            }
        }
        if let firstError { throw firstError }
        return MusicManagedPlaylistCleanupSummary(
            removedCount: removedCount,
            skippedPlayingCount: skippedPlayingCount
        )
    }

    func ownership(forPlaylistID playlistID: String) -> MusicPlaybackContextOwnership? {
        owned.last { $0.playlistID == playlistID }
            ?? owned.last { $0.playlistID.caseInsensitiveCompare(playlistID) == .orderedSame }
    }

    func relocateStorage(to directory: URL) throws {
        let targetURL = directory.appendingPathComponent(
            MusicPlaybackContextStore.contextsFileName,
            isDirectory: false
        )
        owned = try store.relocate(to: targetURL, records: owned)
    }

    private func appendFromPrimary(
        _ segmentIDs: [String],
        from primarySource: MusicLibrarySource,
        state: inout BuildState,
        checkCancellation: () throws -> Void
    ) throws {
        let segmentStart = state.ownership.trackIDs.count
        let segmentTargetCount = segmentStart + segmentIDs.count
        while state.ownership.trackIDs.count < segmentTargetCount {
            try checkCancellation()
            let offset = state.ownership.trackIDs.count
            let localOffset = offset - segmentStart
            let batchCount = min(Self.copyBatchSize, segmentTargetCount - offset)
            let batch = Array(segmentIDs[localOffset..<(localOffset + batchCount)])
            let confirmedIDs = try executor.append(
                batch, to: state.ownership, from: primarySource, checkCancellation: checkCancellation
            )
            guard confirmedIDs.count > offset,
                  confirmedIDs.count <= offset + batch.count,
                  confirmedIDs == Array(state.expectedAllIDs.prefix(confirmedIDs.count)) else {
                throw MusicLibraryError.contentsChanged
            }
            state.ownership.trackIDs = confirmedIDs
            owned[state.ownershipIndex] = state.ownership
            save()
        }
    }

    private func appendSegmentFromDonor(
        _ segmentIDs: [String],
        donorRange: ClosedRange<Int>,
        from donor: MusicPlaybackContextOwnership,
        state: inout BuildState,
        checkCancellation: () throws -> Void
    ) throws {
        if state.failedDonorIDs.contains(donor.playlistID) {
            try appendFromPrimary(
                segmentIDs, from: state.fallbackSource, state: &state, checkCancellation: checkCancellation
            )
            return
        }
        var localOffset = 0
        while localOffset < segmentIDs.count {
            try checkCancellation()
            let remaining = segmentIDs.count - localOffset
            if remaining == 1 {
                try appendFromPrimary(
                    Array(segmentIDs[localOffset...]), from: state.fallbackSource,
                    state: &state, checkCancellation: checkCancellation
                )
                return
            }
            let batchCount = remaining == Self.copyBatchSize + 1
                ? Self.copyBatchSize - 1
                : min(Self.copyBatchSize, remaining)
            let batch = Array(segmentIDs[localOffset..<(localOffset + batchCount)])
            let rangeStart = donorRange.lowerBound + localOffset
            let rangeEnd = rangeStart + batchCount - 1
            let offsetBefore = state.ownership.trackIDs.count
            let confirmedIDs: [String]?
            do {
                confirmedIDs = try executor.appendFromDonor(
                    batch, donorRange: rangeStart...rangeEnd, from: donor, to: state.ownership,
                    checkCancellation: checkCancellation
                )
            } catch {
                if Self.isNonRecoverableDonorError(error) { throw error }
                state.failedDonorIDs.insert(donor.playlistID)
                try appendFromPrimary(
                    Array(segmentIDs[localOffset...]), from: state.fallbackSource,
                    state: &state, checkCancellation: checkCancellation
                )
                return
            }
            guard let confirmedIDs else {
                state.failedDonorIDs.insert(donor.playlistID)
                try appendFromPrimary(
                    Array(segmentIDs[localOffset...]), from: state.fallbackSource,
                    state: &state, checkCancellation: checkCancellation
                )
                return
            }
            guard confirmedIDs.count > offsetBefore,
                  confirmedIDs.count <= offsetBefore + batch.count,
                  confirmedIDs == Array(state.expectedAllIDs.prefix(confirmedIDs.count)) else {
                throw MusicLibraryError.contentsChanged
            }
            state.ownership.trackIDs = confirmedIDs
            owned[state.ownershipIndex] = state.ownership
            save()
            localOffset += confirmedIDs.count - offsetBefore
        }
    }

    private static func segmentTarget(
        _ targetIDs: [String],
        primarySource: MusicLibrarySource,
        donor: MusicPlaybackContextOwnership
    ) -> (segments: [MusicPlaybackCopySegment], savings: Int)? {
        var donorPositions: [String: Int] = [:]
        donorPositions.reserveCapacity(donor.trackIDs.count)
        for (index, id) in donor.trackIDs.enumerated() {
            if donorPositions[id] != nil { return nil }
            donorPositions[id] = index + 1
        }
        var segments: [MusicPlaybackCopySegment] = []
        var pendingPrimary: [String] = []
        var savings = 0
        var index = 0
        while index < targetIDs.count {
            if let startPos = donorPositions[targetIDs[index]] {
                var runLength = 1
                while index + runLength < targetIDs.count,
                      donorPositions[targetIDs[index + runLength]] == startPos + runLength {
                    runLength += 1
                }
                if runLength >= 2 {
                    if !pendingPrimary.isEmpty {
                        segments.append(.primary(primarySource, ids: pendingPrimary))
                        pendingPrimary.removeAll(keepingCapacity: true)
                    }
                    let slice = Array(targetIDs[index..<(index + runLength)])
                    segments.append(.donor(donor, donorRange: startPos...(startPos + runLength - 1), ids: slice))
                    savings += runLength - 1
                    index += runLength
                    continue
                }
            }
            pendingPrimary.append(targetIDs[index])
            index += 1
        }
        if !pendingPrimary.isEmpty {
            segments.append(.primary(primarySource, ids: pendingPrimary))
        }
        guard savings > 0 else { return nil }
        return (segments, savings)
    }
}

extension AppleScriptMusicPlaybackContextExecutor {
    func appendFromDonor(
        _ ids: [String],
        donorRange: ClosedRange<Int>,
        from donor: MusicPlaybackContextOwnership,
        to ownership: MusicPlaybackContextOwnership,
        checkCancellation: () throws -> Void
    ) throws -> [String]? {
        let source = try MusicPlaybackContextScripts.appendFromDonor(
            ids, donorRange: donorRange, from: donor, to: ownership
        )
        let result = try execute(source, stage: .append, checkCancellation: checkCancellation)
        if result.stringValue == "donor-unavailable" { return nil }
        return try MusicLibraryDescriptorParser.list(result).map { descriptor in
            guard let id = descriptor.stringValue, SongBinding.isValidPersistentID(id) else {
                throw MusicPlaybackContextError(stage: .readback)
            }
            return id
        }
    }
}
