import SwiftUI
import UIKit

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
