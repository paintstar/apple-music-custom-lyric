import CoreAudio
import Foundation
import os
import ShinAppServices

/// 只读监听 macOS 默认音频输出设备的硬件与缓冲延迟（毫秒）。
///
/// - 仅调用公开 CoreAudio HAL 属性读取与变更通知 API，不触碰音频流或私有接口；
/// - 渲染热路径通过 `currentOutputLatencyMs` 做 O(1) 锁内读取，绝不在主线程或帧回调同步查询 HAL；
/// - 默认输出设备切换或采样率/延迟/安全偏移/缓冲区/流配置变化时在后台串行队列重算并按需通知宿主。
final class CoreAudioOutputLatencyMonitor: AudioOutputLatencyProviding, @unchecked Sendable {
    private struct ListenerBox: @unchecked Sendable {
        let block: AudioObjectPropertyListenerBlock
    }

    private struct TeardownSnapshot: Sendable {
        let systemListener: ListenerBox?
        let deviceID: AudioDeviceID
        let deviceListener: ListenerBox?
        let addresses: [AudioObjectPropertyAddress]
    }

    private struct PreviousDeviceSnapshot: Sendable {
        let isStopped: Bool
        let deviceID: AudioDeviceID
        let listener: ListenerBox?
        let addresses: [AudioObjectPropertyAddress]
    }

    private struct State: Sendable {
        var cachedLatencyMs: Int64 = 0
        var monitoredDeviceID = AudioDeviceID(kAudioObjectUnknown)
        var isStopped = false
        var onLatencyChanged: (@Sendable (Int64) -> Void)?
        var systemListener: ListenerBox?
        var deviceListener: ListenerBox?
        var registeredDeviceAddresses: [AudioObjectPropertyAddress] = []
    }

    private static let defaultOutputDeviceAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private static let monitoredDeviceAddresses: [AudioObjectPropertyAddress] = [
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyLatency,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertySafetyOffset,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    ]

    private let queue = DispatchQueue(label: "com.shinapple.audio-output-latency", qos: .utility)
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    init(onLatencyChanged: (@Sendable (Int64) -> Void)? = nil) {
        let initialDeviceID = Self.queryDefaultOutputDeviceID()
        let initialLatencyMs = Self.queryOutputLatencyMs(for: initialDeviceID)
        stateLock.withLock { state in
            state.cachedLatencyMs = initialLatencyMs
            state.monitoredDeviceID = initialDeviceID
            state.onLatencyChanged = onLatencyChanged
        }
        registerSystemListener()
        registerDeviceListeners(for: initialDeviceID)
    }

    deinit {
        stop()
    }

    var currentOutputLatencyMs: Int64 {
        stateLock.withLock { $0.cachedLatencyMs }
    }

    func setOnLatencyChanged(_ handler: (@Sendable (Int64) -> Void)?) {
        stateLock.withLock { state in
            guard !state.isStopped else { return }
            state.onLatencyChanged = handler
        }
    }

