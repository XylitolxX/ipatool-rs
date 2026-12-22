#if DEBUG
import SwiftUI
import UIKit

/// Launch-argument driven deterministic UI fixtures for multi-device / multi-OS visual QA
/// and Xcode SwiftUI `#Preview` canvases. Completely compiled out of Release builds.
enum UiFixtureScene: String, CaseIterable {
    case searchEmpty = "search_empty"
    case searchResults = "search_results"
    case searchError = "search_error"
    case librarySignedOut = "library_signed_out"
    case libraryPopulated = "library_populated"
    case detailSearch = "detail_search"
    case detailPurchased = "detail_purchased"
    case downloadsEmpty = "downloads_empty"
    case downloadsPopulated = "downloads_populated"
    case accountSignedOut = "account_signed_out"
    case accountSignedIn = "account_signed_in"
    case addAccount2FA = "add_account_2fa"
    case aboutPage = "about_page"
    case aboutUpdate = "about_update"
    case diagnosticsPage = "diagnostics_page"
    case caGuideSheet = "ca_guide_sheet"
    case storefrontSheet = "storefront_sheet"
    case termsConfirmAlert = "terms_confirm_alert"
    case toastBanner = "toast_banner"
    case updateToast = "update_toast"
}

enum UiFixtureLaunch {
    static var activeScene: UiFixtureScene? {
        if let raw = argumentValue(flag: "-ui-fixture") ?? ProcessInfo.processInfo.environment["IPATOOL_UI_FIXTURE"],
           let scene = UiFixtureScene(rawValue: raw)
        {
            return scene
        }
        return nil
    }

    static var dynamicTypeSizeOverride: DynamicTypeSize? {
        guard let raw = argumentValue(flag: "-ui-content-size")
            ?? ProcessInfo.processInfo.environment["IPATOOL_UI_CONTENT_SIZE"]
        else {
            return nil
        }
        switch raw.uppercased() {
        case "XS": return .xSmall
        case "S": return .small
        case "M": return .medium
        case "L": return .large
        case "XL": return .xLarge
        case "XXL": return .xxLarge
        case "XXXL": return .xxxLarge
        case "AX1": return .accessibility1
        case "AX2": return .accessibility2
        case "AX3": return .accessibility3
        case "AX4": return .accessibility4
        case "AX5": return .accessibility5
        default: return nil
        }
    }

    private static func argumentValue(flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: flag), idx + 1 < args.count {
            return args[idx + 1]
        }
        let prefix = flag + "="
        if let hit = args.first(where: { $0.hasPrefix(prefix) }) {
            return String(hit.dropFirst(prefix.count))
        }
        return nil
    }
}

@MainActor
enum UiFixtureData {
    private static var didPreseedArtwork = false

    static let iconTelegram = "fixture://icon/telegram"
    static let iconProcreate = "fixture://icon/procreate"
    static let iconShadowrocket = "fixture://icon/shadowrocket"
    static let iconNetdisk = "fixture://icon/netdisk"
    static let iconLumaFusion = "fixture://icon/lumafusion"
    static let iconSpatialCinema = "fixture://icon/spatial"

    static func preseedArtworkIfNeeded() {
        guard !didPreseedArtwork else { return }
        didPreseedArtwork = true

        let specs: [(url: String, symbol: String, top: UIColor, bottom: UIColor)] = [
            (iconTelegram, "paperplane.fill", UIColor(red: 0.16, green: 0.67, blue: 0.96, alpha: 1), UIColor(red: 0.08, green: 0.45, blue: 0.85, alpha: 1)),
            (iconProcreate, "paintbrush.pointed.fill", UIColor(red: 0.96, green: 0.34, blue: 0.56, alpha: 1), UIColor(red: 0.48, green: 0.20, blue: 0.88, alpha: 1)),
            (iconShadowrocket, "bolt.shield.fill", UIColor(red: 0.38, green: 0.40, blue: 0.96, alpha: 1), UIColor(red: 0.18, green: 0.18, blue: 0.66, alpha: 1)),
            (iconNetdisk, "externaldrive.fill.badge.icloud", UIColor(red: 0.13, green: 0.54, blue: 0.98, alpha: 1), UIColor(red: 0.07, green: 0.32, blue: 0.78, alpha: 1)),
            (iconLumaFusion, "film.stack.fill", UIColor(red: 0.98, green: 0.56, blue: 0.18, alpha: 1), UIColor(red: 0.82, green: 0.24, blue: 0.16, alpha: 1)),
            (iconSpatialCinema, "sparkles.tv.fill", UIColor(red: 0.16, green: 0.76, blue: 0.68, alpha: 1), UIColor(red: 0.09, green: 0.44, blue: 0.64, alpha: 1)),
        ]

        for spec in specs {
            ArtworkImageCache.shared.preseed(
                image: renderIcon(symbol: spec.symbol, top: spec.top, bottom: spec.bottom),
                for: spec.url
            )
        }
    }

