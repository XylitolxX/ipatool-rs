import Combine
import Foundation
import SwiftUI
import UIKit

enum RootTab: Hashable {
    case search
    case library
    case downloads
    case account
}

// MARK: - Isolated Per-Row Download Task State

@MainActor
final class ActiveDownloadTask: ObservableObject, Identifiable {
    enum StageKind: Equatable {
        case initializing
        case preparing
        case purchasingLicense
        case downloading
        case retrying(attempt: UInt32, maxRetries: UInt32)
        case patching
        case initializingDecrypter
        case decrypting
        case paused
        case pausedFailed
        case completed

        var localizedText: String {
            switch self {
            case .initializing:
                return L10n.tr("download.stage.initializing")
            case .preparing:
                return L10n.tr("download.stage.preparing")
            case .purchasingLicense:
                return L10n.tr("download.stage.purchasing_license")
            case .downloading:
                return L10n.tr("download.stage.downloading")
            case let .retrying(attempt, maxRetries):
                return L10n.fmt("download.stage.retrying", attempt, maxRetries)
            case .patching:
                return L10n.tr("download.stage.patching")
            case .initializingDecrypter:
                return L10n.tr("download.stage.initializing_decrypter")
            case .decrypting:
                return L10n.tr("download.stage.decrypting")
            case .paused:
                return L10n.tr("download.stage.paused")
            case .pausedFailed:
                return L10n.tr("download.stage.paused_failed")
            case .completed:
                return L10n.tr("download.stage.completed")
            }
        }
    }

    nonisolated let objectWillChange = ObservableObjectPublisher()

    let id: String
    let appId: Int64
    let appName: String
    let bundleId: String
    let externalVersionId: String?
    let versionLabel: String
    let artworkUrl: String?
    let platform: FfiPlatform
    let autoPurchase: Bool
    let accountId: String
    let accountCountryCode: String

    // Internal control & staging metadata (mutated without triggering SwiftUI view diffs).
    var cancelToken: FfiCancelToken
    /// The staging file and build reported by `FfiDownloadStage.resolved`.
    var resolvedPartialPath: String?
    var resolvedExternalVersionId: String?
    var didPurchaseLicense: Bool = false
    let createdAtUnix: Int64

    // UI-visible fields observed exclusively by `ActiveDownloadRow`.
    private(set) var accountLabel: String
    private(set) var stageText: String
    private(set) var receivedBytes: UInt64
    private(set) var totalBytes: UInt64?
    private(set) var decryptProgressBytes: UInt64?
    private(set) var decryptTotalBytes: UInt64?
    private(set) var bytesPerSec: UInt64
    private(set) var isRetrying: Bool
    private(set) var isPaused: Bool
    private(set) var failureMessage: String?

    private var stageKind: StageKind
    private var hasDeferredUIUpdate: Bool = false

    init(
        id: String,
        appId: Int64,
        appName: String,
        bundleId: String,
        externalVersionId: String?,
        versionLabel: String,
        artworkUrl: String?,
        platform: FfiPlatform,
        autoPurchase: Bool,
        accountId: String,
        accountLabel: String,
        accountCountryCode: String,
        cancelToken: FfiCancelToken,
        totalBytes: UInt64?,
        createdAtUnix: Int64 = Int64(Date().timeIntervalSince1970),
        resolvedPartialPath: String? = nil,
        resolvedExternalVersionId: String? = nil,
        initialStageKind: StageKind = .initializing,
        initialReceivedBytes: UInt64 = 0,
        initialIsPaused: Bool = false,
        initialFailureMessage: String? = nil
    ) {
        self.id = id
        self.appId = appId
        self.appName = appName
        self.bundleId = bundleId
        self.externalVersionId = externalVersionId
        self.versionLabel = versionLabel
        self.artworkUrl = artworkUrl
        self.platform = platform
        self.autoPurchase = autoPurchase
        self.accountId = accountId
        self.accountLabel = accountLabel
        self.accountCountryCode = accountCountryCode
        self.cancelToken = cancelToken
        self.createdAtUnix = createdAtUnix
        self.resolvedPartialPath = resolvedPartialPath
        self.resolvedExternalVersionId = resolvedExternalVersionId
        self.stageKind = initialStageKind
        self.stageText = initialStageKind.localizedText
        self.receivedBytes = initialReceivedBytes
        self.totalBytes = totalBytes
        self.decryptProgressBytes = nil
        self.decryptTotalBytes = nil
        self.bytesPerSec = 0
        self.isRetrying = false
        self.isPaused = initialIsPaused
        self.failureMessage = initialFailureMessage
    }

    /// Stopped (paused or failed) with its partial data kept for Resume.
    var isResumable: Bool {
        isPaused || failureMessage != nil
    }

    /// True while FairPlay `StoreAgent` is booting before chunk-level `.pkg` decryption starts.
    var isInitializingDecrypter: Bool {
        !isResumable && stageKind == .initializingDecrypter
    }

    var displayedBytes: UInt64 {
        if !isResumable, let decryptTotal = decryptTotalBytes, decryptTotal > 0 {
            return decryptProgressBytes ?? 0
        }
        return receivedBytes
    }

    var displayedTotalBytes: UInt64? {
        if !isResumable, let decryptTotal = decryptTotalBytes, decryptTotal > 0 {
            return decryptTotal
        }
        return totalBytes
    }

    var fractionCompleted: Double? {
        if !isResumable && stageKind == .initializingDecrypter {
            return nil
        }
        guard let total = displayedTotalBytes, total > 0 else { return nil }
        return min(1.0, max(0.0, Double(displayedBytes) / Double(total)))
    }

    func flushDeferredUIUpdate() {
        guard hasDeferredUIUpdate else { return }
        hasDeferredUIUpdate = false
        objectWillChange.send()
    }

    func updateAccountLabel(_ newLabel: String) {
        commitUIState(
            publishImmediately: true,
            accountLabel: newLabel,
            stageKind: stageKind,
            receivedBytes: receivedBytes,
            totalBytes: totalBytes,
            decryptProgressBytes: decryptProgressBytes,
            decryptTotalBytes: decryptTotalBytes,
            bytesPerSec: bytesPerSec,
            isRetrying: isRetrying,
            isPaused: isPaused,
            failureMessage: failureMessage
        )
    }

    func resetPartialProgressAfterCacheClear() {
        resolvedPartialPath = nil
        commitUIState(
            publishImmediately: true,
            accountLabel: accountLabel,
            stageKind: stageKind,
            receivedBytes: 0,
            totalBytes: totalBytes,
            decryptProgressBytes: decryptProgressBytes,
            decryptTotalBytes: decryptTotalBytes,
            bytesPerSec: bytesPerSec,
            isRetrying: isRetrying,
            isPaused: isPaused,
            failureMessage: failureMessage
        )
    }

    func markResuming(freshToken: FfiCancelToken) {
        cancelToken = freshToken
        commitUIState(
            publishImmediately: true,
            accountLabel: accountLabel,
            stageKind: .preparing,
            receivedBytes: receivedBytes,
            totalBytes: totalBytes,
            decryptProgressBytes: decryptProgressBytes,
            decryptTotalBytes: decryptTotalBytes,
            bytesPerSec: 0,
            isRetrying: false,
            isPaused: false,
            failureMessage: nil
        )
    }

    func markPaused() {
        commitUIState(
            publishImmediately: true,
            accountLabel: accountLabel,
            stageKind: .paused,
            receivedBytes: receivedBytes,
            totalBytes: totalBytes,
            decryptProgressBytes: nil,
            decryptTotalBytes: nil,
            bytesPerSec: 0,
            isRetrying: false,
            isPaused: true,
            failureMessage: failureMessage
        )
        cancelToken.cancel()
    }

    func markFailed(message: String) {
        commitUIState(
            publishImmediately: true,
            accountLabel: accountLabel,
            stageKind: .pausedFailed,
            receivedBytes: receivedBytes,
            totalBytes: totalBytes,
            decryptProgressBytes: nil,
            decryptTotalBytes: nil,
            bytesPerSec: 0,
            isRetrying: false,
            isPaused: isPaused,
            failureMessage: message
        )
    }

