import SwiftUI
import UIKit

extension FfiPurchasedApp {
    func toFfiApp(platform: FfiPlatform) -> FfiApp {
        FfiApp(
            id: id,
            bundleId: bundleId,
            name: name,
            version: version,
            price: -1.0,
            currency: nil,
            formattedPrice: nil,
            sellerName: nil,
            artworkUrl: artworkUrl,
            description: nil,
            releaseNotes: nil,
            fileSizeBytes: nil,
            minimumOsVersion: nil,
            primaryGenre: nil,
            averageRating: nil,
            currentVersionReleaseDate: nil,
            platform: platform
        )
    }
}

struct LibraryTabView: View {
    @EnvironmentObject private var store: AppStoreModel
    @State private var filterQuery: String = ""
    @State private var selectedPlatformFilter: FfiPlatform?
    @State private var dateRange: Int = 0 // 0 all, 1 month, 6 months, 12 months
    @State private var showCommerceErrorDetails: Bool = false
    @State private var selecting: Bool = false
    @State private var selectedIds: Set<Int64> = []

    private static let filterablePlatforms: [FfiPlatform] = [.iphone, .ipad, .macos, .visionos]
    private var rangeMonths: [Int?] { [nil, 1, 6, 12] }

    private func computeFilteredApps() -> [FfiPurchasedApp] {
        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let cutoff: Date? = rangeMonths[dateRange].flatMap {
            Calendar.current.date(byAdding: .month, value: -$0, to: Date())
        }
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd"
        return store.purchasedApps.filter { app in
            if let plat = selectedPlatformFilter, !app.platforms.contains(plat) { return false }
            if let cutoff, let raw = app.purchaseDate,
               let d = fmt.date(from: String(raw.prefix(10))), d < cutoff { return false }
            guard !trimmed.isEmpty else { return true }
            if app.name.localizedCaseInsensitiveContains(trimmed)
                || app.bundleId.localizedCaseInsensitiveContains(trimmed) { return true }
            return trimmed.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
                && String(app.id).contains(trimmed)
        }
    }

    var body: some View {
        AdaptiveNavigationContainer {
            Group {
                if store.account == nil { signedOutPlaceholder } else { libraryContent }
            }
            .navigationBarHidden(true)
            .onAppear { maybeAutoLoadPurchases() }
            .onChange(of: store.selectedTab) { if $0 == .library { maybeAutoLoadPurchases() } }
            .onChange(of: store.account?.id) { _ in
                showCommerceErrorDetails = false
                if store.selectedTab == .library { maybeAutoLoadPurchases() }
            }
        }
    }

    private func maybeAutoLoadPurchases() {
        guard store.account != nil else { return }
        store.loadPurchasedApps(forceRefresh: false)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Spacer()
                HStack(spacing: 18) {
                    Button(selecting ? L10n.tr("common.done") : L10n.tr("library.select")) {
                        selecting.toggle(); if !selecting { selectedIds.removeAll() }
                    }
                    Menu {
                        Button { store.loadPurchasedApps(forceRefresh: true) } label: {
                            Label(L10n.tr("common.refresh"), systemImage: "arrow.clockwise")
                        }
                        Divider()
                        Button { selectedPlatformFilter = nil } label: {
                            Label(L10n.tr("library.filter.all"),
                                  systemImage: selectedPlatformFilter == nil ? "checkmark" : "square.grid.2x2")
                        }
                        ForEach(Self.filterablePlatforms, id: \.self) { plat in
                            Button {
                                selectedPlatformFilter = selectedPlatformFilter == plat ? nil : plat
                            } label: {
                                Label(plat.localizedTitle,
                                      systemImage: selectedPlatformFilter == plat ? "checkmark" : plat.systemImageName)
                            }
                        }
                    } label: { Image(systemName: "ellipsis").font(.headline) }
                }
                .font(.body.weight(.medium)).foregroundColor(.primary)
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
            }
            Text(L10n.tr("library.nav_title"))
                .font(.system(size: 34, weight: .bold))
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                TextField(L10n.tr("library.search_prompt"), text: $filterQuery)
                    .autocorrectionDisabled()
                if !filterQuery.isEmpty {
                    Button { filterQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(Color(.systemGray5), in: Capsule())
            HStack(spacing: 0) {
                ForEach(Array([L10n.tr("library.filter.all"), L10n.tr("library.range.1m"),
                               L10n.tr("library.range.6m"), L10n.tr("library.range.1y")].enumerated()),
                        id: \.offset) { idx, title in
                    Button(title) { dateRange = idx }
                        .font(.subheadline.weight(dateRange == idx ? .semibold : .regular))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                        .background(dateRange == idx ? Color(.secondarySystemGroupedBackground) : Color.clear,
                                    in: Capsule())
                }
            }
            .padding(3)
            .background(Color(.systemGray5), in: Capsule())
            if let email = store.account?.email {
                Text("\(L10n.tr("library.account_label"))\(email)")
                    .font(.subheadline).foregroundColor(.secondary)
            }
            purchasesDiagnosticsView()
        }
    }

