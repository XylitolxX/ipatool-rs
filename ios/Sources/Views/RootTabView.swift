import SwiftUI
import UIKit

struct RootTabView: View {
    @EnvironmentObject private var store: AppStoreModel
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var updateChecker: AppUpdateChecker
    @EnvironmentObject private var otaManager: OtaInstallManager

    #if DEBUG
    private let fixtureScene: UiFixtureScene?

    init(fixtureScene: UiFixtureScene? = nil) {
        self.fixtureScene = fixtureScene
    }
    #else
    init() {}
    #endif

    @ViewBuilder
    private var searchTabContent: some View {
        #if DEBUG
        switch fixtureScene {
        case .searchResults, .toastBanner, .updateToast, .termsConfirmAlert:
            SearchTabView(
                fixtureQuery: "Telegram",
                fixtureResults: UiFixtureData.searchApps,
                fixtureHasSearched: true
            )
        case .searchError:
            SearchTabView(
                fixtureQuery: "Telegram",
                fixtureErrorMessage: "Network timeout while contacting Apple App Store search endpoint (mzstatic.com).",
                fixtureHasSearched: true
            )
        case .storefrontSheet:
            SearchTabView(fixtureShowStorefrontPicker: true)
        default:
            SearchTabView()
        }
        #else
        SearchTabView()
        #endif
    }

    var body: some View {
        // Native TabView: on iOS 26+ the system renders the floating
        // Liquid Glass tab bar itself (refraction, specular highlights,
        // selection pill morphing, scroll-edge effects). A hand-drawn
        // glassEffect capsule cannot reproduce that rendering, so do
        // not replace this with a custom dock.
        TabView(selection: $store.selectedTab) {
            searchTabContent
                .tabItem {
                    Label(L10n.tr("tab.search"), systemImage: "magnifyingglass")
                }
                .tag(RootTab.search)

            DownloadsTabView()
                .tabItem {
                    Label(L10n.tr("tab.downloads"), systemImage: "arrow.down.circle.fill")
                }
                .tag(RootTab.downloads)
                .badge(downloads.activeDownloads.count)

            LibraryTabView()
                .tabItem {
                    Label(L10n.tr("tab.library"), systemImage: "bag.fill")
                }
                .tag(RootTab.library)

            AccountTabView()
                .tabItem {
                    Label(L10n.tr("tab.account"), systemImage: "person.crop.circle.fill")
                }
                .tag(RootTab.account)
                .badge(updateChecker.hasUnseenUpdate ? Text(L10n.tr("tab.account.update_badge")) : nil)
        }
        // Behind every tab, full-bleed to the window corners so the
        // launch sheet never shows through at the edges mid-transition.
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .modifier(AppLockGate())
        .overlay(alignment: .top) {
            ToastBannerOverlay(toast: store.toast)
        }
        .sheet(isPresented: $otaManager.showCaGuideSheet) {
            CaTrustGuideSheet(sessionState: otaManager.caGuideSessionState)
                .environmentObject(otaManager)
        }
        .alert(
            L10n.tr("common.notice"),
            isPresented: Binding(
                get: { store.alertMessage != nil },
                set: { if !$0 { store.alertMessage = nil } }
            ),
            actions: {
                Button(L10n.tr("common.ok"), role: .cancel) {
                    store.alertMessage = nil
                }
            },
            message: {
                Text(store.alertMessage ?? "")
            }
        )
    }
}

struct TermsConfirmationAlertModifier: ViewModifier {
    @ObservedObject var store: AppStoreModel

    func body(content: Content) -> some View {
        content.alert(
            L10n.tr("terms.alert.title"),
            isPresented: Binding(
                get: { store.pendingTermsPrompt != nil },
                // Keep `set` as a no-op: on iOS 15 SwiftUI writes `false` BEFORE the button
                // action runs (whereas iOS 16+ runs the button action first). Both native alert
                // buttons explicitly clear/consume `pendingTermsPrompt` across iOS 15–26.
                set: { _ in }
            ),
            presenting: store.pendingTermsPrompt
        ) { _ in
            Button(L10n.tr("common.cancel"), role: .cancel) {
                store.cancelPendingTermsAcceptance()
            }
            Button(L10n.tr("terms.alert.accept_button")) {
                store.confirmPendingTermsAcceptance()
            }
        } message: { prompt in
            Text(
                L10n.fmt(
                    "terms.alert.message",
                    prompt.accountEmail,
                    prompt.accountCountryCode
                )
            )
        }
    }
}

extension View {
    func termsConfirmationAlert(store: AppStoreModel) -> some View {
        modifier(TermsConfirmationAlertModifier(store: store))
    }
}

private struct ToastBannerOverlay: View {
    @ObservedObject var toast: ToastBannerState
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var topOffset: CGFloat {
        // Only iPadOS 18+/26+ places the floating TabBar along the top edge.
        // iPhone Duo unfolded also reports `.regular` horizontal size class, but keeps its
        // floating TabBar on the right vertical rail, leaving the top navigation bar clear.
        if UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular {
            if #available(iOS 18.0, *) {
                return 54
            }
            return 12
        }
        return horizontalSizeClass == .regular ? 10 : 8
    }

    var body: some View {
        if let message = toast.message {
            if toast.isInteractive {
                HStack(spacing: 8) {
                    Button {
                        toast.triggerAction()
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: toast.systemImage)
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.accentColor)
                            Text(message)
                                .font(.footnote.weight(.medium))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            if let actionLabel = toast.actionLabel {
                                Text(actionLabel)
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.accentColor, in: Capsule())
                                    .fixedSize()
                            }
                        }
                    }
                    .buttonStyle(.plain)

                    Button {
                        toast.dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.tr("common.close"))
                }
                .padding(.leading, 14)
                .padding(.trailing, 8)
                .padding(.vertical, 7)
                .adaptiveToastSurface(interactive: true)
                .padding(.horizontal, 16)
                .padding(.top, topOffset)
                .transition(.move(edge: .top).combined(with: .opacity))
            } else {
                HStack(spacing: 8) {
                    Image(systemName: toast.systemImage)
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.accentColor)
                    Text(message)
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .adaptiveToastSurface()
                .padding(.horizontal, 16)
                .padding(.top, topOffset)
                .transition(.move(edge: .top).combined(with: .opacity))
                .allowsHitTesting(false)
            }
        }
    }
}