    func applyProgressStage(_ stage: FfiDownloadStage, publishImmediately: Bool) {
        // Progress delivered after a pause or failure must not overwrite it.
        guard !isResumable else { return }

        switch stage {
        case .resolved:
            break
        case .preparing:
            commitUIState(
                publishImmediately: publishImmediately,
                accountLabel: accountLabel,
                stageKind: .preparing,
                receivedBytes: receivedBytes,
                totalBytes: totalBytes,
                decryptProgressBytes: decryptProgressBytes,
                decryptTotalBytes: decryptTotalBytes,
                bytesPerSec: bytesPerSec,
                isRetrying: false,
                isPaused: isPaused,
                failureMessage: failureMessage
            )
        case .purchasingLicense:
            didPurchaseLicense = true
            commitUIState(
                publishImmediately: publishImmediately,
                accountLabel: accountLabel,
                stageKind: .purchasingLicense,
                receivedBytes: receivedBytes,
                totalBytes: totalBytes,
                decryptProgressBytes: decryptProgressBytes,
                decryptTotalBytes: decryptTotalBytes,
                bytesPerSec: bytesPerSec,
                isRetrying: false,
                isPaused: isPaused,
                failureMessage: failureMessage
            )
        case let .downloading(newReceived, newTotal, newSpeed):
            commitUIState(
                publishImmediately: publishImmediately,
                accountLabel: accountLabel,
                stageKind: .downloading,
                receivedBytes: newReceived,
                totalBytes: newTotal ?? totalBytes,
                decryptProgressBytes: nil,
                decryptTotalBytes: nil,
                bytesPerSec: newSpeed,
                isRetrying: false,
                isPaused: isPaused,
                failureMessage: nil
            )
        case let .retrying(attempt, maxRetries, newReceived, newTotal, _):
            commitUIState(
                publishImmediately: publishImmediately,
                accountLabel: accountLabel,
                stageKind: .retrying(attempt: attempt, maxRetries: maxRetries),
                receivedBytes: newReceived,
                totalBytes: newTotal ?? totalBytes,
                decryptProgressBytes: nil,
                decryptTotalBytes: nil,
                bytesPerSec: 0,
                isRetrying: true,
                isPaused: isPaused,
                failureMessage: failureMessage
            )
        case .patching:
            commitUIState(
                publishImmediately: publishImmediately,
                accountLabel: accountLabel,
                stageKind: .patching,
                receivedBytes: receivedBytes,
                totalBytes: totalBytes,
                decryptProgressBytes: nil,
                decryptTotalBytes: nil,
                bytesPerSec: 0,
                isRetrying: false,
                isPaused: isPaused,
                failureMessage: failureMessage
            )
        case let .decrypting(processedBytes, decryptTotal):
            let isInitializing = decryptTotal == 0
            let nextProgress: UInt64? = isInitializing ? nil : processedBytes
            let nextTotal: UInt64? = isInitializing ? nil : decryptTotal
            commitUIState(
                publishImmediately: publishImmediately,
                accountLabel: accountLabel,
                stageKind: isInitializing ? .initializingDecrypter : .decrypting,
                receivedBytes: receivedBytes,
                totalBytes: totalBytes,
                decryptProgressBytes: nextProgress,
                decryptTotalBytes: nextTotal,
                bytesPerSec: 0,
                isRetrying: false,
                isPaused: isPaused,
                failureMessage: failureMessage
            )
        case .completed:
            commitUIState(
                publishImmediately: publishImmediately,
                accountLabel: accountLabel,
                stageKind: .completed,
                receivedBytes: receivedBytes,
                totalBytes: totalBytes,
                decryptProgressBytes: nil,
                decryptTotalBytes: nil,
                bytesPerSec: 0,
                isRetrying: false,
                isPaused: isPaused,
                failureMessage: failureMessage
            )
        }
    }

    /// Coalesces all field updates from a single stage event into at most one `objectWillChange.send()`,
    /// suppressing off-screen progress invalidations while the user is browsing other tabs.
    private func commitUIState(
        publishImmediately: Bool,
        accountLabel newAccountLabel: String,
        stageKind newStageKind: StageKind,
        receivedBytes newReceivedBytes: UInt64,
        totalBytes newTotalBytes: UInt64?,
        decryptProgressBytes newDecryptProgress: UInt64?,
        decryptTotalBytes newDecryptTotal: UInt64?,
        bytesPerSec newBytesPerSec: UInt64,
        isRetrying newIsRetrying: Bool,
        isPaused newIsPaused: Bool,
        failureMessage newFailureMessage: String?
    ) {
        let resolvedStageText = (newStageKind == stageKind) ? stageText : newStageKind.localizedText
        let changed = newAccountLabel != accountLabel
            || resolvedStageText != stageText
            || newReceivedBytes != receivedBytes
            || newTotalBytes != totalBytes
            || newDecryptProgress != decryptProgressBytes
            || newDecryptTotal != decryptTotalBytes
            || newBytesPerSec != bytesPerSec
            || newIsRetrying != isRetrying
            || newIsPaused != isPaused
            || newFailureMessage != failureMessage
        guard changed else {
            stageKind = newStageKind
            return
        }

        if publishImmediately {
            hasDeferredUIUpdate = false
            objectWillChange.send()
        } else {
            hasDeferredUIUpdate = true
        }

        accountLabel = newAccountLabel
        stageKind = newStageKind
        stageText = resolvedStageText
        receivedBytes = newReceivedBytes
        totalBytes = newTotalBytes
        decryptProgressBytes = newDecryptProgress
        decryptTotalBytes = newDecryptTotal
        bytesPerSec = newBytesPerSec
        isRetrying = newIsRetrying
        isPaused = newIsPaused
        failureMessage = newFailureMessage
    }
}

// MARK: - Structural Download Queue & Cache State

/// Holds structural download queue collections and low-frequency flags separately from
/// `AppStoreModel` so `SearchTabView`, `LibraryTabView`, and `AppDetailView` never re-render
/// when download tasks start, finish, or update cache usage.
@MainActor
final class DownloadManager: ObservableObject {
    @Published fileprivate(set) var activeDownloads: [ActiveDownloadTask] = []
    @Published fileprivate(set) var completedDownloads: [FfiDownloadedIpa] = []
    @Published fileprivate(set) var hasRunningDownloads: Bool = false
    @Published fileprivate(set) var cacheBytes: UInt64 = 0

    private(set) var isDownloadsTabVisible: Bool = false

    init(
        initialActive: [ActiveDownloadTask] = [],
        initialCompleted: [FfiDownloadedIpa] = [],
        initialCacheBytes: UInt64 = 0
    ) {
        self.activeDownloads = initialActive
        self.completedDownloads = initialCompleted
        self.cacheBytes = initialCacheBytes
        self.hasRunningDownloads = initialActive.contains { !$0.isResumable }
    }

    func setDownloadsTabVisible(_ visible: Bool) {
        isDownloadsTabVisible = visible
        if visible {
            for task in activeDownloads {
                task.flushDeferredUIUpdate()
            }
        }
    }

    fileprivate func insertActiveTask(_ task: ActiveDownloadTask) {
        activeDownloads.insert(task, at: 0)
        syncHasRunningDownloads()
    }

    fileprivate func removeActiveTask(id: String) {
        let countBefore = activeDownloads.count
        activeDownloads.removeAll { $0.id == id }
        if activeDownloads.count != countBefore {
            syncHasRunningDownloads()
        }
    }

    fileprivate func syncHasRunningDownloads() {
        let running = activeDownloads.contains { !$0.isResumable }
        if hasRunningDownloads != running {
            hasRunningDownloads = running
        }
    }

    fileprivate func setCompletedDownloads(_ items: [FfiDownloadedIpa]) {
        if completedDownloads != items {
            completedDownloads = items
        }
    }

    fileprivate func upsertCompletedRecord(_ record: FfiDownloadedIpa) {
        var next = completedDownloads
        next.removeAll { $0.id == record.id || $0.filePath == record.filePath }
        next.append(record)
        next.sort { lhs, rhs in
            if lhs.downloadedAtUnix != rhs.downloadedAtUnix {
                return lhs.downloadedAtUnix > rhs.downloadedAtUnix
            }
            return lhs.id < rhs.id
        }
        setCompletedDownloads(next)
    }

    fileprivate func removeCompletedRecord(id: String) {
        var next = completedDownloads
        next.removeAll { $0.id == id }
        setCompletedDownloads(next)
    }

    fileprivate func setCacheBytes(_ bytes: UInt64) {
        if cacheBytes != bytes {
            cacheBytes = bytes
        }
    }
}

private final class DownloadProgressBridge: FfiDownloadProgressCallback {
    private let handler: @Sendable (FfiDownloadStage) -> Void

    init(handler: @escaping @Sendable (FfiDownloadStage) -> Void) {
        self.handler = handler
    }

    func onProgress(stage: FfiDownloadStage) {
        handler(stage)
    }
}

/// Lightweight toast banner state observed exclusively by `ToastBannerOverlay` in `RootTabView`,
/// so showing feedback when queuing a download or surfacing a new release bubble never re-renders
/// any tab content.
@MainActor
final class ToastBannerState: ObservableObject {
    @Published private(set) var message: String?
    @Published private(set) var systemImage: String = "arrow.down.circle.fill"
    @Published private(set) var actionLabel: String?
    private var actionHandler: (() -> Void)?
    private var dismissTask: Task<Void, Never>?

    var isInteractive: Bool {
        actionHandler != nil
    }

    func show(
        _ text: String,
        systemImage: String = "arrow.down.circle.fill",
        durationNs: UInt64 = 1_800_000_000,
        actionLabel: String? = nil,
        action: (() -> Void)? = nil
    ) {
        dismissTask?.cancel()
        self.systemImage = systemImage
        self.actionLabel = actionLabel
        self.actionHandler = action
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            self.message = text
        }
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: durationNs)
            guard !Task.isCancelled, let self else { return }
            self.dismiss()
        }
    }

    func triggerAction() {
        let handler = actionHandler
        dismiss()
        handler?()
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        actionHandler = nil
        actionLabel = nil
        withAnimation(.easeOut(duration: 0.22)) {
            self.message = nil
        }
    }
}

private struct PersistedActiveDownload: Codable {
    let id: String
    let appId: Int64
    let appName: String
    let bundleId: String
    let externalVersionId: String?
    let resolvedExternalVersionId: String?
    let partialFilename: String?
    let versionLabel: String
    let artworkUrl: String?
    let platformKey: String
    let autoPurchase: Bool
    let accountId: String
    let accountLabel: String
    let accountCountryCode: String
    let receivedBytes: UInt64
    let totalBytes: UInt64?
    let failureMessage: String?
    let createdAtUnix: Int64

    static func platformKey(for platform: FfiPlatform) -> String {
        switch platform {
        case .iphone: return "iphone"
        case .ipad: return "ipad"
        case .appletv: return "appletv"
        case .macos: return "macos"
        case .visionos: return "visionos"
        }
    }

    static func platform(from key: String) -> FfiPlatform {
        switch key {
        case "ipad": return .ipad
        case "appletv": return .appletv
        case "macos": return .macos
        case "visionos": return .visionos
        default: return .iphone
        }
    }
}

