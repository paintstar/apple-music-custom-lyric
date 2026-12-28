import AppKit
import SwiftUI

/// 悬浮歌词共用暗影修饰器：按用户选择的 `FloatingLyricsShadowStyle` 动态叠加 0/2 层投影，与 CoreGraphics 渲染一致。
struct FloatingLyricsTextShadow: ViewModifier {
    var style: FloatingLyricsShadowStyle = FloatingLyricsSettings.defaultShadowStyle

    func body(content: Content) -> some View {
        let layers = style.karaokeShadows
        if layers.count >= 2 {
            content
                .shadow(
                    color: Color(nsColor: layers[1].color),
                    radius: layers[1].blurRadius,
                    x: layers[1].offset.width,
                    y: layers[1].offset.height
                )
                .shadow(
                    color: Color(nsColor: layers[0].color),
                    radius: layers[0].blurRadius,
                    x: layers[0].offset.width,
                    y: layers[0].offset.height
                )
        } else if let first = layers.first {
            content.shadow(
                color: Color(nsColor: first.color),
                radius: first.blurRadius,
                x: first.offset.width,
                y: first.offset.height
            )
        } else {
            content
        }
    }
}

/// 独立右下角伴唱浮层：与主舞台完全解耦，绝不挤压主句或触发 ScrollView 重排；
/// 使用 `.background` 绘制深色半透明圆角胶囊，绝不 `.clipShape` 以完整保留逐字上浮与光晕。
struct FloatingLyricsCornerOverlay: View {
    let item: FloatingLyricsResolvedLayout.DisplayedLine
    let originalFontSize: CGFloat
    let translationFontSize: CGFloat
    let characterSpacing: CGFloat
    let karaokeHighlightEnabled: Bool
    let maxWidth: CGFloat
    let reduceMotion: Bool
    var appearance: FloatingLyricsAppearance = .default

    private static let wrappedLineSpacing: CGFloat = 2
    private static let horizontalInset: CGFloat = 12
    private static let verticalInset: CGFloat = 5

    private var mainFontSize: CGFloat {
        max(13, min(24, originalFontSize * 0.68))
    }

    private var compactTranslationFontSize: CGFloat {
        max(11, min(16, translationFontSize * 0.70))
    }

    private var maxInnerWidth: CGFloat {
        max(60, maxWidth - Self.horizontalInset * 2)
    }

    private var karaokeWidth: CGFloat {
        let natural = FloatingLyricsLayoutPolicy.measureSingleLineWidth(
            item.line.text,
            fontSize: mainFontSize,
            weight: appearance.fontWeight.backgroundNSWeight,
            characterSpacing: characterSpacing
        )
        return min(maxInnerWidth, max(24, ceil(natural) + 2))
    }

    var body: some View {
        let line = item.line
        VStack(alignment: .trailing, spacing: 2) {
            if karaokeHighlightEnabled, line.hasWordSpans, let progresses = line.wordProgresses {
                let style = KaraokeLineStyle.floatingLyrics(
                    fontSize: mainFontSize,
                    weight: appearance.fontWeight.backgroundNSWeight,
                    characterSpacing: characterSpacing,
                    lineSpacing: Self.wrappedLineSpacing,
                    isBackground: true,
                    alignment: .right,
                    unplayedOpacity: appearance.unplayedOpacity,
                    shadows: appearance.shadowStyle.karaokeShadows
                )
                KaraokeLineView(
                    text: line.text,
                    style: style,
                    wordProgresses: progresses,
                    visualPositionMs: line.visualPositionMs,
                    reduceMotion: reduceMotion
                )
                .padding(.horizontal, -style.shadowPadding)
                .padding(.vertical, -style.shadowPadding)
                .frame(width: karaokeWidth, alignment: .trailing)
            } else {
                Text(line.text)
                    .tracking(characterSpacing)
                    .font(.system(size: mainFontSize, weight: appearance.fontWeight.backgroundSwiftUIWeight))
                    .foregroundStyle(.white.opacity(0.88))
                    .modifier(FloatingLyricsTextShadow(style: appearance.shadowStyle))
            }
            if let translation = line.translation {
                Text(translation)
                    .tracking(characterSpacing)
                    .font(.system(size: compactTranslationFontSize, weight: appearance.fontWeight.annotationSwiftUIWeight))
                    .foregroundStyle(.white.opacity(appearance.cornerTranslationOpacity))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .modifier(FloatingLyricsTextShadow(style: appearance.shadowStyle))
            }
        }
        .multilineTextAlignment(.trailing)
        .lineSpacing(Self.wrappedLineSpacing)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, Self.horizontalInset)
        .padding(.vertical, Self.verticalInset)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.black.opacity(0.46))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 0.75)
        }
        .frame(maxWidth: max(84, maxWidth), alignment: .trailing)
        .allowsHitTesting(false)
    }
}
