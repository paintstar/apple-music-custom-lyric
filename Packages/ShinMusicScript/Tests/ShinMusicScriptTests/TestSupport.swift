import Foundation
import ShinAppleKit
@testable import ShinMusicScript

/// OSA 的同步门和解释器不能阻塞 Swift 协作线程；有限并发仍让生命周期测试竞争真实门。
enum MusicScriptTestExecution {
    // 真实 OSA 生命周期共用同一门实现；不与并行的纯 Fake 播放控制器争用生产全局实例。
    private static let gate = MusicScriptExecutionGate()
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "ShinMusicScript.tests.OSA"
        queue.qualityOfService = .userInitiated
        // 至少两个工作线程竞争 OSA 门，同时避免 32 个等待者占满系统 GCD 工作线程。
        queue.maxConcurrentOperationCount = 4
        return queue
    }()
    enum Failure: Error { case construction, compile(Int?), execute(Int?) }

    static func run<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.addOperation {
                do {
                    continuation.resume(returning: try gate.withLock(operation))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func compile(_ source: String) async throws {
        try await run {
            guard let script = NSAppleScript(source: source) else { throw Failure.construction }
            var error: NSDictionary?
            guard script.compileAndReturnError(&error), error == nil else {
                throw Failure.compile((error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue)
            }
        }
    }

    static func string(_ source: String) async throws -> String? {
        try await run {
            guard let script = NSAppleScript(source: source) else { throw Failure.construction }
            var error: NSDictionary?
            let result = script.executeAndReturnError(&error)
            guard error == nil else { throw Failure.execute((error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue) }
            return result.stringValue
        }
    }
}

/// 等待测试交错时挂起协作任务；超时只报告握手失败，不替夹具释放被测资源。
final class MusicTestSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = 0
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    func signal() {
        let waiter = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard let id = waiters.keys.first else { pending += 1; return nil }
            return waiters.removeValue(forKey: id)
        }
        waiter?.resume(returning: true)
    }

    func wait(timeout: Duration = .seconds(5)) async -> Bool {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            let immediate = lock.withLock {
                if pending > 0 { pending -= 1; return true }
                waiters[id] = continuation
                return false
            }
            if immediate {
                continuation.resume(returning: true)
            } else {
                Task {
                    try? await Task.sleep(for: timeout)
                    self.lock.withLock { self.waiters.removeValue(forKey: id) }?.resume(returning: false)
                }
            }
        }
    }
}

/// 故意阻塞的同步夹具使用普通 GCD 工作线程，不能占用等待释放它的 Swift 协作线程。
func musicTestBackground<Value: Sendable>(_ operation: @escaping @Sendable () -> Value) async -> Value {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(returning: operation()) }
    }
}

// MARK: - 测试夹具（全部原创虚构：测试曲目甲/乙/丙，16 位十六进制假 persistent ID）

enum Fixtures {
    /// 假 persistent ID（十六进制白名单内）。
    static let pidA = "0A1B2C3D4E5F6071"
    static let pidB = "0F0E0D0C0B0A0908"
    static var refA: String { SongBinding.trackKey(persistentID: pidA) }
    static var refB: String { SongBinding.trackKey(persistentID: pidB) }

    static func snapshot(
        state: Int = MusicScriptPlayerState.playing,
        position: Double? = 106.773002624512,
        pid: String = Fixtures.pidA,
        title: String? = "测试曲目甲",
        artist: String? = "测试歌手乙",
        album: String? = "测试专辑丙",
        duration: Double? = 123.871002197266,
        positionSampledAtMonotonicMs: Int64? = nil
    ) -> MusicSnapshotOutcome {
        .snapshot(
            MusicScriptRawSnapshot(
                playerStateCode: state,
                positionSeconds: position,
                persistentID: pid,
                title: title,
                artist: artist,
                album: album,
                durationSeconds: duration,
                positionSampledAtMonotonicMs: positionSampledAtMonotonicMs
            )
        )
    }
}