    private static func renderIcon(symbol: String, top: UIColor, bottom: UIColor) -> UIImage {
        let size = CGSize(width: 180, height: 180)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let colors = [top.cgColor, bottom.cgColor] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0, 1]
            ) {
                ctx.cgContext.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: 0),
                    end: CGPoint(x: size.width, y: size.height),
                    options: []
                )
            }

            let config = UIImage.SymbolConfiguration(pointSize: 78, weight: .semibold)
            if let sym = UIImage(systemName: symbol, withConfiguration: config)?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            {
                let symSize = sym.size
                let origin = CGPoint(
                    x: (size.width - symSize.width) / 2,
                    y: (size.height - symSize.height) / 2
                )
                sym.draw(at: origin)
            }
        }
    }

    static let storefronts: [FfiStorefront] = [
        FfiStorefront(countryCode: "US", storeFrontId: "143441"),
        FfiStorefront(countryCode: "CN", storeFrontId: "143465"),
        FfiStorefront(countryCode: "HK", storeFrontId: "143463"),
        FfiStorefront(countryCode: "TW", storeFrontId: "143470"),
        FfiStorefront(countryCode: "JP", storeFrontId: "143462"),
        FfiStorefront(countryCode: "KR", storeFrontId: "143466"),
        FfiStorefront(countryCode: "SG", storeFrontId: "143464"),
        FfiStorefront(countryCode: "GB", storeFrontId: "143444"),
        FfiStorefront(countryCode: "DE", storeFrontId: "143443"),
        FfiStorefront(countryCode: "FR", storeFrontId: "143442"),
        FfiStorefront(countryCode: "CA", storeFrontId: "143455"),
        FfiStorefront(countryCode: "AU", storeFrontId: "143460"),
    ]

    static let accounts: [FfiAccountInfo] = [
        FfiAccountInfo(
            id: "acct-us-main",
            alias: "us-main",
            email: "alex.chen@icloud.com",
            name: "Alex Chen",
            directoryServicesId: "17744473208",
            storeFront: "143441-1,29",
            countryCode: "US",
            pod: "p42",
            active: true
        ),
        FfiAccountInfo(
            id: "acct-jp-games",
            alias: "jp-games",
            email: "alex.tokyo.store@example.jp",
            name: "Alex JP",
            directoryServicesId: "29481029384",
            storeFront: "143462-9,29",
            countryCode: "JP",
            pod: "p18",
            active: false
        ),
        FfiAccountInfo(
            id: "acct-cn-work",
            alias: nil,
            email: "work.china.appleid@example.cn",
            name: "Work CN",
            directoryServicesId: "84920193847",
            storeFront: "143465-19,29",
            countryCode: "CN",
            pod: "p61",
            active: false
        ),
    ]

    static let searchApps: [FfiApp] = [
        FfiApp(
            id: 686_449_807,
            bundleId: "ph.telegra.Telegraph",
            name: "Telegram Messenger",
            version: "13.0.2",
            price: 0,
            currency: "USD",
            formattedPrice: nil,
            sellerName: "Telegram FZ-LLC",
            artworkUrl: iconTelegram,
            description: "Pure instant messaging — simple, fast, secure, and synced across all your devices. Over 950 million active users worldwide.\n\nFast, synced, unlimited, secure, and open for developers. Supports end-to-end encrypted Secret Chats, large groups up to 200,000 members, channels, bots, and full multi-device cloud history.",
            releaseNotes: "• Improved media player gestures and Picture-in-Picture controls.\n• Faster large group message search and reduced memory footprint.\n• Stability and Liquid Glass visual polish.",
            fileSizeBytes: 158_432_256,
            minimumOsVersion: "15.0",
            primaryGenre: "Social Networking",
            averageRating: 4.7,
            currentVersionReleaseDate: "2026-12-10T12:00:00Z",
            platform: .iphone
        ),
        FfiApp(
            id: 425_073_498,
            bundleId: "si.savage.procreate",
            name: "Procreate — Digital Illustration & Sketch Studio",
            version: "5.4.1",
            price: 12.99,
            currency: "USD",
            formattedPrice: "$12.99",
            sellerName: "Savage Interactive Pty Ltd",
            artworkUrl: iconProcreate,
            description: "Loved by creative pros and aspiring artists alike, Procreate is the leading creative application made for iPad.",
            releaseNotes: "New dynamic brushes and Apple Pencil Pro squeeze gestures.",
            fileSizeBytes: 612_489_216,
            minimumOsVersion: "16.3",
            primaryGenre: "Graphics & Design",
            averageRating: 4.8,
            currentVersionReleaseDate: "2026-11-28T08:00:00Z",
            platform: .ipad
        ),
        FfiApp(
            id: 932_747_118,
            bundleId: "com.liguangming.Shadowrocket",
            name: "Shadowrocket",
            version: "2.2.68",
            price: 2.99,
            currency: "USD",
            formattedPrice: "$2.99",
            sellerName: "Shadow Launch Technology Limited",
            artworkUrl: iconShadowrocket,
            description: "Rule based proxy utility client for iPhone/iPad with full IPv6, DNS over HTTPS, and traffic inspection.",
            releaseNotes: "Performance improvements and rule engine refinements.",
            fileSizeBytes: 42_918_400,
            minimumOsVersion: "15.0",
            primaryGenre: "Utilities",
            averageRating: 4.6,
            currentVersionReleaseDate: "2026-12-04T09:30:00Z",
            platform: .iphone
        ),
        FfiApp(
            id: 547_166_701,
            bundleId: "com.baidu.netdisk",
            name: "Baidu Netdisk Desktop",
            version: "8.11.2",
            price: 0,
            currency: "USD",
            formattedPrice: nil,
            sellerName: "Beijing Baidu Netcom Science & Technology Co., Ltd.",
            artworkUrl: iconNetdisk,
            description: "Cloud storage, backup, and fast file sharing package for macOS.",
            releaseNotes: "Apple Silicon stability updates.",
            fileSizeBytes: 448_560_113,
            minimumOsVersion: "13.0",
            primaryGenre: "Productivity",
            averageRating: 4.3,
            currentVersionReleaseDate: "2026-12-16T04:00:00Z",
            platform: .macos
        ),
        FfiApp(
            id: 1_062_022_008,
            bundleId: "com.luma-touch.LumaFusion",
            name: "LumaFusion Pro Video Editor",
            version: "5.2.0",
            price: 29.99,
            currency: "USD",
            formattedPrice: "$29.99",
            sellerName: "Luma Touch LLC",
            artworkUrl: iconLumaFusion,
            description: "Multitrack mobile video editing suite with HDR color grading and multicam sync.",
            releaseNotes: "ProRes RAW support and timeline snapping improvements.",
            fileSizeBytes: 289_104_896,
            minimumOsVersion: "16.0",
            primaryGenre: "Photo & Video",
            averageRating: 4.8,
            currentVersionReleaseDate: "2026-11-12T10:00:00Z",
            platform: .ipad
        ),
        FfiApp(
            id: 6_478_123_901,
            bundleId: "com.spatial.cinema.player",
            name: "Spatial Cinema 3D",
            version: "2.1.4",
            price: -1,
            currency: nil,
            formattedPrice: nil,
            sellerName: "Spatial Labs Inc.",
            artworkUrl: iconSpatialCinema,
            description: "Immersive theater player built for Apple Vision Pro.",
            releaseNotes: nil,
            fileSizeBytes: 94_371_840,
            minimumOsVersion: "2.0",
            primaryGenre: "Entertainment",
            averageRating: 4.5,
            currentVersionReleaseDate: "2026-12-01T10:00:00Z",
            platform: .visionos
        ),
    ]

    static let purchasedApps: [FfiPurchasedApp] = [
        FfiPurchasedApp(
            id: 686_449_807,
            bundleId: "ph.telegra.Telegraph",
            name: "Telegram Messenger",
            version: "13.0.2",
            artworkUrl: iconTelegram,
            purchaseDate: "2024-03-18T11:22:33Z",
            purchaseDateUnix: 1_710_760_953,
            platforms: [.iphone, .ipad, .macos, .visionos],
            defaultPlatform: .iphone
        ),
        FfiPurchasedApp(
            id: 425_073_498,
            bundleId: "si.savage.procreate",
            name: "Procreate — Digital Illustration & Sketch Studio",
            version: "5.4.1",
            artworkUrl: iconProcreate,
            purchaseDate: "2023-09-02T16:40:00Z",
            purchaseDateUnix: 1_693_672_800,
            platforms: [.ipad],
            defaultPlatform: .ipad
        ),
        FfiPurchasedApp(
            id: 932_747_118,
            bundleId: "com.liguangming.Shadowrocket",
            name: "Shadowrocket",
            version: "2.2.68",
            artworkUrl: iconShadowrocket,
            purchaseDate: "2022-11-11T08:15:00Z",
            purchaseDateUnix: 1_668_154_500,
            platforms: [.iphone, .ipad, .macos],
            defaultPlatform: .iphone
        ),
        FfiPurchasedApp(
            id: 547_166_701,
            bundleId: "com.baidu.netdisk",
            name: "Baidu Netdisk Desktop",
            version: "8.11.2",
            artworkUrl: iconNetdisk,
            purchaseDate: "2025-05-20T09:00:00Z",
            purchaseDateUnix: 1_747_731_600,
            platforms: [.macos],
            defaultPlatform: .macos
        ),
        FfiPurchasedApp(
            id: 1_062_022_008,
            bundleId: "com.luma-touch.LumaFusion",
            name: "LumaFusion Pro Video Editor",
            version: "5.2.0",
            artworkUrl: iconLumaFusion,
            purchaseDate: "2024-08-14T18:20:00Z",
            purchaseDateUnix: 1_723_659_600,
            platforms: [.iphone, .ipad],
            defaultPlatform: .ipad
        ),
    ]

    static let sampleVersionList = FfiVersionList(
        appId: 686_449_807,
        latestExternalVersionId: "897726253",
        versions: [
            FfiVersionEntry(externalVersionId: "897726253", displayVersion: "13.0.2", isLatest: true),
            FfiVersionEntry(externalVersionId: "895104812", displayVersion: "12.9.4", isLatest: false),
            FfiVersionEntry(externalVersionId: "892004198", displayVersion: nil, isLatest: false),
            FfiVersionEntry(externalVersionId: "888319204", displayVersion: nil, isLatest: false),
        ]
    )

    static let sampleResolvedVersionMetadata: [String: FfiVersionMetadata] = [
        "897726253": FfiVersionMetadata(
            externalVersionId: "897726253",
            bundleShortVersion: "13.0.2",
            bundleVersion: "31204",
            releaseDate: "2026-12-10T12:00:00Z"
        ),
        "895104812": FfiVersionMetadata(
            externalVersionId: "895104812",
            bundleShortVersion: "12.9.4",
            bundleVersion: "30819",
            releaseDate: "2026-11-04T09:15:00Z"
        ),
    ]

    static func makeActiveDownloads() -> [ActiveDownloadTask] {
        let downloading = ActiveDownloadTask(
            id: "fixture-dl-1",
            appId: 686_449_807,
            appName: "Telegram Messenger",
            bundleId: "ph.telegra.Telegraph",
            externalVersionId: "897726253",
            versionLabel: "v13.0.2",
            artworkUrl: iconTelegram,
            platform: .iphone,
            autoPurchase: false,
            accountId: "acct-jp-games",
            accountLabel: "jp-games",
            accountCountryCode: "JP",
            cancelToken: FfiCancelToken(),
            totalBytes: 158_432_256
        )
        downloading.applyProgressStage(
            .downloading(
                receivedBytes: 98_228_000,
                totalBytes: 158_432_256,
                bytesPerSec: 19_293_798
            ),
            publishImmediately: true
        )

        let macosDecrypting = ActiveDownloadTask(
            id: "fixture-dl-macos",
            appId: 547_166_701,
            appName: "Baidu Netdisk Desktop",
            bundleId: "com.baidu.netdisk.osx.manager",
            externalVersionId: "897072952",
            versionLabel: "v8.11.2",
            artworkUrl: iconNetdisk,
            platform: .macos,
            autoPurchase: false,
            accountId: "acct-cn-long",
            accountLabel: "nitianzero",
            accountCountryCode: "CN",
            cancelToken: FfiCancelToken(),
            totalBytes: 5_900_000,
            initialReceivedBytes: 5_900_000
        )
        macosDecrypting.applyProgressStage(
            .decrypting(processedBytes: 2_950_000, totalBytes: 5_900_000),
            publishImmediately: true
        )

        let pausedFailed = ActiveDownloadTask(
            id: "fixture-dl-2",
            appId: 425_073_498,
            appName: "Procreate — Digital Illustration & Sketch Studio",
            bundleId: "si.savage.procreate",
            externalVersionId: nil,
            versionLabel: "v5.4.1",
            artworkUrl: iconProcreate,
            platform: .ipad,
            autoPurchase: false,
            accountId: "acct-us-main",
            accountLabel: "us-main",
            accountCountryCode: "US",
            cancelToken: FfiCancelToken(),
            totalBytes: 612_489_216,
            initialStageKind: .pausedFailed,
            initialReceivedBytes: 245_000_000,
            initialIsPaused: true,
            initialFailureMessage: "Network connection reset by peer after 3 retries. Partial data preserved."
        )
        return [macosDecrypting, downloading, pausedFailed]
    }

    static let completedDownloads: [FfiDownloadedIpa] = [
        FfiDownloadedIpa(
            id: "fixture-ipa-1",
            appId: 932_747_118,
            displayName: "Shadowrocket",
            bundleId: "com.liguangming.Shadowrocket",
            version: "2.2.68",
            buildVersion: "2481",
            externalVersionId: "891234567",
            artworkUrl: iconShadowrocket,
            appleId: "alex.chen@icloud.com",
            filePath: "/tmp/Shadowrocket_2.2.68.ipa",
            fileSize: 42_918_400,
            downloadedAtUnix: 1_766_275_200,
            hasSinf: true,
            platform: .iphone,
            packageFormat: .ipa,
            supportsLocalIosInstall: true
        ),
        FfiDownloadedIpa(
            id: "fixture-ipa-2",
            appId: 1_062_022_008,
            displayName: "LumaFusion Pro Video Editor",
            bundleId: "com.luma-touch.LumaFusion",
            version: "5.2.0",
            buildVersion: "5201",
            externalVersionId: "889112233",
            artworkUrl: iconLumaFusion,
            appleId: "alex.tokyo.store@example.jp",
            filePath: "/tmp/LumaFusion_5.2.0.ipa",
            fileSize: 289_104_896,
            downloadedAtUnix: 1_766_188_800,
            hasSinf: true,
            platform: .ipad,
            packageFormat: .ipa,
            supportsLocalIosInstall: true
        ),
        FfiDownloadedIpa(
            id: "fixture-pkg-3",
            appId: 547_166_701,
            displayName: "Baidu Netdisk Desktop",
            bundleId: "com.baidu.netdisk",
            version: "8.11.2",
            buildVersion: "8112",
            externalVersionId: "897072952",
            artworkUrl: iconNetdisk,
            appleId: "alex.chen@icloud.com",
            filePath: "/tmp/BaiduNetdisk_8.11.2.pkg",
            fileSize: 448_560_113,
            downloadedAtUnix: 1_766_102_400,
            hasSinf: false,
            platform: .macos,
            packageFormat: .pkg,
            supportsLocalIosInstall: false
        ),
    ]

    static let sampleOtaSessionInfo = FfiOtaSessionInfo(
        host: "ipatool-ota.local",
        port: 8443,
        token: "fixture-token",
        manifestUrl: "https://ipatool-ota.local:8443/fixture-token/manifest.plist",
        itmsUrl: "itms-services://?action=download-manifest&url=https://ipatool-ota.local:8443/fixture-token/manifest.plist",
        caUrl: "http://127.0.0.1:8443/fixture-token/ca.mobileconfig",
        ipaUrl: "https://ipatool-ota.local:8443/fixture-token/app.ipa",
        httpIpaUrl: "http://127.0.0.1:8443/fixture-token/app.ipa",
        pingUrl: "https://ipatool-ota.local:8443/fixture-token/ping",
        landingUrl: "http://127.0.0.1:8443/fixture-token",
        caFingerprint: "A4:91:3C:8B:F0:22:7E:15",
        displayName: "Shadowrocket",
        bundleId: "com.liguangming.Shadowrocket",
        bundleVersion: "2.2.68",
        fileSize: 42_918_400
    )

    static let sampleAppUpdate = AppUpdateInfo(
        version: "0.5.2",
        tagName: "v0.5.2",
        releaseUrl: URL(string: "https://github.com/Kosthi/ipatool-rs/releases/tag/v0.5.2")!,
        releaseSummary: "Faster macOS .pkg decryption on iOS, About & Update checker, and redacted diagnostic log export."
    )

    static let sampleDiagnosticLogs: [String] = [
        "2026-12-21T15:40:01.120Z [iOS/INFO] App: App launched: v0.5.1 (1), iOS 26.5, device=iPhone17,2",
        "2026-12-21T15:40:01.340Z [iOS/INFO] Core: Core ready: accounts=2, activeRegion=US, restoredActive=0, completed=3",
        "2026-12-21T15:40:05.812Z [Rust/INFO] ipatool_core::adi: completed Store ADI device provisioning",
        "2026-12-21T15:40:12.405Z [iOS/INFO] Download: Download started: bundleId=ph.telegra.Telegraph appId=686449807 platform=iphone version=11.7.1 region=US",
        "2026-12-21T15:40:18.920Z [iOS/INFO] Download: Download completed: bundleId=ph.telegra.Telegraph version=11.7.1 format=ipa size=94371840",
        "2026-12-21T15:41:02.114Z [iOS/INFO] OTA: Start OTA install: bundleId=com.liguangming.Shadowrocket version=2.2.68 mode=automatic",
        "2026-12-21T15:41:02.590Z [iOS/INFO] OTA: OTA resolved Zero-CA transport: session=com.liguangming.Shadowrocket host=ota.claudx.top port=8443",
    ]
}

