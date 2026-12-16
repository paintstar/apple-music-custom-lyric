import AppKit
import Foundation
import os
import ShinAppServices

/// 应用自动更新状态机：管理启动后旧版清理、定时静默检查、手动检查、限频下载进度反馈与原子替换重启流程。
@MainActor
final class AppUpdateModel: ObservableObject {
    enum UpdatePhase: Equatable {
        case idle
        case checking
        case upToDate(version: AppSemanticVersion, checkedAt: Date)
        case updateAvailable(AppReleaseInfo)
        case downloading(AppReleaseInfo, AppUpdateDownloadProgress)
        case verifyingAndPreparing(AppReleaseInfo)
        case readyToInstall(AppUpdatePreparedPackage)
        case installing(AppReleaseInfo)
        case failed(message: String, release: AppReleaseInfo?)
    }

    let service: AppUpdateService
    let mockDefaultsSuiteName: String?
    let mockDefaultDownloadDirectoryURL: URL?
    let isMock: Bool

    @Published var phase: UpdatePhase = .idle
    @Published var availableRelease: AppReleaseInfo?
    @Published var isUpdateSheetPresented = false
    @Published var autoCheckOnLaunch: Bool {
        didSet { service.settingsStore.autoCheckOnLaunch = autoCheckOnLaunch }
    }
    @Published var cleanupAfterInstall: Bool {
        didSet { service.settingsStore.cleanupAfterInstall = cleanupAfterInstall }
    }
    @Published var downloadDirectoryURL: URL?
    @Published var isCustomDownloadDirectory = false
    @Published var downloadDirectoryMessage: String?
    @Published var startupUpdateNotice: AppUpdateStartupCleanupReport?
    @Published var lastCheckedAt: Date?

    private var hasHandledStartup = false
    var isTerminating = false
    var checkSequence = 0
    var packageSequence = 0
    private var startupCheckTask: Task<Void, Never>?
    var startupNoticeDismissTask: Task<Void, Never>?
    private var checkTask: Task<Void, Never>?
    private var packageFetchTask: Task<Void, Never>?
    var installTerminationWatchTask: Task<Void, Never>?
    var preparedPackage: AppUpdatePreparedPackage?

    init(isMock: Bool, service: AppUpdateService? = nil) {
        self.isMock = isMock
        if let service {
            self.service = service
            self.mockDefaultsSuiteName = nil
            self.mockDefaultDownloadDirectoryURL = nil
        } else if isMock {
            let isolated = Self.makeMockIsolatedComponents()
            self.service = isolated.service
            self.mockDefaultsSuiteName = isolated.suiteName
            self.mockDefaultDownloadDirectoryURL = isolated.downloadsDirectory
        } else {
            self.service = AppUpdateService(networkClient: GitHubReleaseUpdateClient())
            self.mockDefaultsSuiteName = nil
            self.mockDefaultDownloadDirectoryURL = nil
        }
        self.autoCheckOnLaunch = self.service.settingsStore.autoCheckOnLaunch
        self.cleanupAfterInstall = self.service.settingsStore.cleanupAfterInstall
        self.lastCheckedAt = self.service.settingsStore.lastCheckedAt
        refreshDownloadDirectoryState()
    }

    var bundleInfo: AppBundleInfo { service.currentBundleInfo }
    var releasesPageURL: URL { service.releasesPageURL }
    var hasSidebarBadge: Bool { sidebarBadgeLabel != nil }

    var sidebarBadgeLabel: String? {
        switch phase {
        case .readyToInstall:
            return "待安装"
        case .downloading, .verifyingAndPreparing, .installing:
            return "更新中"
        case .updateAvailable:
            return "有更新"
        case let .failed(_, release):
            return (release ?? availableRelease) != nil ? "有更新" : nil
        case .idle, .checking, .upToDate:
            return availableRelease != nil ? "有更新" : nil
        }
    }

    var isBusyDownloadingOrInstalling: Bool {
        switch phase {
        case .downloading, .verifyingAndPreparing, .installing:
            return true
        case .idle, .checking, .upToDate, .updateAvailable, .readyToInstall, .failed:
            return false
        }
    }

