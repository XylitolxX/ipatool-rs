import SwiftUI
import UIKit

// MARK: - Liquid Glass Dock

/// Bottom floating capsule dock (Search / Downloads / Library / Account).
/// Native Liquid Glass on iOS 26+, ultraThinMaterial fallback below.
struct GlassDockBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var selectionNamespace
    @Binding var selection: RootTab
    var downloadsBadge: Int = 0
    var accountBadge: Bool = false

    private struct Item: Identifiable {
        let tab: RootTab
        let titleKey: String
        let systemImage: String
        var id: RootTab { tab }
    }

    private let items: [Item] = [
        Item(tab: .search, titleKey: "tab.search", systemImage: "magnifyingglass"),
        Item(tab: .downloads, titleKey: "tab.downloads", systemImage: "arrow.down.circle.fill"),
        Item(tab: .library, titleKey: "tab.library", systemImage: "bag.fill"),
        Item(tab: .account, titleKey: "tab.account", systemImage: "person.crop.circle.fill"),
    ]

    var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                // Native Liquid Glass: one interactive glass capsule inside a
                // GlassEffectContainer; the selection pill slides within it
                // (matched geometry) instead of an opaque black block.
                GlassEffectContainer(spacing: 8) {
                    dockContent
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
            } else {
                dockContent
                    .modifier(GlassCapsuleSurface())
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 6)
    }

    private var dockContent: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                dockButton(item)
            }
        }
        .padding(5)
    }

    private func dockButton(_ item: Item) -> some View {
        let isSelected = selection == item.tab
        return Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                selection = item.tab
            }
        } label: {
            VStack(spacing: 2) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: item.systemImage)
                        .font(.system(size: 19, weight: .semibold))
                        .frame(width: 28, height: 24)
                    badge(for: item.tab)
                        .offset(x: 9, y: -5)
                }
                Text(L10n.tr(item.titleKey))
                    .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
            }
            // Native tab-bar selection: translucent tint pill that slides
            // inside the glass dock, primary icon/text when selected.
            .foregroundColor(isSelected ? .primary : .secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background {
                if isSelected {
                    Capsule()
                        .fill(
                            colorScheme == .dark
                                ? Color.white.opacity(0.22)
                                : Color.black.opacity(0.10)
                        )
                        .matchedGeometryEffect(id: "dockSelection", in: selectionNamespace)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    @ViewBuilder
    private func badge(for tab: RootTab) -> some View {
        if tab == .downloads, downloadsBadge > 0 {
            Text("\(downloadsBadge)")
                .font(.caption2.weight(.bold))
                .foregroundColor(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.red, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.85), lineWidth: 1))
        } else if tab == .account, accountBadge {
            Circle()
                .fill(Color.red)
                .frame(width: 9, height: 9)
                .overlay(Circle().strokeBorder(Color.white.opacity(0.85), lineWidth: 1))
        }
    }
}

struct GlassCapsuleSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    private var hairline: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.07)
    }

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: .capsule)
                .overlay(Capsule().strokeBorder(hairline, lineWidth: 0.5))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.14), radius: 14, y: 6)
        } else if reduceTransparency {
            content
                .background(
                    colorScheme == .dark
                        ? Color(red: 44 / 255, green: 44 / 255, blue: 46 / 255) // #2C2C2E
                        : Color.white,
                    in: Capsule()
                )
                .overlay(Capsule().strokeBorder(hairline, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 12, y: 5)
        } else {
            // Translucent dark-gray glass in dark mode (light: translucent
            // white): a tint layer over the blur material, hairline stroke.
            content
                .background(
                    colorScheme == .dark
                        ? Color.black.opacity(0.38)
                        : Color.white.opacity(0.35),
                    in: Capsule()
                )
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(hairline, lineWidth: 0.5))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.14), radius: 14, y: 6)
        }
    }
}

// MARK: - Home Cards

/// Large white grouped card like the reference home / account pages.
struct HomeCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder var content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            colorScheme == .dark
                // Deep gray card on the black page; a touch lighter than
                // #1C1C1E so the inset segmented track (#1C1C1E) and the
                // outlined entry cards still read as inset surfaces.
                ? Color(red: 35 / 255, green: 35 / 255, blue: 37 / 255) // #232325
                : Color.white,
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.04),
                lineWidth: 0.5
            )
        )
    }
}

// MARK: - App Store Charts (public RSS)

enum ChartKind: String, CaseIterable, Identifiable {
    case free
    case paid
    case grossing

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .free: return "search.chart.free"
        case .paid: return "search.chart.paid"
        case .grossing: return "search.chart.grossing"
        }
    }

    var rssName: String {
        switch self {
        case .free: return "topfreeapplications"
        case .paid: return "toppaidapplications"
        case .grossing: return "topgrossingapplications"
        }
    }
}

struct ChartApp: Identifiable, Equatable {
    let id: Int64
    let name: String
    let bundleId: String
    let genre: String
    let artworkUrl: String?
}

enum ChartService {
    /// Apple public marketing RSS, e.g.
    /// https://itunes.apple.com/us/rss/topfreeapplications/limit=25/json
    static func fetch(kind: ChartKind, country: String, genreId: Int?, limit: Int = 25) async -> [ChartApp] {
        var path = "https://itunes.apple.com/\(country.lowercased())/rss/\(kind.rssName)/limit=\(limit)"
        if let genreId {
            path += "/genre=\(genreId)"
        }
        path += "/json"
        guard let url = URL(string: path) else { return [] }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return []
            }
            return parse(data)
        } catch {
            return []
        }
    }

    private static func parse(_ data: Data) -> [ChartApp] {
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let feed = root["feed"] as? [String: Any]
        else { return [] }

        let rawEntries: [[String: Any]]
        if let list = feed["entry"] as? [[String: Any]] {
            rawEntries = list
        } else if let single = feed["entry"] as? [String: Any] {
            rawEntries = [single]
        } else {
            return []
        }

        return rawEntries.compactMap { entry in
            func label(_ key: String) -> String? {
                (entry[key] as? [String: Any])?["label"] as? String
            }
            guard let name = label("im:name") else { return nil }
            let idAttrs = (entry["id"] as? [String: Any])?["attributes"] as? [String: Any]
            let appId = (idAttrs?["im:id"] as? String).flatMap(Int64.init) ?? 0
            let bundleId = idAttrs?["im:bundleId"] as? String ?? ""
            let genre = ((entry["category"] as? [String: Any])?["attributes"] as? [String: Any])?["label"] as? String ?? ""
            let images = entry["im:image"] as? [[String: Any]]
            let artwork = images?.last?["label"] as? String
            return ChartApp(
                id: appId,
                name: name,
                bundleId: bundleId,
                genre: genre,
                artworkUrl: artwork
            )
        }
    }
}
