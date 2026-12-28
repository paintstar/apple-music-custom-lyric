import AppKit
import SwiftUI

/// 悬浮歌词字重档位（仅存于本机 `UserDefaults`，不写入本地库与备份）。
enum FloatingLyricsFontWeight: String, CaseIterable, Identifiable, Equatable, Sendable {
    case medium, semibold, bold, heavy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .medium: return "纤细"
        case .semibold: return "适中"
        case .bold: return "饱满（默认）"
        case .heavy: return "特粗"
        }
    }

    var primaryNSWeight: NSFont.Weight {
        switch self {
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        }
    }

    var backgroundNSWeight: NSFont.Weight {
        switch self {
        case .medium: return .regular
        case .semibold: return .medium
        case .bold: return .semibold
        case .heavy: return .bold
        }
    }

    var annotationNSWeight: NSFont.Weight {
        switch self {
        case .medium: return .regular
        case .semibold: return .medium
        case .bold: return .medium
        case .heavy: return .semibold
        }
    }

    var primarySwiftUIWeight: Font.Weight {
        switch self {
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        }
    }

    var backgroundSwiftUIWeight: Font.Weight {
        switch self {
        case .medium: return .regular
        case .semibold: return .medium
        case .bold: return .semibold
        case .heavy: return .bold
        }
    }

    var annotationSwiftUIWeight: Font.Weight {
        switch self {
        case .medium: return .regular
        case .semibold: return .medium
        case .bold: return .medium
        case .heavy: return .semibold
        }
    }

    static func normalized(_ rawValue: String) -> Self {
        Self(rawValue: rawValue) ?? .bold
    }
}

/// 悬浮歌词文字阴影强度（兼顾通透感与浅色壁纸可读性）。
enum FloatingLyricsShadowStyle: String, CaseIterable, Identifiable, Equatable, Sendable {
    case none, soft, standard, strong

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "关闭"
        case .soft: return "轻柔（默认）"
        case .standard: return "标准"
        case .strong: return "浓郁（浅色壁纸）"
        }
    }

    var karaokeShadows: [KaraokeShadowLayer] {
        switch self {
        case .none:
            return []
        case .soft:
            return [
                KaraokeShadowLayer(
                    color: NSColor.black.withAlphaComponent(0.50),
                    blurRadius: 4.5,
                    offset: CGSize(width: 0, height: 1)
                ),
                KaraokeShadowLayer(
                    color: NSColor.black.withAlphaComponent(0.55),
                    blurRadius: 1.2,
                    offset: .zero
                )
            ]
        case .standard:
            return [
                KaraokeShadowLayer(
                    color: NSColor.black.withAlphaComponent(0.68),
                    blurRadius: 5.0,
                    offset: CGSize(width: 0, height: 1)
                ),
                KaraokeShadowLayer(
                    color: NSColor.black.withAlphaComponent(0.78),
                    blurRadius: 1.4,
                    offset: .zero
                )
            ]
        case .strong:
            return KaraokeLineStyle.floatingShadows
        }
    }

    static func normalized(_ rawValue: String) -> Self {
        Self(rawValue: rawValue) ?? .soft
    }
}

/// 悬浮歌词用户可调外观快照（纯值类型，主舞台、角落伴唱与布局测量共用）。
struct FloatingLyricsAppearance: Equatable, Sendable {
    let fontWeight: FloatingLyricsFontWeight
    let shadowStyle: FloatingLyricsShadowStyle
    let unplayedOpacity: Double
    let translationOpacity: Double
    let translationScale: Double

    static let `default` = FloatingLyricsAppearance(
        fontWeight: FloatingLyricsSettings.defaultFontWeight,
        shadowStyle: FloatingLyricsSettings.defaultShadowStyle,
        unplayedOpacity: FloatingLyricsSettings.defaultUnplayedOpacity,
        translationOpacity: FloatingLyricsSettings.defaultTranslationOpacity,
        translationScale: FloatingLyricsSettings.defaultTranslationScale
    )

    var backgroundUnplayedOpacity: Double { max(0.20, unplayedOpacity * 0.84) }
    var pronunciationOpacity: Double { min(0.92, max(0.50, translationOpacity + 0.06)) }
    var cornerTranslationOpacity: Double { min(0.90, max(0.45, translationOpacity)) }

    func nsWeight(isBackground: Bool) -> NSFont.Weight {
        isBackground ? fontWeight.backgroundNSWeight : fontWeight.primaryNSWeight
    }

    func swiftUIWeight(isBackground: Bool) -> Font.Weight {
        isBackground ? fontWeight.backgroundSwiftUIWeight : fontWeight.primarySwiftUIWeight
    }

    var isDefault: Bool {
        fontWeight == Self.default.fontWeight
            && shadowStyle == Self.default.shadowStyle
            && abs(unplayedOpacity - Self.default.unplayedOpacity) < 0.001
            && abs(translationOpacity - Self.default.translationOpacity) < 0.001
            && abs(translationScale - Self.default.translationScale) < 0.001
    }
}

