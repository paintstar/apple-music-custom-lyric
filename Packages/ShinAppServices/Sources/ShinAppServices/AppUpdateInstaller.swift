import Foundation
import os

/// 外部校验与解包工具的输出结果。
public struct AppUpdateProcessOutput: Equatable, Sendable {
    public let terminationStatus: Int32
    public let stdout: String
    public let stderr: String

    public init(terminationStatus: Int32, stdout: String, stderr: String) {
        self.terminationStatus = terminationStatus
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// 隔离更新器子进程调用的抽象协议（便于离线单测注入 Mock）。
public protocol AppUpdateProcessRunning: Sendable {
    func run(executablePath: String, arguments: [String]) async throws -> AppUpdateProcessOutput
    func launchDetached(executablePath: String, arguments: [String]) throws
}

private final class ProcessExecutionState: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var runningProcess: Process?
    private var cancelled = false
    private var timedOut = false

    func attach(_ process: Process) -> Bool {
        lock.withLock {
            guard !cancelled && !timedOut else { return false }
            runningProcess = process
            return true
        }
    }

    func markCancelled() {
        let target = lock.withLock { () -> Process? in
            cancelled = true
            return runningProcess
        }
        target?.terminate()
    }

    func markTimedOut() {
        let target = lock.withLock { () -> Process? in
            timedOut = true
            return runningProcess
        }
        target?.terminate()
    }

    func status() -> (cancelled: Bool, timedOut: Bool) {
        lock.withLock { (cancelled, timedOut) }
    }
}

/// 基于 Foundation `Process` 的默认子进程执行器；仅放行受控系统工具路径并带超时与取消保护。
public struct FoundationAppUpdateProcessRunner: AppUpdateProcessRunning, Sendable {
    static let allowedRunExecutables: Set<String> = [
        "/usr/bin/ditto",
        "/usr/bin/hdiutil",
        "/usr/bin/codesign"
    ]
    static let allowedDetachedExecutable = "/bin/zsh"

    private let processTimeout: TimeInterval

    public init(processTimeout: TimeInterval = 60) {
        self.processTimeout = max(1, processTimeout)
    }

    public func run(executablePath: String, arguments: [String]) async throws -> AppUpdateProcessOutput {
        guard Self.allowedRunExecutables.contains(executablePath) else {
            throw AppUpdateError.extractionFailed("不允许调用未授权系统工具：\(executablePath)")
        }
        let state = ProcessExecutionState()
        return try await withTaskCancellationHandler {
            try await executeAllowedProcess(executablePath: executablePath, arguments: arguments, state: state)
        } onCancel: {
            state.markCancelled()
        }
    }