struct UiFixtureRootView: View {
    @EnvironmentObject private var store: AppStoreModel
    let scene: UiFixtureScene

    var body: some View {
        switch scene {
        case .detailSearch:
            AdaptiveNavigationContainer {
                AppDetailView(
                    fixtureApp: UiFixtureData.searchApps[0],
                    versionList: UiFixtureData.sampleVersionList,
                    resolvedMetadata: UiFixtureData.sampleResolvedVersionMetadata
                )
            }
        case .termsConfirmAlert:
            RootTabView(fixtureScene: scene)
                .onAppear {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        store.presentFixtureTermsPromptIfNeeded()
                    }
                }
        case .detailPurchased:
            AdaptiveNavigationContainer {
                AppDetailView(
                    fixturePurchasedApp: UiFixtureData.purchasedApps[0],
                    initialPlatform: .macos,
                    versionList: UiFixtureData.sampleVersionList,
                    resolvedMetadata: UiFixtureData.sampleResolvedVersionMetadata
                )
            }
        case .addAccount2FA:
            AddAccountSheetView(fixtureTwoFactorEmail: "alex.chen@icloud.com")
        case .aboutPage, .aboutUpdate:
            AdaptiveNavigationContainer {
                AboutView()
            }
        case .diagnosticsPage:
            AdaptiveNavigationContainer {
                DiagnosticsSettingsView()
            }
        default:
            RootTabView(fixtureScene: scene)
        }
    }
}

// MARK: - SwiftUI Previews for Xcode Canvas / MCP RenderPreview

@MainActor
private func makePreviewContainer(scene: UiFixtureScene) -> some View {
    let store = AppStoreModel(uiFixture: scene)
    let ota = OtaInstallManager(uiFixture: scene)
    return UiFixtureRootView(scene: scene)
        .environmentObject(store)
        .environmentObject(store.downloads)
        .environmentObject(store.updateChecker)
        .environmentObject(ota)
        .termsConfirmationAlert(store: store)
}

#Preview("Search Results") {
    makePreviewContainer(scene: .searchResults)
}

#Preview("Library Populated") {
    makePreviewContainer(scene: .libraryPopulated)
}

#Preview("App Detail") {
    makePreviewContainer(scene: .detailSearch)
}

#Preview("Downloads & OTA") {
    makePreviewContainer(scene: .downloadsPopulated)
}

#Preview("Account Multi-ID") {
    makePreviewContainer(scene: .accountSignedIn)
}

#Preview("CA Trust Guide") {
    makePreviewContainer(scene: .caGuideSheet)
}

#Preview("Terms Confirmation Alert") {
    makePreviewContainer(scene: .termsConfirmAlert)
}
#endif