    var canRestorePreparedPackage: Bool {
        guard let existingPackage = preparedPackage else { return false }
        return isPreparedPackageValid(existingPackage, matching: existingPackage.release)
    }

    var currentInstallTarget: AppUpdateInstallTarget {
        if case let .readyToInstall(package) = phase {
            return package.installTarget
        }
        return service.resolveInstallTarget()
    }

    func handleAppStartup(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard !hasHandledStartup, !isTerminating else { return }
        hasHandledStartup = true
        // Mock 模式绝不读取或清理真实升级收据与真实下载安装包。
        guard !isMock else { return }

        let updatedFromArgument = Self.extractUpdatedFromArgument(in: arguments)
        if let report = service.performStartupCleanup(updatedFromArgument: updatedFromArgument),
           report.updatedToVersion != nil {
            startupUpdateNotice = report
            scheduleStartupNoticeAutoDismiss()
        }

        guard autoCheckOnLaunch else { return }
        startupCheckTask?.cancel()
        startupCheckTask = Task { [weak self] in
            // 延迟约 1.5 秒再检查，避开启动期的本地数据库与音乐状态采样高峰。
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self, !self.isTerminating else { return }
            await self.checkForUpdates(userInitiated: false)
        }
    }

    func checkForUpdates(userInitiated: Bool) async {
        guard !isTerminating, !isBusyDownloadingOrInstalling else { return }
        if !userInitiated, case .readyToInstall = phase { return }

        checkTask?.cancel()
        checkSequence += 1
        let sequence = checkSequence

        let task = Task { [weak self] in
            guard let self, !Task.isCancelled, !self.isTerminating else { return }
            self.phase = .checking
            do {
                let outcome = try await self.service.checkForUpdates(respectIgnoredTag: !userInitiated)
                guard sequence == self.checkSequence, !Task.isCancelled, !self.isTerminating else { return }
                self.lastCheckedAt = self.service.settingsStore.lastCheckedAt
                self.applyCheckOutcome(outcome, userInitiated: userInitiated)
            } catch is CancellationError {
                self.restoreIdleOrPreviousReleaseIfCurrent(sequence: sequence)
            } catch AppUpdateError.downloadCancelled {
                self.restoreIdleOrPreviousReleaseIfCurrent(sequence: sequence)
            } catch {
                self.handleCheckFailure(error, sequence: sequence, userInitiated: userInitiated)
            }
        }
        checkTask = task
        await task.value
    }

    func startDownloadAndPrepare() {
        guard !isTerminating, !isBusyDownloadingOrInstalling else { return }
        let targetRelease = resolvedTargetReleaseForDownload()
        guard !isMock else {
            phase = .failed(message: "离线模拟模式下不支持下载或准备真实安装包。", release: targetRelease)
            return
        }
        guard let targetRelease else { return }

        checkTask?.cancel()
        checkSequence += 1
        cleanupUnusedPreparedPackage()

        packageSequence += 1
        let sequence = packageSequence
        let initialProgress = AppUpdateDownloadProgress(
            bytesWritten: 0,
            totalBytes: targetRelease.preferredAsset?.sizeBytes
        )
        phase = .downloading(targetRelease, initialProgress)

        packageFetchTask = Task { [weak self] in
            await self?.runDownloadAndPrepare(targetRelease: targetRelease, sequence: sequence)
        }
    }

    func cancelDownload() {
        packageSequence += 1
        packageFetchTask?.cancel()
        packageFetchTask = nil
        switch phase {
        case .downloading, .verifyingAndPreparing:
            phase = availableRelease.map(UpdatePhase.updateAvailable) ?? .idle
        case .idle, .checking, .upToDate, .updateAvailable, .readyToInstall, .installing, .failed:
            break
        }
    }