struct PendingTermsAcceptancePrompt {
    let accountId: String
    let accountEmail: String
    let accountCountryCode: String
    var onAccepted: [() -> Void]
    var onFailed: [(Error) -> Void]
}

// MARK: - App Store Catalog, Account & Orchestration Model

@MainActor
final class AppStoreModel: ObservableObject {
    let core: IpatoolCore?
    let downloads: DownloadManager
    let updateChecker: AppUpdateChecker
    let toast = ToastBannerState()
    @Published var startupError: String?

    @Published var selectedTab: RootTab = .search {
        didSet {
            if selectedTab != oldValue {
                downloads.setDownloadsTabVisible(selectedTab == .downloads)
            }
        }
    }
    @Published var shouldOpenAbout: Bool = false
    @Published var account: FfiAccountInfo?
    @Published var accounts: [FfiAccountInfo] = []
    @Published var deviceGuid: String = ""
    @Published var storefronts: [FfiStorefront] = []
    @Published var selectedCountry: String = "US"
    @Published var selectedPlatform: FfiPlatform = .iphone

    @Published var purchasedApps: [FfiPurchasedApp] = []
    @Published var isLoadingPurchases: Bool = false
    @Published var hasLoadedPurchases: Bool = false
    @Published var purchasesError: String?
    /// Source breakdown of the last successful purchases load: DAAP (recent purchases)
    /// vs Commerce (full history). `commerceError` is set when the full-history leg
    /// failed and `purchasedApps` only contains the DAAP results.
    @Published var purchasesDiagnostics: (
        daapCount: Int,
        commerceCount: Int,
        commerceError: String?
    )?
    @Published var otaCaFingerprint: String = ""

    @Published var alertMessage: String?
    @Published var pendingTermsPrompt: PendingTermsAcceptancePrompt?

    private var acceptingTermsPrompt: PendingTermsAcceptancePrompt?
    private var runningTasks: [String: (seq: UInt64, task: Task<Void, Never>)] = [:]
    private var downloadTaskSeq: UInt64 = 0
    private var purchasesSeq: UInt64 = 0
    /// Account whose cached list already triggered a background refresh
    /// this launch (stale-while-revalidate, like iPadn).
    private var purchasesRevalidatedAccountId: String?
    /// IDs whose artwork backfill was already attempted this launch;
    /// delisted apps never resolve publicly, so retrying every reload
    /// only hammers Lookup (iPadn attempts each ID once per launch).
    private var artworkBackfillAttemptedIds: Set<Int64> = []
    /// Serial queue for per-row artwork resolution from the purchased
    /// list, so every missing-icon row can resolve on appear without
    /// firing parallel authenticated quote requests.
    private var purchasedArtworkQueue: Task<Void, Never>?
    private var queuedArtworkIds: Set<Int64> = []
    private var failedArtworkIds: Set<Int64> = []
    private var cacheRefreshSeq: UInt64 = 0
    private var downloadsRefreshSeq: UInt64 = 0
    private var lastPersistedProgressUptime: TimeInterval = 0

    static let popularCountryCodes: [String] = [
        "US", "CN", "HK", "TW", "JP", "KR", "SG", "GB", "DE", "FR", "CA", "AU",
    ]

    init() {
        self.updateChecker = AppUpdateChecker()
        do {
            let initialized = try IpatoolCore(dataDirOverride: nil, cacheDirOverride: nil)
            self.core = initialized
            self.startupError = nil

            let current = initialized.currentAccount()
            let listedAccounts = initialized.listAccounts()
            let supportedStorefronts = initialized.supportedStorefronts()
            let initialCompleted = (try? initialized.listDownloads()) ?? []
            let initialCache = initialized.cacheSizeBytes()
            let restoredActive = Self.loadPersistedActiveDownloads(
                accounts: listedAccounts,
                completedDownloads: initialCompleted
            )
            self.downloads = DownloadManager(
                initialActive: restoredActive,
                initialCompleted: initialCompleted,
                initialCacheBytes: initialCache
            )
            self.account = current
            self.accounts = listedAccounts
            if let current, let cached = Self.loadCachedPurchasedApps(accountId: current.id), !cached.isEmpty {
                self.purchasedApps = Self.mergingCachedArtwork(into: cached)
                self.hasLoadedPurchases = true
            }
            self.deviceGuid = initialized.deviceGuid()
            self.storefronts = supportedStorefronts
            if let acctCountry = current?.countryCode, !acctCountry.isEmpty {
                self.selectedCountry = acctCountry
            } else if let detectedRegion = Self.detectPreferredStorefrontCountry(in: supportedStorefronts) {
                self.selectedCountry = detectedRegion
            }
            self.otaCaFingerprint = (try? initialized.otaCaFingerprint()) ?? ""
            Self.excludeDownloadsFromBackup()
            persistActiveDownloadsNow()
            DiagnosticLogger.shared.log(
                "Core ready: accounts=\(listedAccounts.count), activeRegion=\(current?.countryCode ?? "none"), restoredActive=\(restoredActive.count), completed=\(initialCompleted.count)",
                level: .info,
                category: "Core"
            )
        } catch {
            self.core = nil
            self.downloads = DownloadManager()
            let friendly = Formatters.friendlyError(error)
            self.startupError = friendly
            DiagnosticLogger.shared.log(
                "Core initialization failed: \(error.localizedDescription)",
                level: .error,
                category: "Core"
            )
        }
    }

    func openAboutForUpdate() {
        let needsTabSwitch = selectedTab != .account
        selectedTab = .account
        if needsTabSwitch {
            DispatchQueue.main.async { [weak self] in
                self?.shouldOpenAbout = true
            }
        } else {
            shouldOpenAbout = true
        }
    }

    func showUpdateToastBubble(for update: AppUpdateInfo, durationNs: UInt64 = 5_500_000_000) {
        toast.show(
            L10n.fmt("about.update.bubble_message", update.displayTag),
            systemImage: "sparkles",
            durationNs: durationNs,
            actionLabel: L10n.tr("about.update.bubble_action"),
            action: { [weak self] in
                self?.openAboutForUpdate()
            }
        )
    }

    func checkForUpdatesOnLaunch() async {
        // Brief delay so initial tab layout settles before surfacing any floating update bubble.
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard !Task.isCancelled else { return }
        await updateChecker.checkOnLaunchIfNeeded { [weak self] update in
            self?.showUpdateToastBubble(for: update)
        }
    }

    #if DEBUG
    init(uiFixture scene: UiFixtureScene) {
        UiFixtureData.preseedArtworkIfNeeded()
        self.core = nil
        self.startupError = nil
        self.storefronts = UiFixtureData.storefronts
        self.selectedCountry = "US"
        self.selectedPlatform = .iphone
        self.deviceGuid = "A1B2C3D4E5F6"
        self.otaCaFingerprint = UiFixtureData.sampleOtaSessionInfo.caFingerprint

        switch scene {
        case .aboutUpdate, .updateToast:
            self.updateChecker = AppUpdateChecker(
                fixtureUpdate: UiFixtureData.sampleAppUpdate,
                unseen: true,
                status: .updateAvailable(UiFixtureData.sampleAppUpdate)
            )
        case .aboutPage:
            self.updateChecker = AppUpdateChecker(
                fixtureUpdate: nil,
                unseen: false,
                status: .upToDate
            )
        default:
            self.updateChecker = AppUpdateChecker(
                fixtureUpdate: nil,
                unseen: false,
                status: .idle
            )
        }

        if scene == .diagnosticsPage {
            DiagnosticLogger.shared.installFixtureLines(UiFixtureData.sampleDiagnosticLogs)
        } else {
            DiagnosticLogger.shared.installFixtureLines(nil)
        }

        let signedOutScenes: Set<UiFixtureScene> = [.librarySignedOut, .accountSignedOut]
        if signedOutScenes.contains(scene) {
            self.account = nil
            self.accounts = []
            self.purchasedApps = []
            self.hasLoadedPurchases = false
        } else {
            self.account = UiFixtureData.accounts[0]
            self.accounts = UiFixtureData.accounts
            self.purchasedApps = UiFixtureData.purchasedApps
            self.hasLoadedPurchases = true
        }

        switch scene {
        case .downloadsPopulated:
            let active = UiFixtureData.makeActiveDownloads()
            self.downloads = DownloadManager(
                initialActive: active,
                initialCompleted: UiFixtureData.completedDownloads,
                initialCacheBytes: 184_549_376
            )
            self.downloads.setDownloadsTabVisible(true)
            self.selectedTab = .downloads
        case .downloadsEmpty:
            self.downloads = DownloadManager(
                initialActive: [],
                initialCompleted: [],
                initialCacheBytes: 0
            )
            self.downloads.setDownloadsTabVisible(true)
            self.selectedTab = .downloads
        case .librarySignedOut, .libraryPopulated:
            self.downloads = DownloadManager(
                initialActive: [],
                initialCompleted: UiFixtureData.completedDownloads,
                initialCacheBytes: 184_549_376
            )
            self.selectedTab = .library
        case .accountSignedOut, .accountSignedIn, .aboutPage, .aboutUpdate, .diagnosticsPage:
            self.downloads = DownloadManager(
                initialActive: [],
                initialCompleted: UiFixtureData.completedDownloads,
                initialCacheBytes: 184_549_376
            )
            self.selectedTab = .account
        case .caGuideSheet:
            self.downloads = DownloadManager(
                initialActive: [],
                initialCompleted: UiFixtureData.completedDownloads,
                initialCacheBytes: 184_549_376
            )
            self.selectedTab = .downloads
        default:
            self.downloads = DownloadManager(
                initialActive: [],
                initialCompleted: UiFixtureData.completedDownloads,
                initialCacheBytes: 184_549_376
            )
            self.selectedTab = .search
        }

        if scene == .toastBanner {
            self.toast.show(
                L10n.fmt("download.toast.started", "Telegram Messenger"),
                systemImage: "arrow.down.circle.fill",
                durationNs: 60_000_000_000
            )
        } else if scene == .updateToast {
            self.showUpdateToastBubble(
                for: UiFixtureData.sampleAppUpdate,
                durationNs: 60_000_000_000
            )
        }
    }
    #endif

