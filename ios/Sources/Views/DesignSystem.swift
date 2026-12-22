import SwiftUI
import UIKit

// MARK: - Cross-Version Design System (iOS 15 → iOS 26/27 Liquid Glass)

/// Floating capsule surface used by toast banners: native Liquid Glass on iOS 26+,
/// accessibility-aware material fallback on iOS 15–18.
struct AdaptiveToastSurfaceModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var interactive: Bool = false

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(interactive ? .regular.interactive() : .regular, in: .capsule)
        } else if reduceTransparency {
            content
                .background(Color(UIColor.secondarySystemBackground), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.14), radius: 12, y: 5)
        }
    }
}

/// Subtle grouped card surface with continuous corners and a delicate dark-mode hairline border
/// so cards retain clear depth on OLED black backgrounds.
struct AdaptiveCardSurfaceModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 16

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(Color(UIColor.secondarySystemBackground), in: shape)
            .overlay(
                shape.strokeBorder(
                    colorScheme == .dark
                        ? Color.white.opacity(0.08)
                        : Color.black.opacity(0.04),
                    lineWidth: 0.5
                )
            )
    }
}

/// Nested row container inside a card (e.g. version history rows) with distinct contrast in
/// both light and dark appearances.
struct AdaptiveNestedRowSurfaceModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(
                colorScheme == .dark
                    ? Color(UIColor.tertiarySystemBackground)
                    : Color(UIColor.systemBackground),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    colorScheme == .dark
                        ? Color.white.opacity(0.06)
                        : Color.black.opacity(0.05),
                    lineWidth: 0.5
                )
            )
    }
}

/// Soft trailing-edge fade mask for horizontal pill bars so partially visible off-screen pills
/// clearly cue horizontal scrolling instead of looking abruptly clipped.
struct HorizontalTrailingFadeMask: ViewModifier {
    var trailingFadeWidth: CGFloat = 20

    func body(content: Content) -> some View {
        content.mask(
            GeometryReader { proxy in
                let width = max(proxy.size.width, 1)
                let fadeStop = max(0, min(1, (width - trailingFadeWidth) / width))
                LinearGradient(
                    gradient: Gradient(stops: [
                        .init(color: .black, location: 0.0),
                        .init(color: .black, location: fadeStop),
                        .init(color: .clear, location: 1.0),
                    ]),
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
        )
    }
}

/// Reusable horizontal filter / platform selection pill with crisp contrast across iOS 15–27
/// and light/dark modes.
struct AdaptiveFilterPill: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let systemImage: String
    let isSelected: Bool
    var showCheckmark: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                if showCheckmark {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundColor(isSelected ? .white.opacity(0.92) : .green)
                }
            }
            .fixedSize()
            .padding(.horizontal, 11)
            .padding(.vertical, 6.5)
            .background(pillBackground, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(pillBorderColor, lineWidth: isSelected ? 0 : 0.5)
            )
            .foregroundColor(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var pillBackground: Color {
        if isSelected {
            return .accentColor
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.10)
            : Color.secondary.opacity(0.11)
    }

    private var pillBorderColor: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.08)
            : Color.black.opacity(0.05)
    }
}

/// Tactile circular download action button used in Search and Library rows.
struct AdaptiveRowDownloadButton: View {
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.accentColor)
                .frame(width: 32, height: 32)
                .background(Color.accentColor.opacity(0.13), in: Circle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Native iOS Settings-style 28×28 continuous rounded-square icon badge.
struct SettingsIconBadge: View {
    @Environment(\.colorScheme) private var colorScheme
    private let systemName: String?
    private let assetName: String?
    private let color: Color
    private let subtleDarkOutline: Bool

    init(systemName: String, color: Color) {
        self.systemName = systemName
        self.assetName = nil
        self.color = color
        self.subtleDarkOutline = false
    }

    init(assetName: String, color: Color, subtleDarkOutline: Bool = false) {
        self.systemName = nil
        self.assetName = assetName
        self.color = color
        self.subtleDarkOutline = subtleDarkOutline
    }

    @ViewBuilder
    private var iconContent: some View {
        if let assetName {
            Image(assetName)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 17, height: 17)
                .foregroundColor(.white)
        } else if let systemName {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Group {
            if #available(iOS 16.0, *) {
                iconContent
                    .frame(width: 28, height: 28)
                    .background(color.gradient, in: shape)
            } else {
                iconContent
                    .frame(width: 28, height: 28)
                    .background(color, in: shape)
            }
        }
        .overlay(
            shape.strokeBorder(
                subtleDarkOutline && colorScheme == .dark
                    ? Color.white.opacity(0.16)
                    : Color.clear,
                lineWidth: 0.75
            )
        )
        .accessibilityHidden(true)
    }
}

/// Horizontal wrapping flow layout (iOS 16+) that packs fixed-size badges onto as few lines
/// as fit strictly inside the proposed width, preventing multi-platform rows from overflowing
/// and pushing list icons or disclosure chevrons out of alignment.
@available(iOS 16.0, *)
struct WrappingFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 5
    var verticalSpacing: CGFloat = 4

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let layout = arrange(maxWidth: maxWidth, subviews: subviews)
        let resolvedWidth = proposal.width.map { min(layout.size.width, $0) } ?? layout.size.width
        return CGSize(width: resolvedWidth, height: layout.size.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let layout = arrange(maxWidth: bounds.width, subviews: subviews)
        for (subview, placement) in zip(subviews, layout.placements) {
            subview.place(
                at: CGPoint(x: bounds.minX + placement.origin.x, y: bounds.minY + placement.origin.y),
                anchor: .topLeading,
                proposal: ProposedViewSize(placement.size)
            )
        }
    }

    private func arrange(
        maxWidth: CGFloat,
        subviews: Subviews
    ) -> (placements: [(origin: CGPoint, size: CGSize)], size: CGSize) {
        var placements: [(origin: CGPoint, size: CGSize)] = []
        placements.reserveCapacity(subviews.count)
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + horizontalSpacing + size.width > maxWidth {
                currentY += lineHeight + verticalSpacing
                currentX = 0
                lineHeight = 0
            }
            if currentX > 0 {
                currentX += horizontalSpacing
            }
            placements.append((origin: CGPoint(x: currentX, y: currentY), size: size))
            currentX += size.width
            lineHeight = max(lineHeight, size.height)
            usedWidth = max(usedWidth, currentX)
        }

        return (placements, CGSize(width: usedWidth, height: currentY + lineHeight))
    }
}

extension View {
    func adaptiveToastSurface(interactive: Bool = false) -> some View {
        modifier(AdaptiveToastSurfaceModifier(interactive: interactive))
    }

    func adaptiveCardSurface(cornerRadius: CGFloat = 16) -> some View {
        modifier(AdaptiveCardSurfaceModifier(cornerRadius: cornerRadius))
    }

    func adaptiveNestedRowSurface(cornerRadius: CGFloat = 12) -> some View {
        modifier(AdaptiveNestedRowSurfaceModifier(cornerRadius: cornerRadius))
    }

    func horizontalTrailingFade(width: CGFloat = 20) -> some View {
        modifier(HorizontalTrailingFadeMask(trailingFadeWidth: width))
    }
}