/// 完全可控的假执行器：快照按脚本队列出列，命令只记录并按需抛错。
/// 不依赖真实 Music.app，无法替代真实环境中的授权与播放验证。
final class FakeMusicScriptExecutor: MusicScriptExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [MusicSnapshotOutcome]
    private var commands: [String] = []
    private var commandFailures: [String: MusicScriptFailure] = [:]
    private var seekValues: [Double] = []
    private var playedPersistentIDs: [String] = []
    private var readCount = 0
    private let repeatedOutcome: MusicSnapshotOutcome?
    private let vocabularyResult: MusicVocabularyCommandResult?

    init(
        outcomes: [MusicSnapshotOutcome] = [], repeating outcome: MusicSnapshotOutcome? = nil,
        vocabularyResult: MusicVocabularyCommandResult? = nil
    ) {
        queue = outcomes
        repeatedOutcome = outcome
        self.vocabularyResult = vocabularyResult
    }

    // 编排
    func enqueue(_ outcome: MusicSnapshotOutcome) {
        lock.lock()
        defer { lock.unlock() }
        queue.append(outcome)
    }

    func failCommand(_ name: String, with failure: MusicScriptFailure) {
        lock.lock()
        defer { lock.unlock() }
        commandFailures[name] = failure
    }

    // 观测
    var recordedCommands: [String] {
        lock.lock()
        defer { lock.unlock() }
        return commands
    }

    var recordedSeekValues: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return seekValues
    }

    var recordedPlayedPersistentIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return playedPersistentIDs
    }

    var recordedReadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return readCount
    }

    // MusicScriptExecutor
    func readSnapshot() -> MusicSnapshotOutcome {
        lock.lock()
        defer { lock.unlock() }
        readCount += 1
        guard !queue.isEmpty else { return repeatedOutcome ?? .failed(.unknown("测试队列已空")) }
        return queue.removeFirst()
    }

    func play() throws {
        try record("play")
    }

    func pause() throws {
        try record("pause")
    }

    func stop() throws {
        try record("stop")
    }

    func nextTrack() throws {
        try record("nextTrack")
    }

    func previousTrack() throws {
        try record("previousTrack")
    }

    func seek(toSeconds seconds: Double) throws {
        lock.lock()
        seekValues.append(seconds)
        lock.unlock()
        try record("seek")
    }

    func seek(toSeconds seconds: Double, expectedPersistentID: String) throws {
        guard case .snapshot(let raw) = readSnapshot(), raw.persistentID == expectedPersistentID else {
            throw CancellationError()
        }
        try seek(toSeconds: seconds)
    }

    func playPersistentID(_ persistentID: String) throws {
        lock.lock()
        playedPersistentIDs.append(persistentID)
        lock.unlock()
        try record("playPersistentID")
    }

    func playVocabularyExample(
        persistentID: String, positionMs: Int64?, checkCancellation: () throws -> Void
    ) throws -> MusicVocabularyCommandResult {
        try checkCancellation()
        guard let vocabularyResult else { throw MusicScriptFailure.commandUnsupported("playVocabularyExample") }
        try record("vocabulary")
        return vocabularyResult
    }

    func playVocabularyExample(
        persistentID: String, positionMs: Int64?, replacingPersistentID: String,
        checkCancellation: () throws -> Void
    ) throws -> MusicVocabularyCommandResult {
        try checkCancellation()
        guard let vocabularyResult else { throw MusicScriptFailure.commandUnsupported("playVocabularyExample") }
        try record("vocabularyReplacing:\(replacingPersistentID)")
        return vocabularyResult
    }

    private func record(_ name: String) throws {
        lock.lock()
        commands.append(name)
        let failure = commandFailures[name]
        lock.unlock()
        if let failure {
            throw failure
        }
    }
}

/// 快照通知计数器（线程安全）。
final class NotificationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var last: PlaybackSnapshot?

    var notificationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    var lastSnapshot: PlaybackSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return last
    }

    func record(_ snapshot: PlaybackSnapshot) {
        lock.lock()
        count += 1
        last = snapshot
        lock.unlock()
    }
}

struct LyricsWriteCall: Equatable, Sendable {
    var persistentID: String
    var lyricsText: String
    var overwriteExisting: Bool
}

final class LyricsWriteReaderFixture: MusicLibraryScriptReading, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [LyricsWriteCall] = []
    private var nextFailure: MusicScriptFailure?

    var recordedCalls: [LyricsWriteCall] { lock.withLock { calls } }

    func setNextFailure(_ failure: MusicScriptFailure?) {
        lock.withLock { nextFailure = failure }
    }

    func readPlaylists(cancellation: MusicLibraryCancellation) throws -> [MusicLibraryPlaylist] {
        MockMusicLibrary.playlists
    }

    func readTracks(in source: MusicLibrarySource, cancellation: MusicLibraryCancellation) throws -> [MusicLibraryTrack] {
        MockMusicLibrary.tracks
    }

    func writeCustomLyrics(
        _ lyricsText: String,
        persistentID: String,
        overwriteExisting: Bool,
        cancellation: MusicLibraryCancellation
    ) throws -> MusicLyricsWriteOutcome {
        try cancellation.check()
        let failure = lock.withLock { () -> MusicScriptFailure? in
            let current = nextFailure
            nextFailure = nil
            calls.append(LyricsWriteCall(
                persistentID: persistentID,
                lyricsText: lyricsText,
                overwriteExisting: overwriteExisting
            ))
            return current
        }
        if let failure { throw failure }
        return MusicLyricsWriteOutcome(persistentID: persistentID, status: .written(cloudStatus: .uploaded))
    }
}

