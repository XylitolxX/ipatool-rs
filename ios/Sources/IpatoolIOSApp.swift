import SwiftUI

@main
struct IpatoolIOSApp: App {
    @StateObject private var store: AppStoreModel
    @StateObject private var otaManager: OtaInstallManager
    @Environment(\.scenePhase) private var scenePhase

    #if DEBUG
    private let fixtureScene: UiFixtureScene?
    private let fixtureDynamicType: DynamicTypeSize?
    #endif

    init() {
        #if DEBUG
        let activeScene = UiFixtureLaunch.activeScene
        self.fixtureScene = activeScene
        self.fixtureDynamicType = UiFixtureLaunch.dynamicTypeSizeOverride
        if let activeScene {
            _store = StateObject(wrappedValue: AppStoreModel(uiFixture: activeScene))
            _otaManager = StateObject(wrappedValue: OtaInstallManager(uiFixture: activeScene))
            return
        }
        #endif
        let appStore = AppStoreModel()
        _store = StateObject(wrappedValue: appStore)
        _otaManager = StateObject(wrappedValue: OtaInstallManager())
    }

    var body: some Scene {
        WindowGroup {
            rootContent
                .environmentObject(store)
                .environmentObject(store.downloads)
                .environmentObject(store.updateChecker)
                .environmentObject(otaManager)
                .termsConfirmationAlert(store: store)
                .task {
                    #if DEBUG
                    guard fixtureScene == nil else { return }
                    #endif
                    DiagnosticLogger.shared.log(
                        "App launched: v\(AppUpdateChecker.currentAppVersion) (\(AppUpdateChecker.currentBuildNumber)), iOS \(UIDevice.current.systemVersion), device=\(DiagnosticLogger.hardwareModelIdentifier())",
                        level: .info,
                        category: "App"
                    )
                    async let otaRestore: Void = otaManager.restoreInterruptedSessionIfNeeded(core: store.core)
                    async let updateCheck: Void = store.checkForUpdatesOnLaunch()
                    _ = await (otaRestore, updateCheck)
                }
                .onChange(of: scenePhase) { newPhase in
                    #if DEBUG
                    guard fixtureScene == nil else { return }
                    #endif
                    switch newPhase {
                    case .active:
                        store.refreshDownloadsAndCache()
                        Task {
                            await otaManager.handleAppDidBecomeActive(core: store.core)
                        }
                    case .inactive, .background:
                        store.persistActiveDownloadsNow()
                    @unknown default:
                        break
                    }
                }
        }
    }

    @ViewBuilder
    private var rootContent: some View {
        #if DEBUG
        if let fixtureScene {
            if let overrideType = fixtureDynamicType {
                UiFixtureRootView(scene: fixtureScene)
                    .dynamicTypeSize(overrideType)
            } else {
                UiFixtureRootView(scene: fixtureScene)
            }
        } else {
            RootTabView()
        }
        #else
        RootTabView()
        #endif
    }
}
