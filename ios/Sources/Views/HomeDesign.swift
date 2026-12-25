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

    var rssName: String { rssName(for: .iphone) ?? "topfreeapplications" }

    /// The feed's name for a platform; tvOS/visionOS have no chart feed.
    func rssName(for platform: FfiPlatform) -> String? {
        let kind: String
        switch self {
        case .free: kind = "free"
        case .paid: kind = "paid"
        case .grossing: kind = "grossing"
        }
        switch platform {
        case .iphone: return "top\(kind)applications"
        case .ipad: return "top\(kind)ipadapplications"
        case .macos: return "top\(kind)macapps"
        case .appletv, .visionos: return nil
        }
    }
}

struct ChartApp: Identifiable, Equatable {
    let id: Int64
    let name: String
    let bundleId: String
    let genre: String
    let artworkUrl: String?
    // Filled in from the store lookup after ranking (nil when unavailable).
    var price: Double? = nil
    var formattedPrice: String? = nil
    var fileSizeBytes: Int64? = nil
    var version: String? = nil
}

enum ChartService {
    /// Apple public marketing RSS, e.g.
    /// https://itunes.apple.com/us/rss/topfreeapplications/limit=25/json
    static func fetch(
        kind: ChartKind, country: String, genreId: Int?, limit: Int = 25,
        platform: FfiPlatform = .iphone
    ) async -> [ChartApp] {
        guard let feed = kind.rssName(for: platform) else { return [] }
        var path = "https://itunes.apple.com/\(country.lowercased())/rss/\(feed)/limit=\(limit)"
        if let genreId, platform != .macos {
            path += "/genre=\(genreId)"
        }
        path += "/json"
        guard let url = URL(string: path) else { return [] }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return []
            }
            let ranked = parse(data)
            return await enrich(ranked, country: country)
        } catch {
            return []
        }
    }

    /// The RSS feed only ranks IDs; the store lookup fills in size, price,
    /// version and sharper artwork, keeping chart order. Lookup failures
    /// leave the ranked rows untouched.
    private static func enrich(_ apps: [ChartApp], country: String) async -> [ChartApp] {
        let ids = apps.map(\.id).filter { $0 > 0 }
        guard !ids.isEmpty else { return apps }
        var found: [Int64: [String: Any]] = [:]
        for start in stride(from: 0, to: ids.count, by: 50) {
            let batch = ids[start..<min(start + 50, ids.count)]
            let query = batch.map(String.init).joined(separator: ",")
            guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(query)&country=\(country.uppercased())"),
                  let (data, response) = try? await URLSession.shared.data(from: url),
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = root["results"] as? [[String: Any]] else { continue }
            for result in results {
                if let trackId = (result["trackId"] as? NSNumber)?.int64Value {
                    found[trackId] = result
                }
            }
        }
        guard !found.isEmpty else { return apps }
        return apps.map { app in
            guard let info = found[app.id] else { return app }
            var merged = app
            merged.price = (info["price"] as? NSNumber)?.doubleValue
            merged.formattedPrice = info["formattedPrice"] as? String
            merged.fileSizeBytes = (info["fileSizeBytes"] as? String).flatMap(Int64.init)
            merged.version = info["version"] as? String
            return ChartApp(
                id: app.id,
                name: app.name,
                bundleId: (info["bundleId"] as? String) ?? app.bundleId,
                genre: (info["primaryGenreName"] as? String) ?? app.genre,
                artworkUrl: (info["artworkUrl512"] as? String) ?? app.artworkUrl,
                price: merged.price,
                formattedPrice: merged.formattedPrice,
                fileSizeBytes: merged.fileSizeBytes,
                version: merged.version
            )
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