    @ViewBuilder
    private func purchasesDiagnosticsView(alignment: HorizontalAlignment = .leading) -> some View {
        if let diagnostics = store.purchasesDiagnostics {
            VStack(alignment: alignment, spacing: 4) {
                Text(L10n.fmt("library.diagnostics.summary",
                              diagnostics.daapCount, diagnostics.commerceCount))
                    .font(.caption2).foregroundColor(.secondary)
                if let commerceError = diagnostics.commerceError, !commerceError.isEmpty {
                    Button { withAnimation { showCommerceErrorDetails.toggle() } } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text(L10n.tr("library.diagnostics.commerce_failed"))
                            Image(systemName: showCommerceErrorDetails ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }.font(.caption2).foregroundColor(.orange)
                    }.buttonStyle(.plain)
                    if showCommerceErrorDetails {
                        Text(commerceError)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.secondary).textSelection(.enabled)
                        Button {
                            UIPasteboard.general.string = commerceError
                            store.toast.show(L10n.tr("library.diagnostics.error_copied"),
                                             systemImage: "doc.on.doc")
                        } label: {
                            Label(L10n.tr("library.diagnostics.copy_error"), systemImage: "doc.on.doc")
                                .font(.caption2)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var libraryContent: some View {
        let matching = computeFilteredApps()
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                header
                if store.isLoadingPurchases && store.purchasedApps.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView().scaleEffect(1.2)
                        Text(L10n.tr("library.loading_title")).font(.subheadline.weight(.medium))
                        Text(L10n.tr("library.loading_subtitle"))
                            .font(.caption).foregroundColor(.secondary)
                    }.frame(maxWidth: .infinity).padding(.vertical, 40)
                } else if let err = store.purchasesError, store.purchasedApps.isEmpty {
                    placeholder(icon: "exclamationmark.triangle", color: .orange,
                                title: L10n.tr("library.failed_title"), subtitle: err,
                                button: L10n.tr("common.retry")) {
                        store.loadPurchasedApps(forceRefresh: true)
                    }
                } else if store.purchasedApps.isEmpty {
                    placeholder(icon: "books.vertical", color: .secondary,
                                title: L10n.tr("library.empty_title"),
                                subtitle: L10n.tr("library.empty_subtitle"),
                                button: L10n.tr("common.refresh")) {
                        store.loadPurchasedApps(forceRefresh: true)
                    }
                } else if matching.isEmpty {
                    placeholder(icon: "line.3.horizontal.decrease.circle", color: .secondary,
                                title: L10n.tr("library.no_filter_matches_title"),
                                subtitle: L10n.tr("library.no_filter_matches_subtitle"),
                                button: nil) {}
                } else {
                    Text(L10n.fmt("library.items_count", matching.count))
                        .font(.subheadline).foregroundColor(.secondary)
                        .padding(.leading, 6)
                    ForEach(matching, id: \.id) { purchased in
                        row(purchased)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            .readableContentWidth(maxWidth: 760)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .refreshable { await store.reloadPurchasedAppsAsync() }
        .safeAreaInset(edge: .bottom) {
            if selecting && !selectedIds.isEmpty {
                Button {
                    for app in store.purchasedApps where selectedIds.contains(app.id) {
                        store.startDownload(app: app.toFfiApp(platform: app.defaultPlatform),
                                            externalVersionId: nil, versionLabel: app.version)
                    }
                    selecting = false; selectedIds.removeAll()
                } label: {
                    Text(L10n.fmt("library.batch_download", selectedIds.count))
                        .fontWeight(.semibold).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .buttonBorderShape(.capsule).padding(.horizontal, 16).padding(.bottom, 8)
            }
        }
    }

    private func placeholder(icon: String, color: Color, title: String, subtitle: String,
                             button: String?, action: @escaping () -> Void) -> some View {
        VStack(spacing: 12) {
            PlaceholderHeroIcon(systemName: icon, color: color)
            Text(title).font(.headline).multilineTextAlignment(.center)
            Text(subtitle).font(.subheadline).foregroundColor(.secondary)
                .multilineTextAlignment(.center).padding(.horizontal, 24)
            if let button {
                Button(button, action: action)
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 40)
    }

    @ViewBuilder
    private func row(_ purchased: FfiPurchasedApp) -> some View {
        let targetPlatform = selectedPlatformFilter ?? purchased.defaultPlatform
        let downloaded = store.downloads.completedDownloads.first { $0.appId == purchased.id }
        let content = HStack(spacing: 14) {
            if selecting {
                Image(systemName: selectedIds.contains(purchased.id)
                      ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(selectedIds.contains(purchased.id) ? .accentColor : .secondary)
            }
            AppArtworkView(urlString: purchased.artworkUrl, size: 64).equatable()
            VStack(alignment: .leading, spacing: 4) {
                Text(purchased.name).font(.body.weight(.semibold)).lineLimit(2)
                if let raw = purchased.purchaseDate, !raw.isEmpty {
                    Text(L10n.fmt("library.purchased_on", String(raw.prefix(10))))
                        .font(.subheadline).foregroundColor(.secondary)
                }
                if let downloaded {
                    Text(L10n.fmt("library.downloaded_version", downloaded.version))
                        .font(.caption.weight(.medium)).foregroundColor(.green)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.green.opacity(0.12), in: Capsule())
                        .overlay(Capsule().stroke(Color.green.opacity(0.35), lineWidth: 1))
                }
            }
            Spacer(minLength: 8)
            Button(downloaded != nil ? L10n.tr("library.install") : L10n.tr("detail.versions.download_button")) {
                store.startDownload(app: purchased.toFfiApp(platform: targetPlatform),
                                    externalVersionId: nil, versionLabel: purchased.version)
            }
            .font(.subheadline.weight(.semibold)).foregroundColor(.primary)
            .padding(.horizontal, 22).padding(.vertical, 9)
            .background(Color(.systemGray5), in: Capsule())
            .buttonStyle(.plain)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .onAppear {
            // Any missing-icon row (delisted or not) resolves its own
            // artwork when it becomes visible, instead of waiting for a
            // detail-page visit or the capped background backfill.
            if (purchased.artworkUrl ?? "").isEmpty {
                store.requestPurchasedArtwork(id: purchased.id)
            }
        }

        if selecting {
            Button {
                if selectedIds.contains(purchased.id) { selectedIds.remove(purchased.id) }
                else { selectedIds.insert(purchased.id) }
            } label: { content }.buttonStyle(.plain)
        } else {
            NavigationLink {
                LazyView(AppDetailView(purchasedApp: purchased, initialPlatform: targetPlatform))
            } label: { content }.buttonStyle(.plain)
        }
    }

    private var signedOutPlaceholder: some View {
        ScrollableCenteredPlaceholder {
            VStack(spacing: 16) {
                PlaceholderHeroIcon(systemName: "person.crop.circle.badge.checkmark")
                Text(L10n.tr("library.signed_out_title")).font(.headline)
                Text(L10n.tr("library.signed_out_subtitle"))
                    .font(.subheadline).foregroundColor(.secondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
                Button(L10n.tr("library.go_to_account_button")) { store.selectedTab = .account }
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
            }.padding(.vertical, 20)
        }
    }
}
