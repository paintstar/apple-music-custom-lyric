import AppKit
import SwiftUI

// MARK: - 打轴模式快捷键动作

/// 歌词编辑器「空格打轴模式」下拦截的本地键盘动作。
enum LyricsTapSyncKeyAction: Equatable, Sendable {
    /// Space：写入当前权威播放时间并自动推进下一行。
    case stamp
    /// ↑：光标上移一行。
    case moveUp
    /// ↓：光标下移一行。
    case moveDown
    /// ⌫：当前行已打轴则清除时间戳，未打轴则回退上一行。
    case clearOrStepBack
    /// ←：快退 3 秒重听。
    case rewind
    /// →：快进 3 秒。
    case fastForward
    /// ⌘Z：草稿撤销。
    case undo
    /// ⇧⌘Z：草稿重做。
    case redo
}

// MARK: - AppKit 本地键盘监听器

/// 安全、可取消的打轴模式 AppKit 本地键盘监听器。
///
/// 生命周期与隔离保证：
/// - 普通编辑模式绝不安装监听器；仅显式进入打轴模式后才调用 `start`；
/// - 退出打轴模式、`onDisappear`、`deinit` 或关闭编辑器时立即 `NSEvent.removeMonitor` 并置 `nil`；
/// - 仅在当前编辑器窗口为 keyWindow、无子 sheet/模态窗口、且焦点不在 `NSText` / `NSTextView` / `NSTextField` 时拦截；
/// - 未匹配的按键（如 `Esc`、`⌘Return`）原样放行。
@MainActor
final class LyricsTapSyncKeyMonitor: ObservableObject {

    private enum KeyCode {
        static let space: UInt16 = 49
        static let deleteBackward: UInt16 = 51
        static let forwardDelete: UInt16 = 117
        static let leftArrow: UInt16 = 123
        static let rightArrow: UInt16 = 124
        static let downArrow: UInt16 = 125
        static let upArrow: UInt16 = 126
    }

    private struct ClassifiedKey {
        let action: LyricsTapSyncKeyAction
        let allowRepeat: Bool
    }

    weak var targetWindow: NSWindow?
    /// 外部挂起标志（如弹出 AI 预览子 sheet 或放弃确认框期间暂停拦截）。
    var isSuspended = false
    private var monitor: Any?
    private var shouldHandle: (@MainActor () -> Bool)?
    private var onAction: (@MainActor (LyricsTapSyncKeyAction) -> Void)?

    var isRunning: Bool { monitor != nil }

    /// 安装本地键盘监听；若已有旧监听会先移除，保证绝不重复注册或泄漏。
    func start(
        shouldHandle: @escaping @MainActor () -> Bool,
        onAction: @escaping @MainActor (LyricsTapSyncKeyAction) -> Void
    ) {
        stop()
        self.shouldHandle = shouldHandle
        self.onAction = onAction
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
    }

    /// 立刻移除事件监听并清理回调引用。幂等。
    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        shouldHandle = nil
        onAction = nil
    }

    /// 让编辑器窗口（或当前 keyWindow）内任意正在编辑的文本输入框失焦。
    func resignTextInputFocus() {
        let window = targetWindow ?? NSApp.keyWindow
        window?.makeFirstResponder(nil)
    }

    /// 拖动进度条松手后若滑块仍持有第一响应者，顺手释放以避免残留焦点框。
    func releaseSliderFocusIfNeeded() {
        guard let window = targetWindow, window.firstResponder is NSSlider else { return }
        window.makeFirstResponder(nil)
    }

    isolated deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - 事件分发

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard !isSuspended, let shouldHandle, shouldHandle() else { return event }
        guard NSApp.modalWindow == nil else { return event }
        // fail-closed：尚未绑定到编辑器所属窗口时不回退任意 keyWindow，杜绝误拦截其他窗口。
        guard let targetWindow,
              event.window === targetWindow,
              targetWindow.isKeyWindow,
              targetWindow.attachedSheet == nil else {
            return event
        }
        guard !Self.isTextInputResponder(targetWindow.firstResponder) else {
            return event
        }
        guard let classified = Self.classifyKeyEvent(event) else {
            return event
        }
        if event.isARepeat && !classified.allowRepeat {
            // 吞掉长按自动重复，避免误连打或产生系统提示音。
            return nil
        }
        onAction?(classified.action)
        return nil
    }

    private static func isTextInputResponder(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if responder is NSText || responder is NSTextView || responder is NSTextField {
            return true
        }
        return false
    }

    private static func classifyKeyEvent(_ event: NSEvent) -> ClassifiedKey? {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])

        if modifiers.isEmpty {
            switch event.keyCode {
            case KeyCode.space:
                return ClassifiedKey(action: .stamp, allowRepeat: false)
            case KeyCode.upArrow:
                return ClassifiedKey(action: .moveUp, allowRepeat: true)
            case KeyCode.downArrow:
                return ClassifiedKey(action: .moveDown, allowRepeat: true)
            case KeyCode.deleteBackward, KeyCode.forwardDelete:
                return ClassifiedKey(action: .clearOrStepBack, allowRepeat: false)
            case KeyCode.leftArrow:
                return ClassifiedKey(action: .rewind, allowRepeat: false)
            case KeyCode.rightArrow:
                return ClassifiedKey(action: .fastForward, allowRepeat: false)
            default:
                return nil
            }
        }

        let keyChar = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == .command, keyChar == "z" {
            return ClassifiedKey(action: .undo, allowRepeat: false)
        }
        if modifiers == [.command, .shift], keyChar == "z" {
            return ClassifiedKey(action: .redo, allowRepeat: false)
        }
        return nil
    }
}

// MARK: - 宿主窗口锚点

/// 零尺寸辅助视图：向 `LyricsTapSyncKeyMonitor` 报告编辑器 sheet 所在的 `NSWindow`。
struct TapSyncWindowAccessor: NSViewRepresentable {
    let onWindowChange: @MainActor (NSWindow?) -> Void

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.onWindowChange = onWindowChange
        return view
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        nsView.onWindowChange = onWindowChange
        nsView.notifyIfNeeded()
    }

    @MainActor
    final class AnchorView: NSView {
        var onWindowChange: (@MainActor (NSWindow?) -> Void)?
        private weak var lastReportedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            notifyIfNeeded()
        }

        func notifyIfNeeded() {
            guard window !== lastReportedWindow else { return }
            lastReportedWindow = window
            // targetWindow 不是 @Published，同步写入避免延迟空窗且不触发 SwiftUI 视图更新。
            onWindowChange?(window)
        }
    }
}