    private func executeAllowedProcess(
        executablePath: String,
        arguments: [String],
        state: ProcessExecutionState
    ) async throws -> AppUpdateProcessOutput {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let stdoutChunks = OSAllocatedUnfairLock(initialState: Data())
            let stderrChunks = OSAllocatedUnfairLock(initialState: Data())
            let statusLock = OSAllocatedUnfairLock(initialState: Int32(-1))
            let group = DispatchGroup()
            group.enter()
            group.enter()
            group.enter()

            attachPipeReader(stdoutPipe.fileHandleForReading, storage: stdoutChunks, group: group)
            attachPipeReader(stderrPipe.fileHandleForReading, storage: stderrChunks, group: group)
            process.terminationHandler = { terminated in
                statusLock.withLock { $0 = terminated.terminationStatus }
                group.leave()
            }

            let timeoutWork = DispatchWorkItem { state.markTimedOut() }
            guard state.attach(process) else {
                clearHandlers(stdoutPipe: stdoutPipe, stderrPipe: stderrPipe, process: process)
                continuation.resume(throwing: AppUpdateError.extractionFailed("系统工具调用在启动前被取消。"))
                return
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + processTimeout, execute: timeoutWork)
            do {
                try process.run()
            } catch {
                timeoutWork.cancel()
                clearHandlers(stdoutPipe: stdoutPipe, stderrPipe: stderrPipe, process: process)
                continuation.resume(throwing: error)
                return
            }

            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                timeoutWork.cancel()
                let flags = state.status()
                if flags.cancelled {
                    continuation.resume(throwing: AppUpdateError.extractionFailed("已取消系统工具执行：\(executablePath)"))
                } else if flags.timedOut {
                    let seconds = Int(self.processTimeout)
                    continuation.resume(throwing: AppUpdateError.extractionFailed("执行系统工具超时（超过 \(seconds) 秒）：\(executablePath)"))
                } else {
                    let stdout = String(data: stdoutChunks.withLock { $0 }, encoding: .utf8) ?? ""
                    let stderr = String(data: stderrChunks.withLock { $0 }, encoding: .utf8) ?? ""
                    continuation.resume(returning: AppUpdateProcessOutput(
                        terminationStatus: statusLock.withLock { $0 },
                        stdout: stdout,
                        stderr: stderr
                    ))
                }
            }
        }
    }

    public func launchDetached(executablePath: String, arguments: [String]) throws {
        guard executablePath == Self.allowedDetachedExecutable else {
            throw AppUpdateError.installerLaunchFailed("不允许启动非授权安装宿主：\(executablePath)")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private func clearHandlers(stdoutPipe: Pipe, stderrPipe: Pipe, process: Process) {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
    }

    private func attachPipeReader(
        _ handle: FileHandle,
        storage: OSAllocatedUnfairLock<Data>,
        group: DispatchGroup
    ) {
        let finished = OSAllocatedUnfairLock(initialState: false)
        handle.readabilityHandler = { readable in
            let chunk = readable.availableData
            if chunk.isEmpty {
                readable.readabilityHandler = nil
                let shouldLeave = finished.withLock { flag in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if shouldLeave { group.leave() }
            } else {
                storage.withLock { $0.append(chunk) }
            }
        }
    }
}

/// 负责安装包哈希校验、解包验签、原子替换重启与启动后旧安装包清理。
public final class AppUpdateInstaller: Sendable {
    static let atomicReplaceScript = #"""
    set -u
    OLD_PID="$1"
    TARGET_APP="$2"
    NEW_APP="$3"
    STAGING_DIR="$4"
    OLD_COPY="$5"
    OLD_VERSION="$6"

    WAITED=0
    while /bin/kill -0 "$OLD_PID" 2>/dev/null; do
      if [ "$WAITED" -ge 300 ]; then
        exit 1
      fi
      /bin/sleep 0.1
      WAITED=$((WAITED + 1))
    done

    TARGET_PARENT="$(/usr/bin/dirname "$TARGET_APP")"
    STAGE_LOCAL_DIR="$(/usr/bin/mktemp -d "$TARGET_PARENT/.ShinApple-new.XXXXXX")" || exit 1
    STAGE_LOCAL_APP="$STAGE_LOCAL_DIR/ShinApple.app"
    if ! /usr/bin/ditto "$NEW_APP" "$STAGE_LOCAL_APP"; then
      /bin/rm -rf "$STAGE_LOCAL_DIR" || true
      exit 1
    fi

    BACKUP_DIR=""
    BACKUP_APP=""
    if [ -e "$TARGET_APP" ] || [ -L "$TARGET_APP" ]; then
      BACKUP_DIR="$(/usr/bin/mktemp -d "$TARGET_PARENT/.ShinApple-old.XXXXXX")" || {
        /bin/rm -rf "$STAGE_LOCAL_DIR" || true
        exit 1
      }
      BACKUP_APP="$BACKUP_DIR/ShinApple.app"
      if ! /bin/mv "$TARGET_APP" "$BACKUP_APP"; then
        /bin/rm -rf "$BACKUP_DIR" "$STAGE_LOCAL_DIR" || true
        exit 1
      fi
    fi

    if ! /bin/mv "$STAGE_LOCAL_APP" "$TARGET_APP"; then
      if [ -e "$TARGET_APP" ] || [ -L "$TARGET_APP" ]; then
        /bin/rm -rf "$TARGET_APP" || true
      fi
      if [ -n "$BACKUP_APP" ] && { [ -e "$BACKUP_APP" ] || [ -L "$BACKUP_APP" ]; }; then
        /bin/mv "$BACKUP_APP" "$TARGET_APP" || true
      fi
      if [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ]; then
        /bin/chmod -R u+w "$BACKUP_DIR" 2>/dev/null || true
        /bin/rm -rf "$BACKUP_DIR" || true
      fi
      /bin/rm -rf "$STAGE_LOCAL_DIR" || true
      exit 1
    fi

    /bin/rm -rf "$STAGE_LOCAL_DIR" || true
    if [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ]; then
      /bin/chmod -R u+w "$BACKUP_DIR" 2>/dev/null || true
      /bin/rm -rf "$BACKUP_DIR" || true
    fi

    if [ -n "$STAGING_DIR" ] && [ -d "$STAGING_DIR" ]; then
      /bin/chmod -R u+w "$STAGING_DIR" 2>/dev/null || true
      /bin/rm -rf "$STAGING_DIR" || true
    fi

    if [ -n "$OLD_COPY" ] && { [ -e "$OLD_COPY" ] || [ -L "$OLD_COPY" ]; } && [ "$OLD_COPY" != "$TARGET_APP" ]; then
      TRASHED=0
      if [ -n "${HOME:-}" ] && [ -d "$HOME/.Trash" ]; then
        BASE_NAME="$(/usr/bin/basename "$OLD_COPY" .app)"
        STAMP="$(/bin/date +%s)"
        TRASH_DEST="$HOME/.Trash/${BASE_NAME}-old-${STAMP}-$$.app"
        ATTEMPT=0
        while [ -e "$TRASH_DEST" ] || [ -L "$TRASH_DEST" ]; do
          ATTEMPT=$((ATTEMPT + 1))
          TRASH_DEST="$HOME/.Trash/${BASE_NAME}-old-${STAMP}-$$-${ATTEMPT}.app"
        done
        if /bin/mv "$OLD_COPY" "$TRASH_DEST"; then
          TRASHED=1
        fi
      fi
      if [ "$TRASHED" -eq 0 ]; then
        /bin/chmod -R u+w "$OLD_COPY" 2>/dev/null || true
        /bin/rm -rf "$OLD_COPY" || true
      fi
    fi

    /usr/bin/open -n "$TARGET_APP" --args --updated-from "$OLD_VERSION"
    """#

    private let processRunner: any AppUpdateProcessRunning
    let temporaryRootDirectory: URL
    let applicationsDirectoryURL: URL
    let systemDownloadsDirectoryURL: URL?

    public init(
        processRunner: any AppUpdateProcessRunning = FoundationAppUpdateProcessRunner(),
        temporaryRootDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
        applicationsDirectoryURL: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
        systemDownloadsDirectoryURL: URL? = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    ) {
        self.processRunner = processRunner
        self.temporaryRootDirectory = temporaryRootDirectory.standardizedFileURL
        self.applicationsDirectoryURL = applicationsDirectoryURL.standardizedFileURL
        self.systemDownloadsDirectoryURL = systemDownloadsDirectoryURL?.standardizedFileURL
    }

    /// 在隔离暂存目录中解包 `.zip` 或 `.dmg`，验证唯一 `.app`、`Info.plist` 与代码签名。
    public func extractAndVerify(
        archiveURL: URL,
        kind: AppReleaseArchiveKind,
        expectedVersion: AppSemanticVersion,
        expectedBundleIdentifier: String
    ) async throws -> AppUpdateExtractedBundle {
        let fileManager = FileManager.default
        let stagingDir = temporaryRootDirectory.appendingPathComponent("shinapple-update-\(UUID().uuidString)", isDirectory: true)
        let unpackedDir = stagingDir.appendingPathComponent("unpacked", isDirectory: true)
        try fileManager.createDirectory(at: unpackedDir, withIntermediateDirectories: true)

        do {
            switch kind {
            case .zip:
                try await unpackZip(archiveURL: archiveURL, into: unpackedDir)
            case .dmg:
                try await unpackDmg(archiveURL: archiveURL, into: unpackedDir)
            }

            let appURL = try locateSingleAppBundle(in: unpackedDir)
            let (shortVersion, bundleID) = try validateAppBundle(
                appURL: appURL,
                expectedVersion: expectedVersion,
                expectedBundleIdentifier: expectedBundleIdentifier
            )
            try await verifyCodeSignature(appURL: appURL)
            return AppUpdateExtractedBundle(
                stagingDirectoryURL: stagingDir,
                verifiedAppURL: appURL,
                verifiedShortVersion: shortVersion,
                verifiedBundleIdentifier: bundleID
            )
        } catch {
            try? fileManager.removeItem(at: stagingDir)
            throw error
        }
    }

    /// 写入升级收据并脱敏启动 `/bin/zsh` 等待当前进程退出后原子替换并重启。
    public func launchDetachedInstaller(
        preparedPackage: AppUpdatePreparedPackage,
        currentVersion: String,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        settingsStore: AppUpdateSettingsStore,
        downloadDirectoryURL: URL
    ) throws {
        let (targetAppURL, cleanupOldAppURL): (URL, URL?)
        switch preparedPackage.installTarget {
        case let .replaceRunningApp(destinationURL, oldAppURL):
            (targetAppURL, cleanupOldAppURL) = (destinationURL, oldAppURL)
        case let .installToApplications(destinationURL, oldAppURL):
            (targetAppURL, cleanupOldAppURL) = (destinationURL, oldAppURL)
        case let .developmentBuild(runningURL, _, _):
            throw AppUpdateError.developmentBuildBlocked(runningURL.path)
        case let .readOnlyDestination(reason, _):
            throw AppUpdateError.installTargetNotWritable(reason)
        }

        guard currentPID > 0 else {
            throw AppUpdateError.installerLaunchFailed("当前进程标识无效。")
        }
        guard Self.isSafeVersionToken(currentVersion) else {
            throw AppUpdateError.installerLaunchFailed("当前版本号标识包含非法字符。")
        }

        try Self.validateAppBundlePath(targetAppURL, label: "目标应用路径")
        try Self.validateAppBundlePath(preparedPackage.verifiedAppURL, label: "待替换应用路径")
        try Self.validateStagingPath(preparedPackage.stagingDirectoryURL)
        if let cleanupOldAppURL {
            try Self.validateAppBundlePath(cleanupOldAppURL, label: "旧副本路径")
        }

        do {
            try verifyPreparedBundleExistsOnDisk(
                appURL: preparedPackage.verifiedAppURL,
                expectedBundleIdentifier: preparedPackage.verifiedBundleIdentifier
            )
        } catch {
            try? FileManager.default.removeItem(at: preparedPackage.stagingDirectoryURL)
            throw error
        }

        settingsStore.pendingReceipt = AppUpdateReceipt(
            previousVersion: currentVersion,
            targetVersion: preparedPackage.release.version.displayString,
            installedAppPath: targetAppURL.path,
            archivePath: preparedPackage.archiveURL.path,
            downloadDirectoryPath: downloadDirectoryURL.path,
            shouldCleanupArchives: settingsStore.cleanupAfterInstall
        )

        let args = [
            "-c",
            Self.atomicReplaceScript,
            "shinapple-updater",
            String(currentPID),
            targetAppURL.path,
            preparedPackage.verifiedAppURL.path,
            preparedPackage.stagingDirectoryURL.path,
            cleanupOldAppURL?.path ?? "",
            currentVersion
        ]
        do {
            try processRunner.launchDetached(executablePath: "/bin/zsh", arguments: args)
        } catch {
            settingsStore.pendingReceipt = nil
            throw AppUpdateError.installerLaunchFailed(error.localizedDescription)
        }
    }

    // MARK: - 内部解包与验签调用

    private func unpackZip(archiveURL: URL, into unpackedDir: URL) async throws {
        let output = try await processRunner.run(
            executablePath: "/usr/bin/ditto",
            arguments: ["-xk", archiveURL.path, unpackedDir.path]
        )
        guard output.terminationStatus == 0 else {
            throw AppUpdateError.extractionFailed("ZIP 解压失败：\(output.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    private func unpackDmg(archiveURL: URL, into unpackedDir: URL) async throws {
        let attachOutput = try await processRunner.run(
            executablePath: "/usr/bin/hdiutil",
            arguments: ["attach", "-nobrowse", "-readonly", "-plist", archiveURL.path]
        )
        guard attachOutput.terminationStatus == 0 else {
            let detail = attachOutput.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppUpdateError.extractionFailed("挂载 DMG 失败：\(detail)")
        }
        let mountPoint = try parseMountPoint(fromPlistString: attachOutput.stdout)

        do {
            let mountURL = URL(fileURLWithPath: mountPoint, isDirectory: true)
            let mountedAppURL = try locateSingleAppBundle(in: mountURL)
            let targetCopyURL = unpackedDir.appendingPathComponent(mountedAppURL.lastPathComponent, isDirectory: true)
            let copyOutput = try await processRunner.run(
                executablePath: "/usr/bin/ditto",
                arguments: [mountedAppURL.path, targetCopyURL.path]
            )
            guard copyOutput.terminationStatus == 0 else {
                let detail = copyOutput.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw AppUpdateError.extractionFailed("从 DMG 复制应用失败：\(detail)")
            }
            _ = try? await processRunner.run(executablePath: "/usr/bin/hdiutil", arguments: ["detach", mountPoint, "-force"])
        } catch {
            _ = try? await processRunner.run(executablePath: "/usr/bin/hdiutil", arguments: ["detach", mountPoint, "-force"])
            throw error
        }
    }

    private func verifyCodeSignature(appURL: URL) async throws {
        let output = try await processRunner.run(
            executablePath: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", appURL.path]
        )
        guard output.terminationStatus == 0 else {
            let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppUpdateError.codeSignatureInvalid(detail.isEmpty ? "codesign 返回状态 \(output.terminationStatus)" : detail)
        }
    }
}
