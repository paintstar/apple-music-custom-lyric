import Foundation
import os
import ShinAppServices

// MARK: - AppUpdateModel 内部流程与辅助方法

extension AppUpdateModel {
    struct MockIsolatedComponents {
        let service: AppUpdateService
        let suiteName: String
        let downloadsDirectory: URL
    }

    static func makeMockIsolatedComponents() -> MockIsolatedComponents {
        let suiteName = "com.shinapple.mock.appUpdate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let downloadsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shinapple-mock-updates-\(UUID().uuidString)", isDirectory: true)
        let store = AppUpdateSettingsStore(
            userDefaults: defaults,
            defaultDownloadsDirectoryProvider: { downloadsDir }
        )
        let service = AppUpdateService(
            settingsStore: store,
            networkClient: OfflineMockUpdateClient()
        )
        return MockIsolatedComponents(service: service, suiteName: suiteName, downloadsDirectory: downloadsDir)
    }

    func cleanupMockEnvironmentIfNeeded() {
        if let suiteName = mockDefaultsSuiteName {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        if let mockDir = mockDefaultDownloadDirectoryURL {
            try? FileManager.default.removeItem(at: mockDir)
        }
    }

    func runDownloadAndPrepare(targetRelease: AppReleaseInfo, sequence: Int) async {
        let throttle = ProgressDispatchThrottle(minimumIntervalNs: 80_000_000)
        do {
            let prepared = try await service.downloadAndPrepareUpdate(
                targetRelease,
                onStageChange: { [weak self] stage in
                    switch stage {
                    case .downloading:
                        guard throttle.shouldEmit() else { return }
                    case .verifyingAndPreparing:
                        break
                    }
                    Task { @MainActor [weak self] in
                        self?.applyPrepareStage(stage, release: targetRelease, sequence: sequence)
                    }
                }
            )
            guard sequence == packageSequence, !Task.isCancelled, !isTerminating else {
                service.cleanupPreparedPackage(prepared)
                return
            }
            preparedPackage = prepared
            availableRelease = prepared.release
            phase = .readyToInstall(prepared)
        } catch is CancellationError {
            handleDownloadCancellation(sequence: sequence, release: targetRelease)
        } catch AppUpdateError.downloadCancelled {
            handleDownloadCancellation(sequence: sequence, release: targetRelease)
        } catch {
            guard sequence == packageSequence, !isTerminating else { return }
            phase = .failed(message: Self.describeError(error), release: targetRelease)
        }
    }

    func applyPrepareStage(
        _ stage: AppUpdatePrepareStage,
        release: AppReleaseInfo,
        sequence: Int
    ) {
        guard sequence == packageSequence, !isTerminating else { return }
        switch stage {
        case let .downloading(progress):
            guard case .downloading = phase else { return }
            phase = .downloading(release, progress)
        case .verifyingAndPreparing:
            switch phase {
            case .downloading, .verifyingAndPreparing:
                phase = .verifyingAndPreparing(release)
            default:
                break
            }
        }
    }

    func handleCheckFailure(_ error: Error, sequence: Int, userInitiated: Bool) {
        guard sequence == checkSequence, !isTerminating else { return }
        guard userInitiated else {
            restoreIdleOrPreviousReleaseIfCurrent(sequence: sequence)
            return
        }
        if let existingPackage = preparedPackage {
            if isPreparedPackageValid(existingPackage, matching: existingPackage.release) {
                availableRelease = existingPackage.release
                phase = .failed(
                    message: "\(Self.describeError(error))（仍保留已校验的 \(existingPackage.release.version.displayString) 安装包，可恢复安装）",
                    release: existingPackage.release
                )
                return
            }
            cleanupUnusedPreparedPackage()
        }
        phase = .failed(message: Self.describeError(error), release: availableRelease)
    }

    func refreshDownloadDirectoryState() {
        let store = service.settingsStore
        if let customPath = store.downloadDirectoryPath {
            isCustomDownloadDirectory = true
            downloadDirectoryURL = URL(fileURLWithPath: customPath, isDirectory: true)
        } else {
            isCustomDownloadDirectory = false
            downloadDirectoryURL = store.defaultDownloadDirectoryURL()
        }
    }

    func applyCheckOutcome(_ outcome: AppUpdateCheckOutcome, userInitiated: Bool) {
        switch outcome {
        case let .upToDate(current, checkedAt):
            cleanupUnusedPreparedPackage()
            availableRelease = nil
            phase = .upToDate(version: current, checkedAt: checkedAt)
        case let .updateAvailable(release):
            if userInitiated, service.settingsStore.ignoredTagName == release.tagName {
                service.clearIgnoredRelease()
            }
            availableRelease = release
            if let existingPackage = preparedPackage {
                if isPreparedPackageValid(existingPackage, matching: release) {
                    phase = .readyToInstall(existingPackage)
                    return
                }
                cleanupUnusedPreparedPackage()
            }
            phase = .updateAvailable(release)
        }
    }

    func restoreIdleOrPreviousReleaseIfCurrent(sequence: Int) {
        guard sequence == checkSequence, !isTerminating else { return }
        if let existingPackage = preparedPackage {
            if isPreparedPackageValid(existingPackage, matching: existingPackage.release) {
                phase = .readyToInstall(existingPackage)
                return
            }
            cleanupUnusedPreparedPackage()
        }
        phase = availableRelease.map(UpdatePhase.updateAvailable) ?? .idle
    }

    func isPreparedPackageValid(_ package: AppUpdatePreparedPackage, matching release: AppReleaseInfo?) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: package.verifiedAppURL.path),
              fileManager.fileExists(atPath: package.archiveURL.path) else {
            return false
        }
        if let release {
            guard package.release.tagName == release.tagName,
                  package.release.version == release.version else {
                return false
            }
            if let verifiedVersion = AppSemanticVersion(parsing: package.verifiedShortVersion),
               verifiedVersion != release.version {
                return false
            }
        }
        return true
    }

    func handleDownloadCancellation(sequence: Int, release: AppReleaseInfo) {
        guard sequence == packageSequence, !isTerminating else { return }
        phase = .updateAvailable(availableRelease ?? release)
    }

    func resolvedTargetReleaseForDownload() -> AppReleaseInfo? {
        switch phase {
        case let .updateAvailable(release):
            return release
        case let .failed(_, release):
            return release ?? availableRelease
        default:
            return availableRelease
        }
    }

    func cleanupUnusedPreparedPackage() {
        guard let package = preparedPackage else { return }
        service.cleanupPreparedPackage(package)
        preparedPackage = nil
    }

    func scheduleTerminationWatch(for release: AppReleaseInfo) {
        installTerminationWatchTask?.cancel()
        installTerminationWatchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, !self.isTerminating else { return }
            if case .installing = self.phase {
                self.phase = .failed(
                    message: "未能自动退出当前应用（可能有确认弹窗阻止退出），请手动退出 ShinApple 后安装将自动完成。",
                    release: release
                )
            }
        }
    }

    func scheduleStartupNoticeAutoDismiss() {
        startupNoticeDismissTask?.cancel()
        startupNoticeDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 14_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.startupUpdateNotice = nil
        }
    }

    static func extractUpdatedFromArgument(in arguments: [String]) -> String? {
        guard let flagIndex = arguments.firstIndex(of: "--updated-from") else { return nil }
        let valueIndex = arguments.index(after: flagIndex)
        guard valueIndex < arguments.endIndex else { return nil }
        let value = arguments[valueIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func describeError(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let text = localized.errorDescription, !text.isEmpty {
            return text
        }
        return error.localizedDescription
    }
}

private final class ProgressDispatchThrottle: Sendable {
    private let minimumIntervalNs: UInt64
    private let lastEmitTimeLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    init(minimumIntervalNs: UInt64) {
        self.minimumIntervalNs = minimumIntervalNs
    }

    func shouldEmit() -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        return lastEmitTimeLock.withLock { last in
            guard now >= last else {
                last = now
                return true
            }
            if now - last >= minimumIntervalNs {
                last = now
                return true
            }
            return false
        }
    }
}