    func stop() {
        let teardown: TeardownSnapshot? = stateLock.withLock { state in
            guard !state.isStopped else { return nil }
            state.isStopped = true
            state.onLatencyChanged = nil
            let result = TeardownSnapshot(
                systemListener: state.systemListener,
                deviceID: state.monitoredDeviceID,
                deviceListener: state.deviceListener,
                addresses: state.registeredDeviceAddresses
            )
            state.systemListener = nil
            state.deviceListener = nil
            state.registeredDeviceAddresses = []
            state.monitoredDeviceID = AudioDeviceID(kAudioObjectUnknown)
            return result
        }
        guard let teardown else { return }
        if let systemListener = teardown.systemListener {
            var address = Self.defaultOutputDeviceAddress
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                queue,
                systemListener.block
            )
        }
        if let deviceListener = teardown.deviceListener,
           teardown.deviceID != AudioDeviceID(kAudioObjectUnknown) {
            removeDeviceListeners(
                from: teardown.deviceID,
                listener: deviceListener,
                addresses: teardown.addresses
            )
        }
    }

    // MARK: - 静态 HAL 查询

    static func queryDefaultOutputDeviceID() -> AudioDeviceID {
        readScalarProperty(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            scope: kAudioObjectPropertyScopeGlobal,
            initial: AudioDeviceID(kAudioObjectUnknown)
        ) ?? AudioDeviceID(kAudioObjectUnknown)
    }

    static func queryOutputLatencyMs(for deviceID: AudioDeviceID) -> Int64 {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return 0 }
        let sampleRate = readScalarProperty(
            deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioObjectPropertyScopeGlobal,
            initial: Float64(0)
        ) ?? readScalarProperty(
            deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioObjectPropertyScopeOutput,
            initial: Float64(0)
        ) ?? 0
        guard sampleRate.isFinite, sampleRate > 0 else { return 0 }

        let deviceLatencyFrames = readScalarProperty(
            deviceID,
            selector: kAudioDevicePropertyLatency,
            scope: kAudioObjectPropertyScopeOutput,
            initial: UInt32(0)
        ) ?? 0
        let safetyOffsetFrames = readScalarProperty(
            deviceID,
            selector: kAudioDevicePropertySafetyOffset,
            scope: kAudioObjectPropertyScopeOutput,
            initial: UInt32(0)
        ) ?? 0
        let bufferFrameSize = readScalarProperty(
            deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioObjectPropertyScopeOutput,
            initial: UInt32(0)
        ) ?? 0
        let streamLatencyFrames = queryMaxOutputStreamLatencyFrames(for: deviceID)

        return LyricsAudioLatencyCompensator.computeOutputLatencyMs(
            sampleRate: sampleRate,
            deviceLatencyFrames: deviceLatencyFrames,
            safetyOffsetFrames: safetyOffsetFrames,
            bufferFrameSize: bufferFrameSize,
            streamLatencyFrames: streamLatencyFrames
        )
    }

    private static func queryMaxOutputStreamLatencyFrames(for deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return 0 }
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard sizeStatus == noErr, dataSize >= UInt32(MemoryLayout<AudioStreamID>.stride) else { return 0 }

        let count = Int(dataSize) / MemoryLayout<AudioStreamID>.stride
        var streamIDs = [AudioStreamID](repeating: AudioStreamID(kAudioObjectUnknown), count: count)
        let readStatus = streamIDs.withUnsafeMutableBytes { rawBuffer -> OSStatus in
            guard let baseAddress = rawBuffer.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, baseAddress)
        }
        guard readStatus == noErr else { return 0 }

        let actualCount = min(count, Int(dataSize) / MemoryLayout<AudioStreamID>.stride)
        var maxLatency: UInt32 = 0
        for streamID in streamIDs.prefix(actualCount) where streamID != AudioStreamID(kAudioObjectUnknown) {
            let latency = readScalarProperty(
                streamID,
                selector: kAudioStreamPropertyLatency,
                scope: kAudioObjectPropertyScopeGlobal,
                initial: UInt32(0)
            ) ?? 0
            if latency > maxLatency {
                maxLatency = latency
            }
        }
        return maxLatency
    }

    private static func readScalarProperty<T>(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        initial: T
    ) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &address) else { return nil }
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
        }
        return status == noErr ? value : nil
    }

    // MARK: - 监听注册与响应

    private func registerSystemListener() {
        let listener = ListenerBox { [weak self] _, _ in
            self?.handleDefaultOutputDeviceChanged()
        }
        var address = Self.defaultOutputDeviceAddress
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue,
            listener.block
        )
        guard status == noErr else { return }

        let shouldImmediatelyRemove = stateLock.withLock { state -> Bool in
            if state.isStopped { return true }
            state.systemListener = listener
            return false
        }
        if shouldImmediatelyRemove {
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                queue,
                listener.block
            )
        }
    }

    private func registerDeviceListeners(for deviceID: AudioDeviceID) {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return }
        let listener = ListenerBox { [weak self] _, _ in
            self?.handleMonitoredDevicePropertyChanged()
        }
        var registered: [AudioObjectPropertyAddress] = []
        for var address in Self.monitoredDeviceAddresses {
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, queue, listener.block)
            if status == noErr {
                registered.append(address)
            }
        }
        guard !registered.isEmpty else { return }

        let registeredSnapshot = registered
        let shouldImmediatelyRemove = stateLock.withLock { state -> Bool in
            if state.isStopped || state.monitoredDeviceID != deviceID { return true }
            state.deviceListener = listener
            state.registeredDeviceAddresses = registeredSnapshot
            return false
        }
        if shouldImmediatelyRemove {
            removeDeviceListeners(from: deviceID, listener: listener, addresses: registeredSnapshot)
        }
    }

    private func removeDeviceListeners(
        from deviceID: AudioDeviceID,
        listener: ListenerBox,
        addresses: [AudioObjectPropertyAddress]
    ) {
        for var address in addresses {
            _ = AudioObjectRemovePropertyListenerBlock(deviceID, &address, queue, listener.block)
        }
    }

    private func handleDefaultOutputDeviceChanged() {
        let previous = stateLock.withLock { state in
            PreviousDeviceSnapshot(
                isStopped: state.isStopped,
                deviceID: state.monitoredDeviceID,
                listener: state.deviceListener,
                addresses: state.registeredDeviceAddresses
            )
        }
        guard !previous.isStopped else { return }

        let nextDeviceID = Self.queryDefaultOutputDeviceID()
        if nextDeviceID != previous.deviceID {
            if let oldListener = previous.listener,
               previous.deviceID != AudioDeviceID(kAudioObjectUnknown) {
                removeDeviceListeners(
                    from: previous.deviceID,
                    listener: oldListener,
                    addresses: previous.addresses
                )
            }
            let stillRunning = stateLock.withLock { state -> Bool in
                guard !state.isStopped else { return false }
                state.monitoredDeviceID = nextDeviceID
                state.deviceListener = nil
                state.registeredDeviceAddresses = []
                return true
            }
            guard stillRunning else { return }
            registerDeviceListeners(for: nextDeviceID)
        }

        recomputeAndNotifyIfChanged(for: nextDeviceID)
    }

    private func handleMonitoredDevicePropertyChanged() {
        let deviceID = stateLock.withLock { state -> AudioDeviceID? in
            guard !state.isStopped else { return nil }
            return state.monitoredDeviceID
        }
        guard let deviceID else { return }
        recomputeAndNotifyIfChanged(for: deviceID)
    }

    private func recomputeAndNotifyIfChanged(for deviceID: AudioDeviceID) {
        let newLatencyMs = Self.queryOutputLatencyMs(for: deviceID)
        let callback: ((@Sendable (Int64) -> Void), Int64)? = stateLock.withLock { state in
            guard !state.isStopped, state.monitoredDeviceID == deviceID else { return nil }
            guard newLatencyMs != state.cachedLatencyMs else { return nil }
            state.cachedLatencyMs = newLatencyMs
            guard let handler = state.onLatencyChanged else { return nil }
            return (handler, newLatencyMs)
        }
        callback?.0(callback?.1 ?? newLatencyMs)
    }
}