extension FloatingLyricsSettings {
    /// 悬浮歌词字重、阴影、未唱亮度、译文亮度与译文比例偏好键（仅存于本机 UserDefaults，不写入本地库与备份）。
    static let fontWeightPreferenceKey = "floatingLyrics.fontWeight"
    static let defaultFontWeight = FloatingLyricsFontWeight.bold

    static let shadowStylePreferenceKey = "floatingLyrics.shadowStyle"
    static let defaultShadowStyle = FloatingLyricsShadowStyle.soft

    static let unplayedOpacityPreferenceKey = "floatingLyrics.unplayedOpacity"
    static let defaultUnplayedOpacity = 0.50
    static let unplayedOpacityRange: ClosedRange<Double> = 0.25...0.85
    static let unplayedOpacityStep = 0.05

    static let translationOpacityPreferenceKey = "floatingLyrics.translationOpacity"
    static let defaultTranslationOpacity = 0.65
    static let translationOpacityRange: ClosedRange<Double> = 0.35...1.00
    static let translationOpacityStep = 0.05

    static let translationScalePreferenceKey = "floatingLyrics.translationScale"
    static let defaultTranslationScale = 0.60
    static let translationScaleRange: ClosedRange<Double> = 0.45...0.80
    static let translationScaleStep = 0.05

    static func normalizedFontWeight(_ rawValue: String) -> FloatingLyricsFontWeight {
        FloatingLyricsFontWeight.normalized(rawValue)
    }

    static func normalizedShadowStyle(_ rawValue: String) -> FloatingLyricsShadowStyle {
        FloatingLyricsShadowStyle.normalized(rawValue)
    }

    static func normalizedUnplayedOpacity(_ value: Double) -> Double {
        value.isFinite
            ? min(max(value, unplayedOpacityRange.lowerBound), unplayedOpacityRange.upperBound)
            : defaultUnplayedOpacity
    }

    static func normalizedTranslationOpacity(_ value: Double) -> Double {
        value.isFinite
            ? min(max(value, translationOpacityRange.lowerBound), translationOpacityRange.upperBound)
            : defaultTranslationOpacity
    }

    static func normalizedTranslationScale(_ value: Double) -> Double {
        value.isFinite
            ? min(max(value, translationScaleRange.lowerBound), translationScaleRange.upperBound)
            : defaultTranslationScale
    }
}

/// 聚合悬浮歌词 5 项外观 `@AppStorage` 的轻量属性包装，供 `FloatingLyricsStage` 一行接入。
struct FloatingLyricsAppearanceStorage: DynamicProperty {
    @AppStorage(FloatingLyricsSettings.fontWeightPreferenceKey)
    private var fontWeightRawValue = FloatingLyricsSettings.defaultFontWeight.rawValue
    @AppStorage(FloatingLyricsSettings.shadowStylePreferenceKey)
    private var shadowStyleRawValue = FloatingLyricsSettings.defaultShadowStyle.rawValue
    @AppStorage(FloatingLyricsSettings.unplayedOpacityPreferenceKey)
    private var unplayedOpacity = FloatingLyricsSettings.defaultUnplayedOpacity
    @AppStorage(FloatingLyricsSettings.translationOpacityPreferenceKey)
    private var translationOpacity = FloatingLyricsSettings.defaultTranslationOpacity
    @AppStorage(FloatingLyricsSettings.translationScalePreferenceKey)
    private var translationScale = FloatingLyricsSettings.defaultTranslationScale

    var resolved: FloatingLyricsAppearance {
        FloatingLyricsAppearance(
            fontWeight: FloatingLyricsSettings.normalizedFontWeight(fontWeightRawValue),
            shadowStyle: FloatingLyricsSettings.normalizedShadowStyle(shadowStyleRawValue),
            unplayedOpacity: FloatingLyricsSettings.normalizedUnplayedOpacity(unplayedOpacity),
            translationOpacity: FloatingLyricsSettings.normalizedTranslationOpacity(translationOpacity),
            translationScale: FloatingLyricsSettings.normalizedTranslationScale(translationScale)
        )
    }
}

/// 悬浮歌词外观调节控件：主设置页与浮窗设置弹窗共用同一组 `@AppStorage` 键，实时双向同步。
struct FloatingLyricsAppearanceControls: View {
    @AppStorage(FloatingLyricsSettings.fontWeightPreferenceKey)
    private var fontWeightRawValue = FloatingLyricsSettings.defaultFontWeight.rawValue
    @AppStorage(FloatingLyricsSettings.shadowStylePreferenceKey)
    private var shadowStyleRawValue = FloatingLyricsSettings.defaultShadowStyle.rawValue
    @AppStorage(FloatingLyricsSettings.unplayedOpacityPreferenceKey)
    private var unplayedOpacity = FloatingLyricsSettings.defaultUnplayedOpacity
    @AppStorage(FloatingLyricsSettings.translationOpacityPreferenceKey)
    private var translationOpacity = FloatingLyricsSettings.defaultTranslationOpacity
    @AppStorage(FloatingLyricsSettings.translationScalePreferenceKey)
    private var translationScale = FloatingLyricsSettings.defaultTranslationScale