    var cacheBytes: UInt64 {
        downloads.cacheBytes
    }

    var hasRunningDownloads: Bool {
        downloads.hasRunningDownloads
    }

    private static func detectPreferredStorefrontCountry(in storefronts: [FfiStorefront]) -> String? {
        let validCodes = Set(storefronts.map(\.countryCode))
        if let region = Locale.current.regionCode?.uppercased(), validCodes.contains(region) {
            return region
        }
        for tag in Locale.preferredLanguages {
            let parsed = Locale(identifier: tag)
            if let region = parsed.regionCode?.uppercased(), validCodes.contains(region) {
                return region
            }
            let lower = tag.lowercased()
            if lower.hasPrefix("zh-hans") && validCodes.contains("CN") {
                return "CN"
            }
            if lower.hasPrefix("zh-hant") && validCodes.contains("TW") {
                return "TW"
            }
            if lower.hasPrefix("ja") && validCodes.contains("JP") {
                return "JP"
            }
        }
        return nil
    }

    private static func ipatoolDataDirUrl() -> URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ipatool", isDirectory: true)
    }

    private static func activeDownloadsStoreUrl() -> URL? {
        ipatoolDataDirUrl()?.appendingPathComponent("active_downloads.json", isDirectory: false)
    }

    private static func downloadsDirUrl() -> URL? {
        ipatoolDataDirUrl()?.appendingPathComponent("downloads", isDirectory: true)
    }

    /// Keeps downloaded packages (large, and downloadable again) out of iCloud and Finder backups.
    private static func excludeDownloadsFromBackup() {
        guard var downloadsUrl = downloadsDirUrl() else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? downloadsUrl.setResourceValues(values)
    }

    /// Restores active/paused downloads saved before a previous app termination, reconciling
    /// on-disk `.partial` byte counts so Resume continues seamlessly from the exact saved offset.
    private static func loadPersistedActiveDownloads(
        accounts: [FfiAccountInfo],
        completedDownloads: [FfiDownloadedIpa]
    ) -> [ActiveDownloadTask] {
        guard let storeUrl = activeDownloadsStoreUrl(),
              let data = try? Data(contentsOf: storeUrl),
              let records = try? JSONDecoder().decode([PersistedActiveDownload].self, from: data)
        else { return [] }

        let fm = FileManager.default
        let downloadsDir = downloadsDirUrl()
        let accountLabelById: [String: String] = Dictionary(
            uniqueKeysWithValues: accounts.map { ($0.id, accountDisplayLabel(for: $0)) }
        )
        let completedByFilename: [String: FfiDownloadedIpa] = Dictionary(
            completedDownloads.map { (($0.filePath as NSString).lastPathComponent, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var restored: [ActiveDownloadTask] = []
        var seenIds = Set<String>()
        for rec in records {
            guard seenIds.insert(rec.id).inserted else { continue }

            var resolvedPath: String?
            var effectiveReceived: UInt64 = 0

            if let filename = rec.partialFilename, !filename.isEmpty, let downloadsDir {
                let candidateUrl = downloadsDir.appendingPathComponent(filename, isDirectory: false)
                if let attrs = try? fm.attributesOfItem(atPath: candidateUrl.path),
                   let sizeNum = attrs[.size] as? NSNumber
                {
                    resolvedPath = candidateUrl.path
                    effectiveReceived = sizeNum.uint64Value
                } else if filename.hasSuffix(".partial") {
                    let finalFilename = String(filename.dropLast(".partial".count))
                    if let completed = completedByFilename[finalFilename],
                       completed.downloadedAtUnix >= rec.createdAtUnix
                    {
                        // The package finalized and registered right before the app was killed.
                        continue
                    }
                }
            }

            let stageKind: ActiveDownloadTask.StageKind =
                (rec.failureMessage != nil) ? .pausedFailed : .paused
            let label = accountLabelById[rec.accountId] ?? rec.accountLabel
            let task = ActiveDownloadTask(
                id: rec.id,
                appId: rec.appId,
                appName: rec.appName,
                bundleId: rec.bundleId,
                externalVersionId: rec.externalVersionId,
                versionLabel: rec.versionLabel,
                artworkUrl: rec.artworkUrl,
                platform: PersistedActiveDownload.platform(from: rec.platformKey),
                autoPurchase: rec.autoPurchase,
                accountId: rec.accountId,
                accountLabel: label,
                accountCountryCode: rec.accountCountryCode,
                cancelToken: FfiCancelToken(),
                totalBytes: rec.totalBytes,
                createdAtUnix: rec.createdAtUnix,
                resolvedPartialPath: resolvedPath,
                resolvedExternalVersionId: rec.resolvedExternalVersionId,
                initialStageKind: stageKind,
                initialReceivedBytes: effectiveReceived,
                initialIsPaused: rec.failureMessage == nil,
                initialFailureMessage: rec.failureMessage
            )
            restored.append(task)
        }
        return restored
    }

    /// Atomically persists the active/paused download queue so tasks survive force-kills.
    func persistActiveDownloadsNow() {
        guard let storeUrl = Self.activeDownloadsStoreUrl() else { return }
        lastPersistedProgressUptime = ProcessInfo.processInfo.systemUptime

        let records: [PersistedActiveDownload] = downloads.activeDownloads.map { task in
            let partialFilename = task.resolvedPartialPath.map {
                ($0 as NSString).lastPathComponent
            }
            return PersistedActiveDownload(
                id: task.id,
                appId: task.appId,
                appName: task.appName,
                bundleId: task.bundleId,
                externalVersionId: task.externalVersionId,
                resolvedExternalVersionId: task.resolvedExternalVersionId,
                partialFilename: partialFilename,
                versionLabel: task.versionLabel,
                artworkUrl: task.artworkUrl,
                platformKey: PersistedActiveDownload.platformKey(for: task.platform),
                autoPurchase: task.autoPurchase,
                accountId: task.accountId,
                accountLabel: task.accountLabel,
                accountCountryCode: task.accountCountryCode,
                receivedBytes: task.receivedBytes,
                totalBytes: task.totalBytes,
                failureMessage: task.failureMessage,
                createdAtUnix: task.createdAtUnix
            )
        }

        if records.isEmpty {
            try? FileManager.default.removeItem(at: storeUrl)
            return
        }
        guard let data = try? JSONEncoder().encode(records) else { return }
        if let dir = Self.ipatoolDataDirUrl() {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? data.write(to: storeUrl, options: .atomic)
    }

    static func accountDisplayLabel(for info: FfiAccountInfo) -> String {
        if let alias = info.alias?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
            return alias
        }
        let prefix = info.email.split(separator: "@", maxSplits: 1).first.map(String.init) ?? ""
        return prefix.isEmpty ? info.email : prefix
    }

    func refreshDownloadsAndCache() {
        Task { [weak self] in
            await self?.refreshDownloadsAndCacheAsync()
        }
    }

    func refreshDownloadsAndCacheAsync() async {
        guard let core else { return }

        let currentAccount = core.currentAccount()
        if account != currentAccount {
            account = currentAccount
        }
        let listedAccounts = core.listAccounts()
        if accounts != listedAccounts {
            accounts = listedAccounts
        }
        if otaCaFingerprint.isEmpty {
            let fingerprint = (try? core.otaCaFingerprint()) ?? ""
            if otaCaFingerprint != fingerprint {
                otaCaFingerprint = fingerprint
            }
        }

        downloadsRefreshSeq &+= 1
        cacheRefreshSeq &+= 1
        let dlSeq = downloadsRefreshSeq
        let cacheSeq = cacheRefreshSeq

        let (reconciledDownloads, latestCacheBytes) = await Task.detached(priority: .utility) {
            let list = try? core.listDownloads()
            let bytes = core.cacheSizeBytes()
            return (list, bytes)
        }.value

        if dlSeq == downloadsRefreshSeq, let reconciledDownloads {
            downloads.setCompletedDownloads(reconciledDownloads)
        }
        if cacheSeq == cacheRefreshSeq {
            downloads.setCacheBytes(latestCacheBytes)
        }
    }

    private func refreshCacheBytesInBackground() {
        guard let core else { return }
        cacheRefreshSeq &+= 1
        let seq = cacheRefreshSeq
        Task { [weak self] in
            let bytes = await Task.detached(priority: .utility) {
                core.cacheSizeBytes()
            }.value
            guard let self, seq == self.cacheRefreshSeq else { return }
            self.downloads.setCacheBytes(bytes)
        }
    }

    private func reconcileCompletedDownloadsInBackground() {
        guard let core else { return }
        downloadsRefreshSeq &+= 1
        let seq = downloadsRefreshSeq
        Task { [weak self] in
            let list = await Task.detached(priority: .utility) {
                try? core.listDownloads()
            }.value
            guard let self, seq == self.downloadsRefreshSeq, let list else { return }
            self.downloads.setCompletedDownloads(list)
        }
    }

    func signIn(email: String, password: String, authCode: String?) async throws {
        guard let core else {
            throw FfiError.Internal(message: startupError ?? L10n.tr("error.core_unavailable"))
        }
        defer {
            refreshCacheBytesInBackground()
        }
        do {
            let info = try await core.login(email: email, password: password, authCode: authCode)
            resetPurchasedApps(accountId: info.id)
            account = info
            accounts = core.listAccounts()
            if !info.countryCode.isEmpty, selectedCountry != info.countryCode {
                selectedCountry = info.countryCode
            }
            DiagnosticLogger.shared.log(
                "Sign-in succeeded (region=\(info.countryCode), totalAccounts=\(accounts.count))",
                level: .info,
                category: "Auth"
            )
        } catch {
            DiagnosticLogger.shared.log(
                "Sign-in failed (has2FA=\(authCode?.isEmpty == false)): \(error.localizedDescription)",
                level: .warn,
                category: "Auth"
            )
            throw error
        }
    }

    func switchAccount(id: String) {
        guard let core else { return }
        if account?.id == id {
            return
        }
        do {
            let switched = try core.switchAccount(accountId: id)
            resetPurchasedApps(accountId: switched.id)
            account = switched
            accounts = core.listAccounts()
            if !switched.countryCode.isEmpty, selectedCountry != switched.countryCode {
                selectedCountry = switched.countryCode
            }
            DiagnosticLogger.shared.log(
                "Switched active account (region=\(switched.countryCode))",
                level: .info,
                category: "Auth"
            )
        } catch {
            DiagnosticLogger.shared.log(
                "Switch account failed: \(error.localizedDescription)",
                level: .warn,
                category: "Auth"
            )
            alertMessage = Formatters.friendlyError(error)
        }
    }

    @discardableResult
    func setAccountAlias(id: String, alias: String?) throws -> FfiAccountInfo {
        guard let core else {
            throw FfiError.Internal(message: startupError ?? L10n.tr("error.core_unavailable"))
        }
        let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        let updated = try core.setAccountAlias(accountId: id, alias: normalized)
        account = core.currentAccount()
        accounts = core.listAccounts()
        let updatedLabel = Self.accountDisplayLabel(for: updated)
        var touchedActive = false
        for task in downloads.activeDownloads where task.accountId == updated.id {
            task.updateAccountLabel(updatedLabel)
            touchedActive = true
        }
        if touchedActive {
            persistActiveDownloadsNow()
        }
        return updated
    }

    func removeAccount(id: String) {
        guard let core else { return }
        let previousActiveId = account?.id
        do {
            // Only pause running downloads bound to the account being removed.
            for task in downloads.activeDownloads where task.accountId == id && !task.isResumable {
                pauseActiveDownload(id: task.id)
            }
            let nextActive = try core.removeAccount(accountId: id)
            if nextActive?.id != previousActiveId {
                resetPurchasedApps(accountId: nextActive?.id)
            }
            account = nextActive
            accounts = core.listAccounts()
            if let nextActive,
               nextActive.id != previousActiveId,
               !nextActive.countryCode.isEmpty,
               selectedCountry != nextActive.countryCode
            {
                selectedCountry = nextActive.countryCode
            }
        } catch {
            alertMessage = Formatters.friendlyError(error)
        }
    }

    func signOut() {
        guard let activeId = account?.id else { return }
        removeAccount(id: activeId)
    }

    private func resetPurchasedApps(accountId: String? = nil) {
        purchasesSeq &+= 1
        purchasesRevalidatedAccountId = nil
        artworkBackfillAttemptedIds.removeAll()
        // Show the incoming account's cached list immediately instead of
        // a blank spinner while the full history re-syncs in background.
        let cached = accountId.flatMap { Self.loadCachedPurchasedApps(accountId: $0) } ?? []
        purchasedApps = Self.mergingCachedArtwork(into: cached)
        if isLoadingPurchases {
            isLoadingPurchases = false
        }
        hasLoadedPurchases = !cached.isEmpty
        if purchasesError != nil {
            purchasesError = nil
        }
        if purchasesDiagnostics != nil {
            purchasesDiagnostics = nil
        }
    }

    func insertPurchasedAppIfLoaded(app: FfiApp) {
        insertPurchasedAppIfLoaded(
            id: app.id,
            bundleId: app.bundleId,
            name: app.name,
            version: app.version,
            artworkUrl: app.artworkUrl,
            platform: app.platform
        )
    }

    private func insertPurchasedAppIfLoaded(
        id: Int64,
        bundleId: String,
        name: String,
        version: String?,
        artworkUrl: String?,
        platform: FfiPlatform
    ) {
        guard account != nil, hasLoadedPurchases else { return }
        guard !purchasedApps.contains(where: { $0.id == id }) else { return }

        let now = Date()
        let entry = FfiPurchasedApp(
            id: id,
            bundleId: bundleId,
            name: name,
            version: version,
            artworkUrl: artworkUrl,
            purchaseDate: Formatters.iso8601Timestamp(now),
            purchaseDateUnix: Int64(now.timeIntervalSince1970),
            platforms: [platform],
            defaultPlatform: platform
        )
        purchasedApps.insert(entry, at: 0)
    }

    func loadPurchasedApps(forceRefresh: Bool = false) {
        Task { [weak self] in
            await self?.reloadPurchasedAppsAsync(forceRefresh: forceRefresh)
        }
    }

    func reloadPurchasedAppsAsync(forceRefresh: Bool = true) async {
        // Cached list is already on screen: refresh once per account per
        // launch in the background instead of blocking on a full sync.
        let needsRevalidation = hasLoadedPurchases
            && purchasesRevalidatedAccountId != account?.id
        guard forceRefresh || (!isLoadingPurchases && purchasesError == nil
            && (!hasLoadedPurchases || needsRevalidation)) else {
            return
        }
        guard let core else {
            purchasesError = startupError ?? L10n.tr("error.core_not_ready")
            return
        }
        guard account != nil else {
            purchasesError = L10n.tr("error.not_authenticated")
            return
        }

        purchasesSeq &+= 1
        let seq = purchasesSeq
        purchasesRevalidatedAccountId = account?.id
        isLoadingPurchases = true
        purchasesError = nil

        do {
            let result = try await core.listPurchasedAppsWithDiagnostics()
            guard seq == purchasesSeq else { return }
            // Merge already-known artwork (e.g. resolved on a detail page
            // in an earlier session) synchronously so a reload never
            // blanks list icons back to placeholders while the async
            // backfill sweep is still running.
            purchasedApps = Self.mergingCachedArtwork(into: result.apps)
            failedArtworkIds.removeAll()
            purchasesDiagnostics = (
                daapCount: Int(result.daapCount),
                commerceCount: Int(result.commerceCount),
                commerceError: result.commerceError
            )
            hasLoadedPurchases = true
            isLoadingPurchases = false
            if let accountId = account?.id {
                Self.persistPurchasedApps(purchasedApps, accountId: accountId)
            }
            backfillPurchasedArtwork(seq: seq)
            let refreshedAccount = core.currentAccount()
            if account != refreshedAccount {
                account = refreshedAccount
            }
            refreshCacheBytesInBackground()
        } catch {
            guard seq == purchasesSeq else { return }
            isLoadingPurchases = false
            // Keep showing the cached list when a background revalidation
            // fails; only surface the error on an empty screen.
            if purchasedApps.isEmpty {
                purchasesError = Formatters.friendlyError(error)
            }
            DiagnosticLogger.shared.log(
                "Load purchased apps failed: \(error.localizedDescription)",
                level: .warn,
                category: "Library"
            )
        }
    }

    private static let purchasedArtworkCacheKey = "purchasedArtworkCache.v1"

    /// Persisted purchased list per account, shown instantly on launch /
    /// account switch while a fresh sync runs behind it (iPadn keeps the
    /// same owned-by-account cache; without it every visit waited for
    /// DAAP + 19 years of Commerce history before showing anything).
    private struct CachedPurchasedApp: Codable, Sendable {
        var id: Int64
        var bundleId: String
        var name: String
        var version: String?
        var artworkUrl: String?
        var purchaseDate: String?
        var purchaseDateUnix: Int64?
        var platforms: [String]
        var defaultPlatform: String

        init(_ app: FfiPurchasedApp) {
            id = app.id
            bundleId = app.bundleId
            name = app.name
            version = app.version
            artworkUrl = app.artworkUrl
            purchaseDate = app.purchaseDate
            purchaseDateUnix = app.purchaseDateUnix
            platforms = app.platforms.map { "\($0)" }
            defaultPlatform = "\(app.defaultPlatform)"
        }

        var ffi: FfiPurchasedApp {
            func platform(_ raw: String) -> FfiPlatform {
                switch raw {
                case "ipad": return .ipad
                case "appletv": return .appletv
                case "macos": return .macos
                case "visionos": return .visionos
                default: return .iphone
                }
            }
            return FfiPurchasedApp(
                id: id, bundleId: bundleId, name: name, version: version,
                artworkUrl: artworkUrl, purchaseDate: purchaseDate,
                purchaseDateUnix: purchaseDateUnix,
                platforms: platforms.map(platform),
                defaultPlatform: platform(defaultPlatform)
            )
        }
    }

    nonisolated private static func purchasedAppsCacheKey(accountId: String) -> String {
        "purchasedAppsCache.v1.\(accountId)"
    }

    private static func loadCachedPurchasedApps(accountId: String) -> [FfiPurchasedApp]? {
        guard let data = UserDefaults.standard.data(forKey: purchasedAppsCacheKey(accountId: accountId)),
              let decoded = try? JSONDecoder().decode([CachedPurchasedApp].self, from: data)
        else { return nil }
        return decoded.map(\.ffi)
    }

    private static func persistPurchasedApps(_ apps: [FfiPurchasedApp], accountId: String) {
        let cacheKey = purchasedAppsCacheKey(accountId: accountId); let snapshot = apps.map(CachedPurchasedApp.init)
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }

    private static func cachedPurchasedArtwork() -> [String: String] {
        let raw = (UserDefaults.standard.dictionary(forKey: purchasedArtworkCacheKey) as? [String: String]) ?? [:]
        // Only remote URLs belong in the persisted cache. Local package
        // icons are file URLs whose container path can go stale; those
        // are re-derived from the package on each load instead.
        return raw.filter { $0.value.hasPrefix("http://") || $0.value.hasPrefix("https://") }
    }

    /// Fill empty artwork fields from the persisted cache. Pure, so a
    /// purchases reload can apply it before publishing the list.
    private static func mergingCachedArtwork(into apps: [FfiPurchasedApp]) -> [FfiPurchasedApp] {
        let cached = cachedPurchasedArtwork()
        guard !cached.isEmpty else { return apps }
        return apps.map { app in
            guard (app.artworkUrl ?? "").isEmpty,
                  let url = cached[String(app.id)], !url.isEmpty else { return app }
            var copy = app
            copy.artworkUrl = url
            return copy
        }
    }

    /// Single write-back path for resolved artwork: persist to the cache
    /// and update the published purchased list so the library row refreshes
    /// immediately, whichever page resolved the icon. Only fills rows that
    /// have no artwork yet, never overwrites an existing icon.
    private func applyPurchasedArtwork(_ found: [Int64: String]) {
        let usable = found.filter { !$0.value.isEmpty }
        guard !usable.isEmpty else { return }
        var merged = Self.cachedPurchasedArtwork()
        for (id, url) in usable where url.hasPrefix("http://") || url.hasPrefix("https://") {
            merged[String(id)] = url
        }
        UserDefaults.standard.set(merged, forKey: Self.purchasedArtworkCacheKey)
        purchasedApps = purchasedApps.map { app in
            guard (app.artworkUrl ?? "").isEmpty, let url = usable[app.id] else { return app }
            var copy = app
            copy.artworkUrl = url
            return copy
        }
    }

    /// Commerce full-history rows carry no artwork (the commerce payload has
    /// no icon field at all), so backfill icons from public catalogs:
    /// iTunes Lookup across storefronts (an app delisted in the account
    /// region may still be listed elsewhere), then MZStorePlatform and the
    /// App Store catalog API for whatever is left. Truly delisted apps keep
    /// the placeholder until a download provides the package icon.
    private func backfillPurchasedArtwork(seq: UInt64) {
        let missingIds = purchasedApps
            .filter { ($0.artworkUrl ?? "").isEmpty && !artworkBackfillAttemptedIds.contains($0.id) }
            .map { $0.id }
        guard !missingIds.isEmpty else { return }
        artworkBackfillAttemptedIds.formUnion(missingIds)
        let accountCountry = (account?.countryCode.isEmpty == false ? account!.countryCode : selectedCountry)
            .lowercased()
        let localRecords = downloads.completedDownloads
        let platformById = Dictionary(uniqueKeysWithValues: purchasedApps.map { ($0.id, $0.defaultPlatform) })
        let core = self.core
        Task { [weak self] in
            var found: [Int64: String] = [:]
            for id in missingIds {
                if let cached = LocalPackageIcon.cachedIconUrl(appId: id) {
                    found[id] = cached
                } else if let record = localRecords.first(where: { $0.appId == id }),
                          let local = LocalPackageIcon.extractIcon(appId: id, ipaPath: record.filePath) {
                    found[id] = local
                }
            }
            let cached = Self.cachedPurchasedArtwork()
            for id in missingIds {
                if let url = cached[String(id)], !url.isEmpty { found[id] = url }
            }
            // Apply local/cached icons to the list right away instead of
            // after the whole catalog sweep below, which can take minutes
            // with a long delisted tail.
            if !found.isEmpty {
                let known = found
                await MainActor.run {
                    guard let self, seq == self.purchasesSeq else { return }
                    self.applyPurchasedArtwork(known)
                }
            }
            var remaining = missingIds.filter { found[$0] == nil }
            // Account storefront first, then the major storefronts a delisted
            // app may still be listed in. The old ~100-country sweep took
            // minutes of serial requests and starved the list refresh.
            let countries = [accountCountry, "us", "cn", "hk", "tw", "jp", "kr", "gb", "sg", "ca", "au", "de", "fr"]
                .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            for country in countries where !remaining.isEmpty {
                for chunkStart in stride(from: 0, to: remaining.count, by: 100) {
                    let chunk = Array(remaining[chunkStart..<min(chunkStart + 100, remaining.count)])
                    let idList = chunk.map(String.init).joined(separator: ",")
                    guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(idList)&country=\(country)"),
                          let (data, _) = try? await URLSession.shared.data(from: url),
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let results = json["results"] as? [[String: Any]]
                    else { continue }
                    for item in results {
                        guard let trackId = (item["trackId"] as? NSNumber)?.int64Value,
                              let artwork = (item["artworkUrl512"] as? String) ?? (item["artworkUrl100"] as? String),
                              !artwork.isEmpty
                        else { continue }
                        found[trackId] = artwork
                    }
                }
                remaining = remaining.filter { found[$0] == nil }
                // Publish each storefront's hits right away instead of
                // waiting for the whole sweep to finish.
                let knownSoFar = found
                await MainActor.run {
                    guard let self, seq == self.purchasesSeq else { return }
                    self.applyPurchasedArtwork(knownSoFar)
                }
            }
            // Per-app catalogs for the rest, capped so a huge delisted tail
            // does not hammer Apple; the detail page resolves its own app.
            for id in remaining.prefix(60) {
                if let artwork = await Self.platformArtwork(id: id, country: accountCountry) {
                    found[id] = artwork
                }
            }
            // Authenticated download quote: songList metadata still carries
            // artwork-urls for delisted apps no public catalog describes.
            // Sequential and capped so a huge delisted tail does not hammer
            // the commerce endpoint; the detail page resolves its own app.
            if let core {
                let stillMissing = remaining.filter { found[$0] == nil }
                for id in stillMissing.prefix(20) {
                    if let artwork = try? await core.fetchPurchasedArtwork(
                        appId: id,
                        platform: platformById[id] ?? .iphone
                    ), !artwork.isEmpty {
                        found[id] = artwork
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            guard !found.isEmpty else { return }
            await MainActor.run {
                guard let self, seq == self.purchasesSeq else { return }
                self.applyPurchasedArtwork(found)
            }
        }
    }

    /// Artwork from MZStorePlatform (MDM lockup) or the App Store catalog
    /// API; both sometimes still describe apps Lookup no longer returns.
    private static func platformArtwork(id: Int64, country: String) async -> String? {
        for platform in ["iphone", "ipad", "enterprisestore", "appletv", "mac"] {
            let raw = "https://uclient-api.itunes.apple.com/WebObjects/MZStorePlatform.woa/wa/lookup?version=2&id=\(id)&p=mdm-lockup&caller=MDM&platform=\(platform)&cc=\(country)"
            guard let url = URL(string: raw),
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [String: Any],
                  let app = results[String(id)] as? [String: Any],
                  let artwork = app["artwork"] as? [String: Any],
                  let icon = artwork["url"] as? String, !icon.isEmpty
            else { continue }
            return icon.replacingOccurrences(of: "{w}", with: "512")
                .replacingOccurrences(of: "{h}", with: "512")
                .replacingOccurrences(of: "{f}", with: "jpg")
        }
        for cc in [country, "us", "gm", "cn", "hk"] {
          for family in ["iphone", "ipad", "tv", "mac"] {
            let raw = "https://apps.apple.com/api/apps/v1/catalog/\(cc)/apps/\(id)?platform=\(family)"
            guard let url = URL(string: raw),
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = json["data"] as? [[String: Any]], let item = items.first,
                  let attributes = item["attributes"] as? [String: Any],
                  let platformAttributes = attributes["platformAttributes"] as? [String: Any],
                  let ios = platformAttributes["ios"] as? [String: Any],
                  let artwork = ios["artwork"] as? [String: Any],
                  let template = artwork["url"] as? String, !template.isEmpty
            else { continue }
            return template.replacingOccurrences(of: "{w}", with: "512")
                .replacingOccurrences(of: "{h}", with: "512")
                .replacingOccurrences(of: "{f}", with: "jpg")
          }
        }
        // History services keep metadata (incl. artwork) for delisted apps.
        for raw in ["https://api.timbrd.com/apple/app-version/index.php?id=\(id)",
                    "https://apis.bilin.eu.org/history/\(id)",
                    "https://iosdump.apdoilaan.work/history/\(id)"] {
            guard let url = URL(string: raw),
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let json = try? JSONSerialization.jsonObject(with: data),
                  let icon = Self.findArtwork(in: json)
            else { continue }
            return icon
        }
        return nil
    }

    private static func findArtwork(in value: Any) -> String? {
        if let dict = value as? [String: Any] {
            for key in ["artworkUrl512", "artworkUrl100", "artworkUrl", "artwork", "iconUrl", "icon", "image"] {
                if let v = dict[key] as? String, v.hasPrefix("http") { return v }
                if let v = dict[key], let found = findArtwork(in: v) { return found }
            }
            for v in dict.values { if let found = findArtwork(in: v) { return found } }
        } else if let array = value as? [Any] {
            for v in array { if let found = findArtwork(in: v) { return found } }
        }
        return nil
    }

    /// Resolve one app's artwork on demand (detail page), updating the
    /// purchased list and cache so the icon sticks.
    /// Icon from a locally downloaded package for this app, if any.
    func localPackageArtwork(id: Int64) -> String? {
        if let cached = LocalPackageIcon.cachedIconUrl(appId: id) { return cached }
        guard let record = downloads.completedDownloads.first(where: { $0.appId == id }) else { return nil }
        return LocalPackageIcon.extractIcon(appId: id, ipaPath: record.filePath)
    }

    /// Queue artwork resolution for one purchased-list row. Generic for
    /// every delisted / missing-icon entry: the row triggers this when it
    /// appears (scrolling or search filtering), resolution is serialized
    /// and de-duplicated, and a failure is not retried until the list is
    /// reloaded. List rows use the local/cache/authenticated-quote path
    /// only; the detail page still runs the full public-catalog fallback.
    func requestPurchasedArtwork(id: Int64) {
        guard let app = purchasedApps.first(where: { $0.id == id }),
              (app.artworkUrl ?? "").isEmpty,
              !queuedArtworkIds.contains(id),
              !failedArtworkIds.contains(id)
        else { return }
        queuedArtworkIds.insert(id)
        let previous = purchasedArtworkQueue
        purchasedArtworkQueue = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let resolved = await self.resolvePurchasedArtwork(id: id, quoteOnly: true)
            self.queuedArtworkIds.remove(id)
            if resolved == nil { self.failedArtworkIds.insert(id) }
        }
    }

    func resolvePurchasedArtwork(id: Int64, quoteOnly: Bool = false) async -> String? {
        if let existing = purchasedApps.first(where: { $0.id == id })?.artworkUrl,
           !existing.isEmpty { return existing }
        if let local = localPackageArtwork(id: id) {
            applyPurchasedArtwork([id: local])
            return local
        }
        // Cache hit must still write back to the purchased list: the
        // detail page shows the icon from this return value, but the
        // library row reads purchasedApps, which a reload may have
        // rebuilt without artwork.
        if let url = Self.cachedPurchasedArtwork()[String(id)], !url.isEmpty {
            applyPurchasedArtwork([id: url])
            return url
        }
        let accountCountry = (account?.countryCode.isEmpty == false ? account!.countryCode : selectedCountry)
            .lowercased()
        var artwork: String?
        if let core {
            // Authenticated download quote first for owned apps: public
            // catalogs never describe delisted apps and take dozens of
            // sequential requests to exhaust.
            let platform = purchasedApps.first(where: { $0.id == id })?.defaultPlatform ?? .iphone
            artwork = try? await core.fetchPurchasedArtwork(appId: id, platform: platform) ?? nil
        }
        if artwork?.isEmpty == true { artwork = nil }
        if quoteOnly, artwork == nil { return nil }
        for country in [accountCountry, "us", "cn", "hk", "tw", "jp", "gb", "gm", "fi", "in", "id", "th", "vn", "ae", "sa", "tr", "br", "mx", "es", "it"] where artwork == nil {
            guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(id)&country=\(country)"),
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let item = (json["results"] as? [[String: Any]])?.first
            else { continue }
            artwork = (item["artworkUrl512"] as? String) ?? (item["artworkUrl100"] as? String)
        }
        if artwork == nil {
            artwork = await Self.platformArtwork(id: id, country: accountCountry)
        }
        guard let artwork, !artwork.isEmpty else { return nil }
        applyPurchasedArtwork([id: artwork])
        return artwork
    }

    #if DEBUG
    func presentFixtureTermsPromptIfNeeded() {
        guard pendingTermsPrompt == nil else { return }
        let sampleAccount = UiFixtureData.accounts[1]
        pendingTermsPrompt = PendingTermsAcceptancePrompt(
            accountId: sampleAccount.id,
            accountEmail: sampleAccount.email,
            accountCountryCode: sampleAccount.countryCode,
            onAccepted: [],
            onFailed: []
        )
    }
    #endif

    @discardableResult
    func requestTermsAcceptance(
        accountId: String,
        onAccepted: @escaping () -> Void,
        onFailed: @escaping (Error) -> Void = { _ in }
    ) -> Bool {
        if var existing = pendingTermsPrompt, existing.accountId == accountId {
            existing.onAccepted.append(onAccepted)
            existing.onFailed.append(onFailed)
            pendingTermsPrompt = existing
            return true
        }
        if var inFlight = acceptingTermsPrompt, inFlight.accountId == accountId {
            inFlight.onAccepted.append(onAccepted)
            inFlight.onFailed.append(onFailed)
            acceptingTermsPrompt = inFlight
            return true
        }
        guard pendingTermsPrompt == nil, acceptingTermsPrompt == nil else {
            return false
        }

        guard let matchedAccount = accounts.first(where: { $0.id == accountId })
            ?? (account?.id == accountId ? account : nil)
        else {
            return false
        }
        let country = matchedAccount.countryCode.isEmpty
            ? selectedCountry
            : matchedAccount.countryCode

        pendingTermsPrompt = PendingTermsAcceptancePrompt(
            accountId: accountId,
            accountEmail: matchedAccount.email,
            accountCountryCode: country,
            onAccepted: [onAccepted],
            onFailed: [onFailed]
        )
        return true
    }

    func confirmPendingTermsAcceptance() {
        guard let prompt = pendingTermsPrompt else { return }
        pendingTermsPrompt = nil

        guard let core else {
            #if DEBUG
            toast.show(
                L10n.tr("terms.toast.accepted"),
                systemImage: "checkmark.circle.fill"
            )
            #endif
            return
        }

        acceptingTermsPrompt = prompt
        toast.show(
            L10n.tr("terms.alert.accepting"),
            systemImage: "doc.text.magnifyingglass",
            durationNs: 10_000_000_000
        )

        Task {
            do {
                let version = try await core.acceptTermsForAccount(accountId: prompt.accountId)
                let completed = acceptingTermsPrompt ?? prompt
                acceptingTermsPrompt = nil
                DiagnosticLogger.shared.log(
                    "Accepted App Store terms (version=\(version), region=\(completed.accountCountryCode))",
                    level: .info,
                    category: "Store"
                )
                toast.show(
                    L10n.tr("terms.toast.accepted"),
                    systemImage: "checkmark.circle.fill"
                )
                for callback in completed.onAccepted {
                    callback()
                }
            } catch {
                let failed = acceptingTermsPrompt ?? prompt
                acceptingTermsPrompt = nil
                toast.dismiss()
                DiagnosticLogger.shared.log(
                    "Accept App Store terms failed (region=\(failed.accountCountryCode)): \(error.localizedDescription)",
                    level: .error,
                    category: "Store"
                )
                for callback in failed.onFailed {
                    callback(error)
                }
                alertMessage = L10n.fmt("terms.error.accept_failed", Formatters.friendlyError(error))
            }
        }
    }

    func cancelPendingTermsAcceptance() {
        pendingTermsPrompt = nil
    }

    func clearAssetCache() {
        guard let core else { return }
        do {
            let freed = try core.clearCache()
            // Idle `.partial` files of paused/failed tasks were removed; reset their displayed progress.
            var resetAny = false
            for task in downloads.activeDownloads where task.isResumable {
                task.resetPartialProgressAfterCacheClear()
                resetAny = true
            }
            if resetAny {
                persistActiveDownloadsNow()
            }
            refreshCacheBytesInBackground()
            toast.show(
                L10n.fmt("account.cache.cleared_message", Formatters.bytes(freed)),
                systemImage: "checkmark.circle.fill"
            )
            DiagnosticLogger.shared.log(
                "Cleared cache (freed=\(Formatters.bytes(freed)))",
                level: .info,
                category: "Storage"
            )
        } catch {
            DiagnosticLogger.shared.log(
                "Clear cache failed: \(error.localizedDescription)",
                level: .warn,
                category: "Storage"
            )
            alertMessage = Formatters.friendlyError(error)
        }
    }

    func startDownload(
        app: FfiApp,
        externalVersionId: String?,
        versionLabel: String?
    ) {
        guard core != nil else {
            alertMessage = startupError ?? L10n.tr("error.core_not_ready")
            return
        }
        guard let activeAccount = account else {
            selectedTab = .account
            alertMessage = L10n.tr("download.auth_required_message")
            return
        }

        let platform = app.platform
        let taskKey = "\(activeAccount.id)-\(app.id)-\(platform)-\(externalVersionId ?? "latest")"
        if let existingTask = downloads.activeDownloads.first(where: { $0.id == taskKey }) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if existingTask.isResumable {
                resumeDownload(id: taskKey)
                toast.show(
                    L10n.fmt("download.toast.resumed", app.name),
                    systemImage: "arrow.clockwise.circle.fill"
                )
            } else {
                toast.show(
                    L10n.fmt("download.toast.already_downloading", app.name),
                    systemImage: "arrow.down.circle.fill"
                )
            }
            return
        }

        let token = FfiCancelToken()
        let displayVer = versionLabel ?? externalVersionId ?? app.version ?? L10n.tr("download.version_latest_fallback")
        let taskItem = ActiveDownloadTask(
            id: taskKey,
            appId: app.id,
            appName: app.name,
            bundleId: app.bundleId,
            externalVersionId: externalVersionId,
            versionLabel: displayVer,
            artworkUrl: app.artworkUrl,
            platform: platform,
            autoPurchase: app.price <= 0,
            accountId: activeAccount.id,
            accountLabel: Self.accountDisplayLabel(for: activeAccount),
            accountCountryCode: activeAccount.countryCode,
            cancelToken: token,
            totalBytes: app.fileSizeBytes
        )
        downloads.insertActiveTask(taskItem)
        persistActiveDownloadsNow()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        toast.show(L10n.fmt("download.toast.started", app.name))
        DiagnosticLogger.shared.log(
            "Download started: bundleId=\(app.bundleId) appId=\(app.id) platform=\(platform) version=\(displayVer) region=\(activeAccount.countryCode)",
            level: .info,
            category: "Download"
        )

        launchDownloadExecution(taskId: taskKey, cancelToken: token, allowTermsPrompt: true)
    }

    /// Resumes a paused or failed download task in place, reusing the persisted `.partial`
    /// file on disk via HTTP `Range` and pinning to the task's original `accountId`.
    func resumeDownload(id: String, allowTermsPrompt: Bool = true) {
        guard core != nil else {
            alertMessage = startupError ?? L10n.tr("error.core_not_ready")
            return
        }
        guard let task = downloads.activeDownloads.first(where: { $0.id == id }) else { return }
        guard task.isResumable else { return }
        if accounts.isEmpty && account == nil {
            selectedTab = .account
            alertMessage = L10n.tr("download.auth_required_message")
            return
        }
        let targetAccountId = task.accountId
        if !accounts.contains(where: { $0.id == targetAccountId }),
           account?.id != targetAccountId
        {
            selectedTab = .account
            alertMessage = L10n.fmt("download.account_removed_message", task.accountLabel)
            return
        }

        let freshToken = FfiCancelToken()
        task.markResuming(freshToken: freshToken)
        downloads.syncHasRunningDownloads()
        persistActiveDownloadsNow()

        launchDownloadExecution(
            taskId: id,
            cancelToken: freshToken,
            allowTermsPrompt: allowTermsPrompt
        )
    }

    /// Stops a running download but keeps its `.partial` file, so Resume continues from there.
    func pauseActiveDownload(id: String) {
        guard let task = downloads.activeDownloads.first(where: { $0.id == id }),
              !task.isResumable
        else { return }
        task.markPaused()
        downloads.syncHasRunningDownloads()
        persistActiveDownloadsNow()
    }

    /// Cancels an active download or removes a paused/failed task, and deletes its `.partial` file.
    func cancelAndRemoveActiveDownload(id: String) {
        guard let item = downloads.activeDownloads.first(where: { $0.id == id }) else { return }
        item.cancelToken.cancel()
        downloads.removeActiveTask(id: id)
        persistActiveDownloadsNow()
        guard let core else { return }
        if let partialPath = item.resolvedPartialPath {
            // A download still writing the file deletes it once it has stopped.
            _ = core.discardPartialPath(partialPath: partialPath)
        }
        refreshCacheBytesInBackground()
    }

    func deleteCompletedDownload(_ item: FfiDownloadedIpa) {
        guard let core else { return }
        do {
            downloadsRefreshSeq &+= 1
            try core.deleteDownload(id: item.id)
            downloads.removeCompletedRecord(id: item.id)
        } catch {
            alertMessage = Formatters.friendlyError(error)
        }
    }

    private func launchDownloadExecution(
        taskId: String,
        cancelToken: FfiCancelToken,
        allowTermsPrompt: Bool
    ) {
        guard let core else { return }

        let previousTask = runningTasks[taskId]?.task
        downloadTaskSeq &+= 1
        let seq = downloadTaskSeq

        let bridge = DownloadProgressBridge { [weak self] stage in
            Task { @MainActor [weak self] in
                self?.applyDownloadStage(taskId: taskId, token: cancelToken, stage: stage)
            }
        }

        let task = Task {
            defer {
                if runningTasks[taskId]?.seq == seq {
                    runningTasks.removeValue(forKey: taskId)
                }
            }
            // Wait for any previous cancelled/paused worker for the same task key to exit
            // `downloadIpa` and release its in-flight `.partial` claim before starting anew.
            await previousTask?.value
            guard let activeTask = downloads.activeDownloads.first(where: {
                $0.id == taskId && $0.cancelToken === cancelToken && !$0.isResumable
            }) else { return }

            let accountId = activeTask.accountId
            let appId = activeTask.appId
            let bundleId = activeTask.bundleId
            let appName = activeTask.appName
            let artworkUrl = activeTask.artworkUrl
            // A resumed task continues the build it started with.
            let pinnedVersionId = activeTask.resolvedExternalVersionId ?? activeTask.externalVersionId
            let platform = activeTask.platform
            let autoPurchase = activeTask.autoPurchase

            do {
                let record = try await core.downloadIpaForAccount(
                    accountId: accountId,
                    appId: appId,
                    bundleId: bundleId,
                    appName: appName,
                    artworkUrl: artworkUrl,
                    externalVersionId: pinnedVersionId,
                    platform: platform,
                    autoPurchase: autoPurchase,
                    progress: bridge,
                    cancelToken: cancelToken
                )
                for existing in downloads.activeDownloads where existing.id == taskId {
                    existing.cancelToken.cancel()
                }
                downloadsRefreshSeq &+= 1
                downloads.removeActiveTask(id: taskId)
                downloads.upsertCompletedRecord(record)
                if let local = LocalPackageIcon.extractIcon(appId: record.appId, ipaPath: record.filePath) {
                    applyPurchasedArtwork([record.appId: local])
                }
                persistActiveDownloadsNow()
                reconcileCompletedDownloadsInBackground()
                refreshCacheBytesInBackground()
                DiagnosticLogger.shared.log(
                    "Download completed: bundleId=\(bundleId) version=\(record.version) format=\(record.packageFormat) size=\(record.fileSize)",
                    level: .info,
                    category: "Download"
                )
            } catch FfiError.Cancelled {
                // Paused (the task stays for Resume) or removed (the task is gone already).
                persistActiveDownloadsNow()
                refreshCacheBytesInBackground()
            } catch FfiError.TermsAcceptanceRequired {
                DiagnosticLogger.shared.log(
                    "Download requires App Store terms acceptance: bundleId=\(bundleId) platform=\(platform) allowPrompt=\(allowTermsPrompt)",
                    level: .warn,
                    category: "Download"
                )
                let message = allowTermsPrompt
                    ? L10n.tr("error.terms_acceptance_required")
                    : L10n.tr("terms.error.still_required")
                if let failedTask = downloads.activeDownloads.first(where: {
                    $0.id == taskId && $0.cancelToken === cancelToken
                }) {
                    failedTask.markFailed(message: message)
                    downloads.syncHasRunningDownloads()
                    persistActiveDownloadsNow()
                }
                refreshCacheBytesInBackground()
                if allowTermsPrompt {
                    requestTermsAcceptance(
                        accountId: accountId,
                        onAccepted: { [weak self] in
                            self?.resumeDownload(id: taskId, allowTermsPrompt: false)
                        },
                        onFailed: { [weak self] err in
                            guard let self,
                                  let failedTask = self.downloads.activeDownloads.first(where: {
                                      $0.id == taskId
                                  }),
                                  failedTask.isResumable
                            else { return }
                            failedTask.markFailed(
                                message: L10n.fmt(
                                    "terms.error.accept_failed",
                                    Formatters.friendlyError(err)
                                )
                            )
                            self.persistActiveDownloadsNow()
                        }
                    )
                }
            } catch {
                // Keep the task in `activeDownloads` with its persisted progress so the user can tap
                // "Resume" after switching Wi-Fi / Cellular / VPN without losing downloaded bytes!
                DiagnosticLogger.shared.log(
                    "Download failed: bundleId=\(bundleId) platform=\(platform) error=\(error.localizedDescription)",
                    level: .error,
                    category: "Download"
                )
                if let failedTask = downloads.activeDownloads.first(where: {
                    $0.id == taskId && $0.cancelToken === cancelToken
                }) {
                    failedTask.markFailed(message: Formatters.friendlyError(error))
                    downloads.syncHasRunningDownloads()
                    persistActiveDownloadsNow()
                }
                refreshCacheBytesInBackground()
            }
        }
        runningTasks[taskId] = (seq: seq, task: task)
    }

    private func applyDownloadStage(taskId: String, token: FfiCancelToken, stage: FfiDownloadStage) {
        guard let task = downloads.activeDownloads.first(where: {
            $0.id == taskId && $0.cancelToken === token
        }) else {
            return
        }
        if case let .resolved(externalVersionId, partialPath) = stage {
            task.resolvedExternalVersionId = externalVersionId
            task.resolvedPartialPath = partialPath
            persistActiveDownloadsNow()
            if task.didPurchaseLicense {
                task.didPurchaseLicense = false
                if task.accountId == account?.id {
                    insertPurchasedAppIfLoaded(
                        id: task.appId,
                        bundleId: task.bundleId,
                        name: task.appName,
                        version: nil,
                        artworkUrl: task.artworkUrl,
                        platform: task.platform
                    )
                }
            }
            return
        }
        switch stage {
        case let .decrypting(processedBytes, totalBytes) where processedBytes == 0 && totalBytes == 0:
            DiagnosticLogger.shared.log(
                "Initializing FairPlay decrypter: bundleId=\(task.bundleId)",
                level: .info,
                category: "Download"
            )
        case let .retrying(attempt, maxRetries, _, _, reason):
            DiagnosticLogger.shared.log(
                "Download retry \(attempt)/\(maxRetries) for \(task.bundleId): \(reason)",
                level: .warn,
                category: "Download"
            )
        default:
            break
        }
        let previousTotal = task.totalBytes
        task.applyProgressStage(stage, publishImmediately: downloads.isDownloadsTabVisible)
        let now = ProcessInfo.processInfo.systemUptime
        if (previousTotal == nil && task.totalBytes != nil)
            || (now - lastPersistedProgressUptime) >= 2.0
        {
            persistActiveDownloadsNow()
        }
    }
}
