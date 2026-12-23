import AppKit
import SwiftUI

/// 悬浮歌词共用双层暗影（高对比护眼描边感 + 柔和深投影）。
struct FloatingLyricsTextShadow: ViewModifier {
    func body(content: Content) -> some View {
        content
            .shadow(color: .black.opacity(0.98), radius: 1.5)
            .shadow(color: .black.opacity(0.86), radius: 5, x: 0, y: 1)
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
            item.line.text, fontSize: mainFontSize, weight: .medium, characterSpacing: characterSpacing
        )
        return min(maxInnerWidth, max(24, ceil(natural) + 2))
    }

    var body: some View {
        let line = item.line
        VStack(alignment: .trailing, spacing: 2) {
            if karaokeHighlightEnabled, line.hasWordSpans, let progresses = line.wordProgresses {
                let style = KaraokeLineStyle.floatingLyrics(
                    fontSize: mainFontSize,
                    weight: .medium,
                    characterSpacing: characterSpacing,
                    lineSpacing: Self.wrappedLineSpacing,
                    isBackground: true,
                    alignment: .right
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
                    .font(.system(size: mainFontSize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .modifier(FloatingLyricsTextShadow())
            }
            if let translation = line.translation {
                Text(translation)
                    .tracking(characterSpacing)
                    .font(.system(size: compactTranslationFontSize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.76))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .modifier(FloatingLyricsTextShadow())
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