    private var appearance: FloatingLyricsAppearance {
        FloatingLyricsAppearance(
            fontWeight: FloatingLyricsSettings.normalizedFontWeight(fontWeightRawValue),
            shadowStyle: FloatingLyricsSettings.normalizedShadowStyle(shadowStyleRawValue),
            unplayedOpacity: FloatingLyricsSettings.normalizedUnplayedOpacity(unplayedOpacity),
            translationOpacity: FloatingLyricsSettings.normalizedTranslationOpacity(translationOpacity),
            translationScale: FloatingLyricsSettings.normalizedTranslationScale(translationScale)
        )
    }

    private var fontWeightBinding: Binding<FloatingLyricsFontWeight> {
        Binding(
            get: { FloatingLyricsSettings.normalizedFontWeight(fontWeightRawValue) },
            set: { fontWeightRawValue = $0.rawValue }
        )
    }

    private var shadowStyleBinding: Binding<FloatingLyricsShadowStyle> {
        Binding(
            get: { FloatingLyricsSettings.normalizedShadowStyle(shadowStyleRawValue) },
            set: { shadowStyleRawValue = $0.rawValue }
        )
    }

    private var unplayedOpacityBinding: Binding<Double> {
        Binding(
            get: { FloatingLyricsSettings.normalizedUnplayedOpacity(unplayedOpacity) },
            set: { unplayedOpacity = FloatingLyricsSettings.normalizedUnplayedOpacity($0) }
        )
    }

    private var translationOpacityBinding: Binding<Double> {
        Binding(
            get: { FloatingLyricsSettings.normalizedTranslationOpacity(translationOpacity) },
            set: { translationOpacity = FloatingLyricsSettings.normalizedTranslationOpacity($0) }
        )
    }

    private var translationScaleBinding: Binding<Double> {
        Binding(
            get: { FloatingLyricsSettings.normalizedTranslationScale(translationScale) },
            set: { translationScale = FloatingLyricsSettings.normalizedTranslationScale($0) }
        )
    }

    var body: some View {
        let current = appearance
        VStack(alignment: .leading, spacing: 8) {
            Picker("悬浮歌词字重", selection: fontWeightBinding) {
                ForEach(FloatingLyricsFontWeight.allCases) { weight in
                    Text(weight.title).tag(weight)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("floating-lyrics-font-weight")

            Picker("悬浮歌词文字阴影", selection: shadowStyleBinding) {
                ForEach(FloatingLyricsShadowStyle.allCases) { style in
                    Text(style.title).tag(style)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("floating-lyrics-shadow-style")

            sliderRow(
                title: "未唱字亮度：\(percent(current.unplayedOpacity))%",
                binding: unplayedOpacityBinding,
                range: FloatingLyricsSettings.unplayedOpacityRange,
                step: FloatingLyricsSettings.unplayedOpacityStep,
                identifier: "floating-lyrics-unplayed-opacity"
            )
            sliderRow(
                title: "译文亮度：\(percent(current.translationOpacity))%",
                binding: translationOpacityBinding,
                range: FloatingLyricsSettings.translationOpacityRange,
                step: FloatingLyricsSettings.translationOpacityStep,
                identifier: "floating-lyrics-translation-opacity"
            )
            sliderRow(
                title: "译文比例：\(percent(current.translationScale))%",
                binding: translationScaleBinding,
                range: FloatingLyricsSettings.translationScaleRange,
                step: FloatingLyricsSettings.translationScaleStep,
                identifier: "floating-lyrics-translation-scale"
            )

            if !current.isDefault {
                Button("恢复默认外观", action: resetToDefault)
                    .controlSize(.small)
                    .accessibilityIdentifier("floating-lyrics-reset-appearance")
            }
        }
    }

    private func sliderRow(
        title: String,
        binding: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        identifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Slider(value: binding, in: range, step: step)
                .accessibilityLabel(title)
                .accessibilityIdentifier(identifier)
        }
    }

    private func percent(_ value: Double) -> Int {
        Int((value * 100).rounded())
    }

    private func resetToDefault() {
        fontWeightRawValue = FloatingLyricsSettings.defaultFontWeight.rawValue
        shadowStyleRawValue = FloatingLyricsSettings.defaultShadowStyle.rawValue
        unplayedOpacity = FloatingLyricsSettings.defaultUnplayedOpacity
        translationOpacity = FloatingLyricsSettings.defaultTranslationOpacity
        translationScale = FloatingLyricsSettings.defaultTranslationScale
    }
}
