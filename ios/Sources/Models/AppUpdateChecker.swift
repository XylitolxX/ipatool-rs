import Foundation
import SwiftUI

enum AppLinks {
    static let githubRepo = URL(string: "https://github.com/Kosthi/ipatool-rs")!
    static let githubIssues = URL(string: "https://github.com/Kosthi/ipatool-rs/issues")!
    static let githubReleases = URL(string: "https://github.com/Kosthi/ipatool-rs/releases")!
    static let telegramGroup = URL(string: "https://t.me/ipatool_rs")!
    static let latestReleaseApi = URL(string: "https://api.github.com/repos/Kosthi/ipatool-rs/releases/latest")!
}

struct AppUpdateInfo: Equatable, Codable {
    let version: String
    let tagName: String
    let releaseUrl: URL
    let releaseSummary: String?

    var displayTag: String {
        tagName.hasPrefix("v") || tagName.hasPrefix("V") ? tagName : "v\(version)"
    }
}

/// Checks GitHub Releases (`Kosthi/ipatool-rs`) for newer app versions with quiet
/// startup throttling, persistent unseen-badge tracking, and manual re-check support.
@MainActor
final class AppUpdateChecker: ObservableObject {
    enum CheckStatus: Equatable {
        case idle
        case checking
        case upToDate
        case updateAvailable(AppUpdateInfo)
        case failed(String)
    }