final class DonorContextFixture: MusicPlaybackContextExecuting, @unchecked Sendable {
    private let base = ContextFixture()
    var donorAppendCount = 0
    var donorUnavailable = false
    var donorError: (any Error)?
    var lastPrimaryAppendIDs: [String] = []
    var playlists: [String: ContextFixture.Playlist] { base.playlists }
    var currentIDs: [String] { base.currentIDs }
    var appendCount: Int { base.appendCount }
    var unconfirmedStartError: (any Error)? {
        get { base.unconfirmedStartError }
        set { base.unconfirmedStartError = newValue }
    }

    func create(token: UUID, checkCancellation: () throws -> Void) throws -> String {
        try base.create(token: token, checkCancellation: checkCancellation)
    }

    func append(_ ids: [String], to ownership: MusicPlaybackContextOwnership, from source: MusicLibrarySource,
                checkCancellation: () throws -> Void) throws -> [String] {
        lastPrimaryAppendIDs = ids
        return try base.append(ids, to: ownership, from: source, checkCancellation: checkCancellation)
    }

    func appendFromDonor(_ ids: [String], donorRange: ClosedRange<Int>, from donor: MusicPlaybackContextOwnership,
                         to ownership: MusicPlaybackContextOwnership, checkCancellation: () throws -> Void) throws -> [String]? {
        try checkCancellation()
        donorAppendCount += 1
        if let donorError { throw donorError }
        if donorUnavailable { return nil }
        guard let donorList = base.playlists[donor.playlistID], donorList.token == donor.token,
              donorRange.lowerBound >= 1, donorRange.upperBound <= donorList.ids.count else { return nil }
        let slice = Array(donorList.ids[(donorRange.lowerBound - 1)..<donorRange.upperBound])
        guard slice == ids else { return nil }
        base.playlists[ownership.playlistID]?.ids += slice
        return base.playlists[ownership.playlistID]?.ids ?? []
    }

    func start(_ ownership: MusicPlaybackContextOwnership, at persistentID: String, shuffleEnabled: Bool?,
               checkCancellation: () throws -> Void) throws {
        try base.start(ownership, at: persistentID, shuffleEnabled: shuffleEnabled, checkCancellation: checkCancellation)
    }

    func reuse(_ ownership: MusicPlaybackContextOwnership, at persistentID: String, shuffleEnabled: Bool?,
               checkCancellation: () throws -> Void) throws -> Bool {
        try base.reuse(ownership, at: persistentID, shuffleEnabled: shuffleEnabled, checkCancellation: checkCancellation)
    }

    func playSource(_ ids: [String], at persistentID: String, in source: MusicLibrarySource, shuffleEnabled: Bool?,
                    checkCancellation: () throws -> Void) throws -> Bool {
        try base.playSource(ids, at: persistentID, in: source, shuffleEnabled: shuffleEnabled, checkCancellation: checkCancellation)
    }

    func shuffleSource(_ ids: [String], in source: MusicLibrarySource, checkCancellation: () throws -> Void) throws -> Bool {
        try base.shuffleSource(ids, in: source, checkCancellation: checkCancellation)
    }

    func shuffleManaged(_ ownership: MusicPlaybackContextOwnership, checkCancellation: () throws -> Void) throws -> Bool {
        try base.shuffleManaged(ownership, checkCancellation: checkCancellation)
    }

    func remove(_ ownership: MusicPlaybackContextOwnership) throws -> Bool { try base.remove(ownership) }

    func stopForCleanup(checkCancellation: () throws -> Void) throws -> Bool {
        try base.stopForCleanup(checkCancellation: checkCancellation)
    }

    func remove(_ ownership: MusicPlaybackContextOwnership, allowStoppedCurrent: Bool,
                checkCancellation: () throws -> Void) throws -> Bool {
        try base.remove(ownership, allowStoppedCurrent: allowStoppedCurrent, checkCancellation: checkCancellation)
    }
}
