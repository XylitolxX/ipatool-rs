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
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var filterQuery: String = ""
    @State private var selectedPlatformFilter: FfiPlatform?
    @State private var showCommerceErrorDetails: Bool = false

    // Apple's DAAP purchase-history `aeSS` device mask never tags tvOS separately, so filtering
    // by `.appletv` here would always match 0 items (tvOS builds are chosen in AppDetailView).
    private static let filterablePlatforms: [FfiPlatform] = [
        .iphone, .ipad, .macos, .visionos,
    ]

    private func computeFilteredApps() -> [FfiPurchasedApp] {
        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let allApps = store.purchasedApps
        if trimmed.isEmpty && selectedPlatformFilter == nil {
            return allApps
        }
        let queryIsNumeric = !trimmed.isEmpty && trimmed.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
        return allApps.filter { app in
            if let plat = selectedPlatformFilter, !app.platforms.contains(plat) {
                return false
            }
            guard !trimmed.isEmpty else { return true }
            if app.name.localizedCaseInsensitiveContains(trimmed)
                || app.bundleId.localizedCaseInsensitiveContains(trimmed)
            {
                return true
            }
            return queryIsNumeric && String(app.id).contains(trimmed)
        }
    }

    var body: some View {
        AdaptiveNavigationContainer {
            Group {
                if store.account == nil {
                    signedOutPlaceholder
                } else {
                    libraryContent
                }
            }
            .navigationTitle(L10n.tr("library.nav_title"))
            .searchable(
                text: $filterQuery,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: L10n.tr("library.search_prompt")
            )
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if store.account != nil {
                        Button {
                            store.loadPurchasedApps(forceRefresh: true)
                        } label: {
                            if store.isLoadingPurchases {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .disabled(store.isLoadingPurchases)
                        .accessibilityLabel(L10n.tr("common.refresh"))
                    }
                }
            }
            .onAppear {
                maybeAutoLoadPurchases()
            }
            .onChange(of: store.selectedTab) { newTab in
                if newTab == .library {
                    maybeAutoLoadPurchases()
                }
            }
            .onChange(of: store.account?.id) { _ in
                showCommerceErrorDetails = false
                if store.selectedTab == .library {
                    maybeAutoLoadPurchases()
                }
            }
        }
    }

    private func maybeAutoLoadPurchases() {
        guard store.account != nil else { return }
        store.loadPurchasedApps(forceRefresh: false)
    }

    /// Small diagnostics line under the count header: how many entries came from the
    /// DAAP purchase list vs the Commerce full history, plus an expandable warning
    /// when the full-history leg failed. Hidden until a load has produced diagnostics.
    @ViewBuilder
    private func purchasesDiagnosticsView(
        alignment: HorizontalAlignment = .leading
    ) -> some View {
        if let diagnostics = store.purchasesDiagnostics {
            VStack(alignment: alignment, spacing: 4) {
                Text(
                    L10n.fmt(
                        "library.diagnostics.summary",
                        diagnostics.daapCount,
                        diagnostics.commerceCount
                    )
                )
                .font(.caption2)
                .foregroundColor(.secondary)

                if let commerceError = diagnostics.commerceError,
                   !commerceError.isEmpty
                {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showCommerceErrorDetails.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text(L10n.tr("library.diagnostics.commerce_failed"))
                                .multilineTextAlignment(
                                    alignment == .center ? .center : .leading
                                )
                            Image(
                                systemName: showCommerceErrorDetails
                                    ? "chevron.up"
                                    : "chevron.down"
                            )
                            .font(.caption2.weight(.semibold))
                        }
                        .font(.caption2)
                        .foregroundColor(.orange)
                    }
                    .buttonStyle(.plain)

                    if showCommerceErrorDetails {
                        Text(commerceError)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(
                                alignment == .center ? .center : .leading
                            )
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)

                        Button {
                            UIPasteboard.general.string = commerceError
                            store.toast.show(
                                L10n.tr("library.diagnostics.error_copied"),
                                systemImage: "doc.on.doc"
                            )
                        } label: {
                            Label(
                                L10n.tr("library.diagnostics.copy_error"),
                                systemImage: "doc.on.doc"
                            )
                            .font(.caption2)
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(.accentColor)
                    }
                }
            }
            .frame(
                maxWidth: .infinity,
                alignment: alignment == .center ? .center : .leading
            )
        }
    }

    private var platformFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                AdaptiveFilterPill(
                    title: L10n.tr("library.filter.all"),
                    systemImage: "square.grid.2x2",
                    isSelected: selectedPlatformFilter == nil
                ) {
                    selectedPlatformFilter = nil
                }

                ForEach(Self.filterablePlatforms, id: \.self) { platform in
                    AdaptiveFilterPill(
                        title: platform.localizedTitle,
                        systemImage: platform.systemImageName,
                        isSelected: selectedPlatformFilter == platform
                    ) {
                        selectedPlatformFilter = (selectedPlatformFilter == platform) ? nil : platform
                    }
                }
            }
            .padding(.leading, horizontalSizeClass == .regular ? 20 : 16)
            .padding(.trailing, horizontalSizeClass == .regular ? 20 : 28)
            .padding(.vertical, 8)
        }
        .horizontalTrailingFade(width: horizontalSizeClass == .regular ? 0 : 24)
    }

    @ViewBuilder
    private var libraryContent: some View {
        if store.isLoadingPurchases && store.purchasedApps.isEmpty {
            placeholderWithFilterBar {
                VStack(spacing: 14) {
                    ProgressView()
                        .scaleEffect(1.2)
                    Text(L10n.tr("library.loading_title"))
                        .font(.subheadline.weight(.medium))
                        .multilineTextAlignment(.center)
                    Text(L10n.tr("library.loading_subtitle"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .padding(.vertical, 20)
            }
        } else if let err = store.purchasesError, store.purchasedApps.isEmpty {
            placeholderWithFilterBar {
                VStack(spacing: 14) {
                    PlaceholderHeroIcon(systemName: "exclamationmark.triangle", color: .orange)
                    Text(L10n.tr("library.failed_title"))
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    Text(err)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button(L10n.tr("common.retry")) {
                        store.loadPurchasedApps(forceRefresh: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                }
                .padding(.vertical, 20)
            }
        } else if store.purchasedApps.isEmpty {
            placeholderWithFilterBar {
                VStack(spacing: 14) {
                    PlaceholderHeroIcon(systemName: "books.vertical")
                    Text(L10n.tr("library.empty_title"))
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    Text(L10n.tr("library.empty_subtitle"))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    // Also surface diagnostics when both sources came back empty,
                    // otherwise a failed full-history pull would be invisible here.
                    purchasesDiagnosticsView(alignment: .center)
                        .padding(.horizontal, 32)
                    Button(L10n.tr("common.refresh")) {
                        store.loadPurchasedApps(forceRefresh: true)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                }
                .padding(.vertical, 20)
            }
        } else {
            let matchingApps = computeFilteredApps()
            if matchingApps.isEmpty {
                placeholderWithFilterBar {
                    VStack(spacing: 12) {
                        PlaceholderHeroIcon(systemName: "line.3.horizontal.decrease.circle")
                        Text(L10n.tr("library.no_filter_matches_title"))
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        Text(L10n.tr("library.no_filter_matches_subtitle"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .padding(.vertical, 20)
                }
            } else {
                libraryMatchesList(matchingApps)
            }
        }
    }

    @ViewBuilder
    private func placeholderWithFilterBar<Content: View>(
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        ScrollableCenteredPlaceholder(alignment: .top, minHeight: 220) {
            platformFilterBar
        } content: {
            content()
        }
    }

    @ViewBuilder
    private func libraryMatchesList(_ matchingApps: [FfiPurchasedApp]) -> some View {
        let countTitle = L10n.fmt(
            "library.count_header",
            matchingApps.count,
            store.purchasedApps.count
        )
        let rows = ForEach(matchingApps, id: \.id) { purchased in
            let targetPlatform = selectedPlatformFilter ?? purchased.defaultPlatform
            NavigationLink {
                LazyView(
                    AppDetailView(
                        purchasedApp: purchased,
                        initialPlatform: targetPlatform
                    )
                )
            } label: {
                PurchasedAppRow(
                    app: purchased,
                    targetPlatform: targetPlatform,
                    store: store
                )
                .equatable()
            }
        }

        if horizontalSizeClass == .regular {
            List {
                Section {
                    rows
                } header: {
                    VStack(alignment: .leading, spacing: 8) {
                        platformFilterBar
                            .padding(.horizontal, -20)
                        Text(countTitle)
                            .font(.footnote.weight(.medium))
                            .foregroundColor(.secondary)
                        purchasesDiagnosticsView()
                    }
                    .textCase(nil)
                    .padding(.bottom, 4)
                }
            }
            .listStyle(.insetGrouped)
            .refreshable {
                await store.reloadPurchasedAppsAsync()
            }
        } else {
            List {
                VStack(alignment: .leading, spacing: 2) {
                    platformFilterBar
                    Text(countTitle)
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 4)
                    purchasesDiagnosticsView()
                        .padding(.horizontal, 16)
                        .padding(.bottom, 4)
                }
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)

                rows
            }
            .listStyle(.plain)
            .refreshable {
                await store.reloadPurchasedAppsAsync()
            }
        }
    }

    private var signedOutPlaceholder: some View {
        ScrollableCenteredPlaceholder {
            VStack(spacing: 16) {
                PlaceholderHeroIcon(systemName: "person.crop.circle.badge.checkmark")
                Text(L10n.tr("library.signed_out_title"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(L10n.tr("library.signed_out_subtitle"))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Button(L10n.tr("library.go_to_account_button")) {
                    store.selectedTab = .account
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
            }
            .padding(.vertical, 20)
        }
    }
}

private struct PurchasedAppRow: View, Equatable {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let app: FfiPurchasedApp
    let targetPlatform: FfiPlatform
    /// Plain reference (not `@ObservedObject`) so rows stay `Equatable` without Combine subscriptions.
    let store: AppStoreModel

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.app == rhs.app
            && lhs.targetPlatform == rhs.targetPlatform
            && lhs.store === rhs.store
    }

    private var metadataSummary: String {
        var parts: [String] = []
        if let ver = app.version, !ver.isEmpty {
            parts.append("v\(ver)")
        }
        if let rawDate = app.purchaseDate, !rawDate.isEmpty {
            parts.append(String(rawDate.prefix(10)))
        }
        if parts.isEmpty {
            parts.append("\(L10n.tr("detail.stat.app_id")) \(String(app.id))")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            accessibilityLayout
                .padding(.vertical, 6)
        } else {
            standardLayout
                .padding(.vertical, 4)
        }
    }

    private var standardLayout: some View {
        HStack(spacing: 12) {
            AppArtworkView(urlString: app.artworkUrl, size: 56)
                .equatable()

            VStack(alignment: .leading, spacing: 4) {
                Text(app.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if !app.bundleId.isEmpty {
                    Text(app.bundleId)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                platformBadgesView

                Text(verbatim: metadataSummary)
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            AdaptiveRowDownloadButton(
                accessibilityLabel: L10n.fmt("search.row.download_accessibility", app.name)
            ) {
                store.startDownload(
                    app: app.toFfiApp(platform: targetPlatform),
                    externalVersionId: nil,
                    versionLabel: app.version
                )
            }
        }
    }

    private var accessibilityLayout: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                AppArtworkView(urlString: app.artworkUrl, size: 52)
                    .equatable()
                Spacer()
                AdaptiveRowDownloadButton(
                    accessibilityLabel: L10n.fmt("search.row.download_accessibility", app.name)
                ) {
                    store.startDownload(
                        app: app.toFfiApp(platform: targetPlatform),
                        externalVersionId: nil,
                        versionLabel: app.version
                    )
                }
            }

            Text(app.name)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)

            if !app.bundleId.isEmpty {
                Text(app.bundleId)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            platformBadgesView

            Text(verbatim: metadataSummary)
                .font(.subheadline.monospacedDigit())
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var platformBadgesView: some View {
        let platforms = app.platforms.isEmpty ? [targetPlatform] : app.platforms
        if #available(iOS 16.0, *) {
            WrappingFlowLayout(horizontalSpacing: 5, verticalSpacing: 4) {
                ForEach(platforms, id: \.self) { plat in
                    PlatformBadgePill(
                        platform: plat,
                        packageFormat: plat == .macos ? .pkg : .ipa
                    )
                    .equatable()
                }
            }
        } else if platforms.count > 2 {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    ForEach(Array(platforms.prefix(2)), id: \.self) { plat in
                        PlatformBadgePill(
                            platform: plat,
                            packageFormat: plat == .macos ? .pkg : .ipa
                        )
                        .equatable()
                    }
                }
                HStack(spacing: 5) {
                    ForEach(Array(platforms.dropFirst(2)), id: \.self) { plat in
                        PlatformBadgePill(
                            platform: plat,
                            packageFormat: plat == .macos ? .pkg : .ipa
                        )
                        .equatable()
                    }
                }
            }
        } else {
            HStack(spacing: 5) {
                ForEach(platforms, id: \.self) { plat in
                    PlatformBadgePill(
                        platform: plat,
                        packageFormat: plat == .macos ? .pkg : .ipa
                    )
                    .equatable()
                }
            }
        }
    }
}