    func installAndRelaunch() {
        guard !isTerminating, case let .readyToInstall(package) = phase else { return }
        guard !isMock else {
            phase = .failed(message: "离线模拟模式下不支持执行应用替换与重启。", release: package.release)
            return
        }
        guard isPreparedPackageValid(package, matching: package.release) else {
            cleanupUnusedPreparedPackage()
            availableRelease = package.release
            phase = .failed(message: "待安装的应用包已从磁盘移除，请重新下载更新。", release: package.release)
            return
        }
        phase = .installing(package.release)
        do {
            try service.installAndRelaunch(package)
            // 暂存目录与替换流程已移交脱离主进程的更新脚本，不能在退出前删掉。
            preparedPackage = nil
            scheduleTerminationWatch(for: package.release)
            NSApplication.shared.terminate(nil)
        } catch {
            service.cleanupPreparedPackage(package)
            preparedPackage = nil
            phase = .failed(message: Self.describeError(error), release: package.release)
        }
    }

    func restorePreparedPackage() {
        guard let existingPackage = preparedPackage,
              isPreparedPackageValid(existingPackage, matching: existingPackage.release) else {
            cleanupUnusedPreparedPackage()
            phase = availableRelease.map(UpdatePhase.updateAvailable) ?? .idle
            return
        }
        availableRelease = existingPackage.release
        phase = .readyToInstall(existingPackage)
    }

    func chooseDownloadDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择安装包下载文件夹"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try service.settingsStore.setCustomDownloadDirectory(url)
            downloadDirectoryMessage = nil
            refreshDownloadDirectoryState()
        } catch {
            downloadDirectoryMessage = Self.describeError(error)
        }
    }

    func resetDownloadDirectory() {
        do {
            try service.settingsStore.setCustomDownloadDirectory(nil)
            downloadDirectoryMessage = nil
            refreshDownloadDirectoryState()
        } catch {
            downloadDirectoryMessage = Self.describeError(error)
        }
    }

    func ignoreAvailableRelease() {
        if let targetRelease = resolvedTargetReleaseForDownload() {
            service.ignoreRelease(tagName: targetRelease.tagName)
        }
        cleanupUnusedPreparedPackage()
        availableRelease = nil
        switch phase {
        case .updateAvailable, .readyToInstall, .failed:
            phase = .idle
        case .idle, .checking, .upToDate, .downloading, .verifyingAndPreparing, .installing:
            break
        }
        isUpdateSheetPresented = false
    }

    func revealPreparedPackageInFinder(_ package: AppUpdatePreparedPackage) {
        NSWorkspace.shared.activateFileViewerSelecting([package.archiveURL])
    }

    func openApplicationsFolder(for destinationURL: URL) {
        NSWorkspace.shared.open(destinationURL.deletingLastPathComponent())
    }

    func openReleasesPage() { NSWorkspace.shared.open(service.releasesPageURL) }
    func openReleasePage(_ release: AppReleaseInfo) { NSWorkspace.shared.open(release.htmlURL) }
    func openUpdateModal() { isUpdateSheetPresented = true }

    func dismissUpdateModal() {
        isUpdateSheetPresented = false
        if case .failed = phase, canRestorePreparedPackage {
            restorePreparedPackage()
        }
    }

    func openUpdateSheetFromUserAction() {
        isUpdateSheetPresented = true
        switch phase {
        case .idle, .upToDate, .failed(_, nil):
            Task { await checkForUpdates(userInitiated: true) }
        case .checking, .updateAvailable, .downloading, .verifyingAndPreparing, .readyToInstall, .installing, .failed:
            break
        }
    }

    func dismissStartupNotice() {
        startupNoticeDismissTask?.cancel()
        startupNoticeDismissTask = nil
        startupUpdateNotice = nil
    }

    func prepareForTermination() {
        isTerminating = true
        startupCheckTask?.cancel()
        startupCheckTask = nil
        startupNoticeDismissTask?.cancel()
        startupNoticeDismissTask = nil
        checkTask?.cancel()
        checkTask = nil
        packageFetchTask?.cancel()
        packageFetchTask = nil
        installTerminationWatchTask?.cancel()
        installTerminationWatchTask = nil
        cleanupMockEnvironmentIfNeeded()
        if case .installing = phase { return }
        cleanupUnusedPreparedPackage()
    }
}