    private struct GitHubReleaseResponse: Decodable {
        let tagName: String
        let htmlUrl: String
        let body: String?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlUrl = "html_url"
            case body
        }
    }

    private static let checkIntervalSeconds: TimeInterval = 6 * 3600
    private static let lastCheckTimeKey = "ipatool.update.last_check_unix"
    private static let cachedUpdateKey = "ipatool.update.cached_info"
    private static let lastNotifiedVersionKey = "ipatool.update.last_notified_version"
    private static let lastSeenVersionKey = "ipatool.update.last_seen_version"

    @Published private(set) var availableUpdate: AppUpdateInfo?
    @Published private(set) var hasUnseenUpdate: Bool = false
    @Published private(set) var status: CheckStatus = .idle

    private var inFlightTask: Task<Void, Never>?
    private var pendingManualEscalation = false

    static var currentAppVersion: String {
        let raw = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "0.0.0" : trimmed
    }

    static var currentBuildNumber: String {
        let raw = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "1" : trimmed
    }

    init() {
        restoreCachedUpdate()
    }

    #if DEBUG
    init(fixtureUpdate: AppUpdateInfo?, unseen: Bool = false, status: CheckStatus? = nil) {
        self.availableUpdate = fixtureUpdate
        self.hasUnseenUpdate = fixtureUpdate != nil && unseen
        if let status {
            self.status = status
        } else if let fixtureUpdate {
            self.status = .updateAvailable(fixtureUpdate)
        } else {
            self.status = .upToDate
        }
    }
    #endif

    /// Checks for updates on app launch (throttled to once every 6 hours) and calls
    /// `onNewBubble` at most once per discovered version so the user sees a crisp toast bubble
    /// without repeated nagging across launches.
    func checkOnLaunchIfNeeded(onNewBubble: @escaping (AppUpdateInfo) -> Void) async {
        if let cached = availableUpdate {
            notifyBubbleOnceIfNeeded(for: cached, handler: onNewBubble)
        }

        let lastCheck = UserDefaults.standard.double(forKey: Self.lastCheckTimeKey)
        let now = Date().timeIntervalSince1970
        if lastCheck > 0 && (now - lastCheck) < Self.checkIntervalSeconds {
            return
        }

        if inFlightTask != nil {
            return
        }

        await startFetch(isManual: false, onNewBubble: onNewBubble)
    }

    /// Forces an immediate GitHub Release check from the About screen.
    /// If a quiet launch check is already in flight, escalates it to manual status
    /// so the spinner and any error feedback stay accurate without dropping the tap.
    func checkManually(onNewBubble: ((AppUpdateInfo) -> Void)? = nil) async {
        if let existing = inFlightTask {
            pendingManualEscalation = true
            status = .checking
            await existing.value
            return
        }
        await startFetch(isManual: true, onNewBubble: onNewBubble)
    }

    /// Marks the currently discovered update as seen when the user views the About screen,
    /// clearing the Account tab dot and suppressing future launch bubbles for this version
    /// while keeping the version badge on the About row until upgraded.
    func markUpdateSeen() {
        guard let update = availableUpdate else {
            hasUnseenUpdate = false
            return
        }
        hasUnseenUpdate = false
        UserDefaults.standard.set(update.version, forKey: Self.lastSeenVersionKey)
        UserDefaults.standard.set(update.version, forKey: Self.lastNotifiedVersionKey)
    }

    // MARK: - SemVer Comparison

    static func normalizedVersion(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        return trimmed
    }

    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        guard let cand = parseSemVer(candidate), let curr = parseSemVer(current) else {
            return false
        }
        let maxCount = max(cand.core.count, curr.core.count)
        for i in 0..<maxCount {
            let lhs = i < cand.core.count ? cand.core[i] : 0
            let rhs = i < curr.core.count ? curr.core[i] : 0
            if lhs != rhs {
                return lhs > rhs
            }
        }
        switch (cand.prerelease, curr.prerelease) {
        case (nil, .some):
            return true
        case (.some, nil), (nil, nil):
            return false
        case let (.some(lhs), .some(rhs)):
            return lhs.localizedStandardCompare(rhs) == .orderedDescending
        }
    }

    private struct ParsedSemVer {
        let core: [Int]
        let prerelease: String?
    }

    private static func parseSemVer(_ raw: String) -> ParsedSemVer? {
        let cleaned = normalizedVersion(raw)
        guard !cleaned.isEmpty else { return nil }
        let withoutBuild = cleaned.split(separator: "+", maxSplits: 1).first.map(String.init) ?? cleaned
        let parts = withoutBuild.split(separator: "-", maxSplits: 1)
        let coreParts = parts[0].split(separator: ".").compactMap { Int($0) }
        guard !coreParts.isEmpty else { return nil }
        let prerelease = parts.count > 1 ? String(parts[1]) : nil
        return ParsedSemVer(core: coreParts, prerelease: prerelease)
    }

    // MARK: - Private Fetch & Persistence

    private func restoreCachedUpdate() {
        guard let data = UserDefaults.standard.data(forKey: Self.cachedUpdateKey),
              let cached = try? JSONDecoder().decode(AppUpdateInfo.self, from: data)
        else { return }

        if Self.isVersion(cached.version, newerThan: Self.currentAppVersion) {
            availableUpdate = cached
            status = .updateAvailable(cached)
            let lastSeen = UserDefaults.standard.string(forKey: Self.lastSeenVersionKey)
            hasUnseenUpdate = (lastSeen != cached.version)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.cachedUpdateKey)
            availableUpdate = nil
            hasUnseenUpdate = false
        }
    }

    private func persistCachedUpdate(_ update: AppUpdateInfo?) {
        if let update, let data = try? JSONEncoder().encode(update) {
            UserDefaults.standard.set(data, forKey: Self.cachedUpdateKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.cachedUpdateKey)
        }
    }

    private func notifyBubbleOnceIfNeeded(
        for update: AppUpdateInfo,
        handler: ((AppUpdateInfo) -> Void)?
    ) {
        guard let handler else { return }
        let lastNotified = UserDefaults.standard.string(forKey: Self.lastNotifiedVersionKey)
        guard lastNotified != update.version else { return }
        UserDefaults.standard.set(update.version, forKey: Self.lastNotifiedVersionKey)
        handler(update)
    }

    private func startFetch(
        isManual: Bool,
        onNewBubble: ((AppUpdateInfo) -> Void)?
    ) async {
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.performFetch(isManual: isManual, onNewBubble: onNewBubble)
        }
        inFlightTask = task
        await task.value
    }

    private func performFetch(
        isManual: Bool,
        onNewBubble: ((AppUpdateInfo) -> Void)?
    ) async {
        defer {
            inFlightTask = nil
            pendingManualEscalation = false
        }

        if isManual {
            status = .checking
        }

        var request = URLRequest(url: AppLinks.latestReleaseApi)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("ipatool-ios/\(Self.currentAppVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            guard (200..<300).contains(http.statusCode) else {
                DiagnosticLogger.shared.log(
                    "Update check returned HTTP \(http.statusCode)",
                    level: .warn,
                    category: "Update"
                )
                if isManual || pendingManualEscalation {
                    status = .failed(L10n.tr("about.update.check_failed"))
                }
                return
            }

            let release = try JSONDecoder().decode(GitHubReleaseResponse.self, from: data)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckTimeKey)

            let latestVersion = Self.normalizedVersion(release.tagName)
            let currentVersion = Self.currentAppVersion
            if Self.isVersion(latestVersion, newerThan: currentVersion) {
                let releaseUrl = URL(string: release.htmlUrl) ?? AppLinks.githubReleases
                let summary = Self.extractReleaseSummary(from: release.body)
                let update = AppUpdateInfo(
                    version: latestVersion,
                    tagName: release.tagName,
                    releaseUrl: releaseUrl,
                    releaseSummary: summary
                )
                availableUpdate = update
                status = .updateAvailable(update)
                persistCachedUpdate(update)

                let lastSeen = UserDefaults.standard.string(forKey: Self.lastSeenVersionKey)
                hasUnseenUpdate = (lastSeen != update.version)

                DiagnosticLogger.shared.log(
                    "Update available: \(update.displayTag) (current v\(currentVersion))",
                    level: .info,
                    category: "Update"
                )
                notifyBubbleOnceIfNeeded(for: update, handler: onNewBubble)
            } else {
                availableUpdate = nil
                hasUnseenUpdate = false
                persistCachedUpdate(nil)
                status = .upToDate
                DiagnosticLogger.shared.log(
                    "App is up to date (current v\(currentVersion), latest \(release.tagName))",
                    level: .debug,
                    category: "Update"
                )
            }
        } catch {
            DiagnosticLogger.shared.log(
                "Update check failed: \(error.localizedDescription)",
                level: .warn,
                category: "Update"
            )
            if isManual || pendingManualEscalation {
                status = .failed(L10n.tr("about.update.check_failed"))
            }
        }
    }

    private static func extractReleaseSummary(from body: String?) -> String? {
        guard let body else { return nil }
        for rawLine in body.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "#*-• "))
            if !trimmed.isEmpty {
                return String(trimmed.prefix(140))
            }
        }
        return nil
    }
}
