import SwiftUI
import UIKit

struct AppDetailView: View {
    @EnvironmentObject private var store: AppStoreModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let baseApp: FfiApp
    private let isPurchasedLibraryItem: Bool
    private let ownedPlatforms: [FfiPlatform]
    private let purchasedDateText: String?

    @State private var targetPlatform: FfiPlatform
    @State private var versionList: FfiVersionList?
    @State private var resolvedMetadata: [String: FfiVersionMetadata] = [:]
    @State private var inspectingIds: Set<String> = []
    @State private var isLoadingVersions: Bool = false
    @State private var versionRequestSeq: UInt64 = 0
    @State private var isClaimingLicense: Bool = false
    @State private var versionError: String?
    @State private var showFullDescription: Bool = false
    @State private var resolvedArtworkUrl: String?
    @State private var fullVersionList: Bool = true
    @State private var versionDateRange: Int = 0
    @State private var manualVersionId: String = ""
    @State private var showManualVersion: Bool = false
    @State private var showShareSheet: Bool = false
    @StateObject private var headerObserver = DetailHeaderScrollObserver()

    init(app: FfiApp) {
        self.baseApp = app
        self.isPurchasedLibraryItem = false
        self.ownedPlatforms = []
        self.purchasedDateText = nil
        self._targetPlatform = State(initialValue: app.platform)
    }

    init(purchasedApp: FfiPurchasedApp, initialPlatform: FfiPlatform) {
        self.baseApp = purchasedApp.toFfiApp(platform: initialPlatform)
        self.isPurchasedLibraryItem = true
        self.ownedPlatforms = purchasedApp.platforms
        self.purchasedDateText = purchasedApp.purchaseDate.map { String($0.prefix(10)) }
        self._targetPlatform = State(initialValue: initialPlatform)
    }

    #if DEBUG
    init(
        fixtureApp: FfiApp,
        versionList: FfiVersionList?,
        resolvedMetadata: [String: FfiVersionMetadata]
    ) {
        self.baseApp = fixtureApp
        self.isPurchasedLibraryItem = false
        self.ownedPlatforms = []
        self.purchasedDateText = nil
        self._targetPlatform = State(initialValue: fixtureApp.platform)
        self._versionList = State(initialValue: versionList)
        self._resolvedMetadata = State(initialValue: resolvedMetadata)
    }

    init(
        fixturePurchasedApp: FfiPurchasedApp,
        initialPlatform: FfiPlatform,
        versionList: FfiVersionList?,
        resolvedMetadata: [String: FfiVersionMetadata]
    ) {
        self.baseApp = fixturePurchasedApp.toFfiApp(platform: initialPlatform)
        self.isPurchasedLibraryItem = true
        self.ownedPlatforms = fixturePurchasedApp.platforms
        self.purchasedDateText = fixturePurchasedApp.purchaseDate.map { String($0.prefix(10)) }
        self._targetPlatform = State(initialValue: initialPlatform)
        self._versionList = State(initialValue: versionList)
        self._resolvedMetadata = State(initialValue: resolvedMetadata)
    }
    #endif

    private var app: FfiApp {
        var current = baseApp
        current.platform = targetPlatform
        return current
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                headerCard
                versionHistorySection
                manualVersionCard
                productIdCard
                if let notes = app.releaseNotes, !notes.isEmpty {
                    textSection(title: L10n.tr("detail.release_notes"), content: notes, alwaysExpanded: true)
                }
                if let desc = app.description, !desc.isEmpty {
                    textSection(title: L10n.tr("detail.description"), content: desc, alwaysExpanded: showFullDescription)
                    if !showFullDescription && desc.count > 220 {
                        Button(L10n.tr("detail.expand_description")) { showFullDescription = true }
                            .font(.footnote)
                    }
                }
                reviewsCard
                priceCard
                infoCard
            }
            .padding(16)
            .readableContentWidth(maxWidth: 760)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // App Store shows the small icon in the bar once the header is gone.
            ToolbarItem(placement: .principal) {
                DetailToolbarPrincipalIcon(
                    observer: headerObserver,
                    urlString: resolvedArtworkUrl ?? app.artworkUrl)
            }
        }
        .onChange(of: store.account?.id) { _ in resetVersionState() }
        .sheet(isPresented: $showShareSheet) {
            ActivityShareSheet(items: ["https://apps.apple.com/app/id\(app.id)"])
        }
        .task {
            if (app.artworkUrl ?? "").isEmpty {
                resolvedArtworkUrl = await store.resolvePurchasedArtwork(id: app.id)
            }
            if versionList == nil && store.account != nil { fetchVersions() }
        }
    }

    private func whiteCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private func sectionTitle(_ key: String) -> some View {
        Text(L10n.tr(key)).font(.title3.weight(.bold))
    }

    private var manualVersionCard: some View {
        whiteCard {
            VStack(alignment: .leading, spacing: 12) {
                Button { withAnimation { showManualVersion.toggle() } } label: {
                    HStack {
                        Text(L10n.tr("detail.manual_version_id")).foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundColor(.secondary)
                            .rotationEffect(.degrees(showManualVersion ? 90 : 0))
                    }
                }.buttonStyle(.plain)
                if showManualVersion {
                    HStack(spacing: 10) {
                        TextField(L10n.tr("detail.manual_version_placeholder"), text: $manualVersionId)
                            .keyboardType(.numberPad)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(Color(.systemGray5), in: Capsule())
                        Button(L10n.tr("detail.versions.download_button")) {
                            let vid = manualVersionId.trimmingCharacters(in: .whitespaces)
                            guard !vid.isEmpty else { return }
                            store.startDownload(app: app, externalVersionId: vid, versionLabel: vid)
                        }
                        .font(.subheadline.weight(.semibold)).foregroundColor(.primary)
                        .padding(.horizontal, 20).padding(.vertical, 10)
                        .background(Color(.systemGray5), in: Capsule())
                        .disabled(manualVersionId.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
        }
    }

    private var productIdCard: some View {
        whiteCard {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Label(L10n.tr("detail.product_id"), systemImage: "cart")
                    Text("\(L10n.tr("detail.region")) \(store.account?.countryCode ?? store.selectedCountry)")
                        .font(.subheadline).foregroundColor(.secondary)
                }
                Spacer()
                Button(L10n.tr("detail.get")) {
                    if !isPurchasedLibraryItem && app.price <= 0 { claimFreeLicense() }
                    else { store.startDownload(app: app, externalVersionId: nil, versionLabel: app.version) }
                }.foregroundColor(.primary)
            }
        }
    }

    private var reviewsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("detail.reviews")
            whiteCard {
                VStack(alignment: .leading, spacing: 14) {
                    Text(L10n.tr("detail.reviews.empty")).foregroundColor(.secondary)
                    Divider()
                    NavigationLink {
                        AppReviewsView(appId: UInt64(app.id),
                                       country: store.account?.countryCode ?? store.selectedCountry)
                    } label: {
                        HStack {
                            Label(L10n.tr("detail.reviews.all"), systemImage: "text.bubble")
                            Spacer()
                            Image(systemName: "chevron.right").foregroundColor(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var priceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("detail.price")
            whiteCard {
                VStack(alignment: .leading, spacing: 14) {
                    Text(L10n.tr("detail.price.hint")).foregroundColor(.secondary)
                    Divider()
                    NavigationLink {
                        RegionPricesView(appId: UInt64(app.id))
                    } label: {
                        HStack {
                            Label(L10n.tr("detail.price.compare"), systemImage: "globe")
                            Spacer()
                            Image(systemName: "chevron.right").foregroundColor(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var infoCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("detail.info")
            whiteCard {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(L10n.tr("detail.stat.price")); Spacer()
                        Text(Formatters.price(of: app)).foregroundColor(.secondary)
                    }
                    Divider()
                    HStack {
                        Text(L10n.tr("detail.store_region")); Spacer()
                        Text(store.account?.countryCode ?? store.selectedCountry)
                            .foregroundColor(.secondary)
                    }
                    Divider()
                    Link(destination: URL(string: "https://apps.apple.com/\((store.account?.countryCode ?? store.selectedCountry).lowercased())/app/id\(app.id)")!) {
                        HStack {
                            Label(L10n.tr("detail.open_in_app_store"), systemImage: "arrow.up.forward.square")
                                .foregroundColor(.primary)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                }
            }
        }
    }

    private var headerCard: some View {
        whiteCard {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 16) {
                    AppArtworkView(urlString: resolvedArtworkUrl ?? app.artworkUrl, size: 112)
                        .equatable()
                    VStack(alignment: .leading, spacing: 8) {
                        Text(app.name).font(.title2.weight(.bold))
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            UIPasteboard.general.string = String(app.id)
                            store.toast.show(L10n.tr("detail.copied_app_id"),
                                             systemImage: "doc.on.doc.fill")
                        } label: {
                            HStack(spacing: 4) {
                                Text(verbatim: "\(app.version.map { "v\($0)" } ?? L10n.tr("detail.version_pending")) · ID \(String(app.id))")
                                    .lineLimit(1)
                                Image(systemName: "doc.on.doc").font(.caption)
                            }.font(.subheadline).foregroundColor(.secondary)
                        }.buttonStyle(.plain)
                        Spacer(minLength: 4)
                        HStack {
                            Button {
                                store.startDownload(app: app, externalVersionId: nil,
                                                    versionLabel: app.version)
                            } label: {
                                Text(L10n.tr("library.install"))
                                    .font(.body.weight(.semibold))
                                    .foregroundColor(Color(.systemBackground))
                                    .padding(.horizontal, 36).padding(.vertical, 11)
                                    .background(Color.primary, in: Capsule())
                            }.buttonStyle(.plain)
                            Spacer()
                            if #available(iOS 16.0, *) {
                                ShareLink(item: "https://apps.apple.com/app/id\(app.id)") {
                                    Image(systemName: "square.and.arrow.up").font(.title3)
                                        .foregroundColor(.primary)
                                }
                            } else {
                                Button {
                                    showShareSheet = true
                                } label: {
                                    Image(systemName: "square.and.arrow.up").font(.title3)
                                        .foregroundColor(.primary)
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
                .onScrolledUnderBar { headerObserver.scrolledAway = $0 }
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "person.crop.circle").foregroundColor(.secondary)
                    Text("\(L10n.tr("detail.using_account")) \(store.account?.email ?? "—")")
                        .font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                    Spacer()
                    Menu {
                        ForEach(FfiPlatform.allPlatforms, id: \.self) { plat in
                            Button {
                                guard targetPlatform != plat else { return }
                                targetPlatform = plat; resetVersionState(); fetchVersions()
                            } label: {
                                Label(plat.localizedTitle,
                                      systemImage: targetPlatform == plat ? "checkmark" : plat.systemImageName)
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.up.chevron.down").foregroundColor(.secondary)
                    }
                }
                Divider()
                HStack(spacing: 0) {
                    VStack(spacing: 6) {
                        Text(L10n.tr("detail.platform")).font(.subheadline).foregroundColor(.secondary)
                        Image(systemName: app.platform.systemImageName).font(.title3)
                        Text(app.platform.localizedTitle).foregroundColor(.secondary)
                    }.frame(maxWidth: .infinity)
                    Divider().frame(height: 64)
                    VStack(spacing: 6) {
                        Text(L10n.tr("detail.region")).font(.subheadline).foregroundColor(.secondary)
                        Text(store.account?.countryCode ?? store.selectedCountry)
                            .font(.title3.weight(.bold))
                        Text(L10n.tr("detail.store")).foregroundColor(.secondary)
                    }.frame(maxWidth: .infinity)
                }
                if !app.platform.supportsLocalIosInstall {
                    Text(L10n.fmt("detail.export_only_notice",
                                  Formatters.packageBadgeLabel(
                                    platform: app.platform,
                                    format: app.platform == .macos ? .pkg : .ipa),
                                  app.platform.localizedTitle))
                        .font(.caption).foregroundColor(.secondary)
                }
                if !isPurchasedLibraryItem && app.price <= 0 {
                    Button { claimFreeLicense() } label: {
                        HStack(spacing: 6) {
                            if isClaimingLicense { ProgressView() }
                            else { Image(systemName: "checkmark.seal") }
                            Text(L10n.tr("detail.action.claim_free_license"))
                        }.frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
                    .disabled(isClaimingLicense)
                }
            }
        }
    }

    private var versionHistorySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionTitle("detail.versions.title")
                Spacer()
                Button {
                    if versionList == nil || fullVersionList { fetchVersions() }
                } label: {
                    if isLoadingVersions { ProgressView() }
                    else { Text(L10n.tr("common.refresh")).foregroundColor(.primary) }
                }.disabled(isLoadingVersions)
            }
            whiteCard {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(L10n.tr("detail.versions.full_list"))
                        Spacer()
                        Toggle("", isOn: $fullVersionList).labelsHidden()
                            .tint(.green)
                            .onChange(of: fullVersionList) { if $0 && versionList == nil { fetchVersions() } }
                    }.padding(.vertical, 6)
                    Divider().padding(.vertical, 8)
                    Menu {
                        ForEach(Array([L10n.tr("library.filter.all"), L10n.tr("detail.versions.range_1y"),
                                       L10n.tr("detail.versions.range_3y")].enumerated()), id: \.offset) { idx, t in
                            Button(t) { versionDateRange = idx }
                        }
                    } label: {
                        HStack {
                            Text(L10n.tr("detail.versions.date_filter")).foregroundColor(.primary)
                            Spacer()
                            Text([L10n.tr("library.filter.all"), L10n.tr("detail.versions.range_1y"),
                                  L10n.tr("detail.versions.range_3y")][versionDateRange])
                                .foregroundColor(.secondary)
                            Image(systemName: "chevron.right").foregroundColor(.secondary)
                        }
                    }
                    if let err = versionError {
                        Text(err).font(.caption).foregroundColor(.red).padding(.top, 10)
                    }
                    if let list = versionList {
                        let entries = filteredVersions(list.versions)
                        if entries.isEmpty {
                            Text(L10n.tr("detail.versions.empty"))
                                .font(.subheadline).foregroundColor(.secondary).padding(.top, 14)
                        } else {
                            ForEach(entries, id: \.externalVersionId) { entry in
                                Divider().padding(.vertical, 10)
                                versionRow(entry)
                            }
                        }
                    } else if isLoadingVersions {
                        HStack { ProgressView(); Text(L10n.tr("library.loading_title")) }
                            .padding(.top, 14)
                    } else {
                        Text(L10n.tr("detail.versions.login_hint"))
                            .font(.caption).foregroundColor(.secondary).padding(.top, 14)
                    }
                }
            }
        }
    }

    private func filteredVersions(_ versions: [FfiVersionEntry]) -> [FfiVersionEntry] {
        var out = fullVersionList ? versions : Array(versions.prefix(1))
        if versionDateRange > 0 {
            let years = versionDateRange == 1 ? 1 : 3
            if let cutoff = Calendar.current.date(byAdding: .year, value: -years, to: Date()) {
                let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd"
                out = out.filter { entry in
                    guard let raw = resolvedMetadata[entry.externalVersionId]?.releaseDate,
                          let d = fmt.date(from: String(raw.prefix(10))) else { return true }
                    return d >= cutoff
                }
            }
        }
        return out
    }

    @ViewBuilder
    private func versionRow(_ entry: FfiVersionEntry) -> some View {
        let meta = resolvedMetadata[entry.externalVersionId]
        let isInspecting = inspectingIds.contains(entry.externalVersionId)
        let verString = meta?.bundleShortVersion ?? entry.displayVersion
        let downloaded = store.downloads.completedDownloads.first {
            $0.appId == app.id && $0.externalVersionId == entry.externalVersionId
        } ?? (entry.isLatest ? store.downloads.completedDownloads.first {
            $0.appId == app.id && ($0.version == verString || verString == nil)
        } : nil)
        HStack(alignment: .top, spacing: 14) {
            AppArtworkView(urlString: resolvedArtworkUrl ?? app.artworkUrl, size: 52).equatable()
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(verString.map { "\(L10n.tr("detail.version")) \($0)" }
                         ?? L10n.fmt("detail.versions.build_id", entry.externalVersionId))
                        .font(.body.weight(.semibold)).lineLimit(1)
                    if downloaded != nil {
                        Text(L10n.tr("detail.versions.downloaded_badge"))
                            .font(.caption.weight(.medium)).foregroundColor(.green)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.green.opacity(0.12), in: Capsule())
                            .overlay(Capsule().stroke(Color.green.opacity(0.35), lineWidth: 1))
                    } else if entry.isLatest {
                        Text(L10n.tr("detail.versions.latest_badge"))
                            .font(.caption.weight(.medium)).foregroundColor(.green)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.green.opacity(0.12), in: Capsule())
                    }
                }
                if let date = meta?.releaseDate {
                    Text("\(L10n.tr("detail.versions.package_date"))\(String(date.prefix(10)))"
                         + (downloaded.map { "  IPA · \(Formatters.bytes($0.fileSize))" } ?? ""))
                        .font(.subheadline).foregroundColor(.secondary)
                } else if let downloaded {
                    Text("IPA · \(Formatters.bytes(downloaded.fileSize))")
                        .font(.subheadline).foregroundColor(.secondary)
                }
                Text("\(L10n.tr("detail.versions.version_id")) \(entry.externalVersionId)")
                    .font(.subheadline).foregroundColor(.secondary)
                if meta == nil {
                    Button {
                        inspectSingleVersion(entry.externalVersionId)
                    } label: {
                        if isInspecting { ProgressView().scaleEffect(0.75) }
                        else { Text(L10n.tr("detail.versions.resolve_button")).font(.caption) }
                    }.buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                    .disabled(isInspecting)
                }
            }
            Spacer(minLength: 8)
            Button(downloaded != nil ? L10n.tr("library.install")
                   : L10n.tr("detail.versions.download_button")) {
                let label = verString.map { "v\($0)" } ?? entry.externalVersionId
                store.startDownload(app: app,
                                    externalVersionId: entry.isLatest ? nil : entry.externalVersionId,
                                    versionLabel: label)
            }
            .font(.subheadline.weight(.semibold)).foregroundColor(.primary)
            .padding(.horizontal, 24).padding(.vertical, 10)
            .background(Color(.systemGray5), in: Capsule())
            .buttonStyle(.plain)
        }
    }

    private func textSection(title: String, content: String, alwaysExpanded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            Text(content)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .lineLimit(alwaysExpanded ? nil : 6)
        }
    }

    private func claimFreeLicense(allowTermsPrompt: Bool = true) {
        guard let core = store.core else { return }
        guard let activeAccount = store.account else {
            store.selectedTab = .account
            store.alertMessage = L10n.tr("detail.auth_required_for_license")
            return
        }
        let accountId = activeAccount.id
        isClaimingLicense = true
        Task {
            do {
                let currentApp = app
                try await core.purchaseLicense(appId: currentApp.id, platform: currentApp.platform)
                isClaimingLicense = false
                if store.account?.id == accountId {
                    store.insertPurchasedAppIfLoaded(app: currentApp)
                }
                store.alertMessage = L10n.fmt("detail.license_claimed_message", currentApp.name)
            } catch FfiError.TermsAcceptanceRequired {
                isClaimingLicense = false
                if allowTermsPrompt {
                    let presented = store.requestTermsAcceptance(
                        accountId: accountId,
                        onAccepted: {
                            if store.account?.id == accountId {
                                claimFreeLicense(allowTermsPrompt: false)
                            }
                        }
                    )
                    if !presented {
                        store.alertMessage = L10n.tr("error.terms_acceptance_required")
                    }
                } else {
                    store.alertMessage = L10n.tr("terms.error.still_required")
                }
            } catch {
                isClaimingLicense = false
                store.alertMessage = Formatters.friendlyError(error)
            }
        }
    }

    private func resetVersionState() {
        versionRequestSeq &+= 1
        isLoadingVersions = false
        versionList = nil
        resolvedMetadata = [:]
        inspectingIds = []
        versionError = nil
    }

    private func fetchVersions(allowTermsPrompt: Bool = true) {
        guard let core = store.core else { return }
        guard let activeAccount = store.account else {
            store.selectedTab = .account
            store.alertMessage = L10n.tr("detail.auth_required_for_versions")
            return
        }
        let accountId = activeAccount.id
        let seq = versionRequestSeq
        let currentApp = app
        let shouldAutoPurchase = !isPurchasedLibraryItem && currentApp.price <= 0
        isLoadingVersions = true
        versionError = nil

        Task {
            do {
                let out = try await core.listVersions(
                    appId: currentApp.id,
                    platform: currentApp.platform,
                    autoPurchase: shouldAutoPurchase
                )
                guard seq == versionRequestSeq else { return }
                versionList = out
                isLoadingVersions = false
                if shouldAutoPurchase && store.account?.id == accountId {
                    store.insertPurchasedAppIfLoaded(app: currentApp)
                }
            } catch FfiError.TermsAcceptanceRequired {
                guard seq == versionRequestSeq else { return }
                isLoadingVersions = false
                if allowTermsPrompt {
                    versionError = L10n.tr("error.terms_acceptance_required")
                    store.requestTermsAcceptance(
                        accountId: accountId,
                        onAccepted: {
                            if seq == versionRequestSeq && store.account?.id == accountId {
                                fetchVersions(allowTermsPrompt: false)
                            }
                        },
                        onFailed: { err in
                            if seq == versionRequestSeq {
                                versionError = L10n.fmt(
                                    "terms.error.accept_failed",
                                    Formatters.friendlyError(err)
                                )
                            }
                        }
                    )
                } else {
                    versionError = L10n.tr("terms.error.still_required")
                }
            } catch {
                guard seq == versionRequestSeq else { return }
                versionError = Formatters.friendlyError(error)
                isLoadingVersions = false
            }
        }
    }

    private func inspectSingleVersion(_ externalId: String, allowTermsPrompt: Bool = true) {
        guard let core = store.core, !inspectingIds.contains(externalId) else { return }
        guard let activeAccount = store.account else {
            store.selectedTab = .account
            store.alertMessage = L10n.tr("detail.auth_required_for_versions")
            return
        }
        let accountId = activeAccount.id
        let seq = versionRequestSeq
        let currentApp = app
        inspectingIds.insert(externalId)

        Task {
            do {
                let meta = try await core.getVersionMetadata(
                    appId: currentApp.id,
                    externalVersionId: externalId,
                    platform: currentApp.platform
                )
                guard seq == versionRequestSeq else { return }
                resolvedMetadata[externalId] = meta
                inspectingIds.remove(externalId)
            } catch FfiError.TermsAcceptanceRequired {
                guard seq == versionRequestSeq else { return }
                inspectingIds.remove(externalId)
                if allowTermsPrompt {
                    let presented = store.requestTermsAcceptance(
                        accountId: accountId,
                        onAccepted: {
                            if seq == versionRequestSeq && store.account?.id == accountId {
                                inspectSingleVersion(externalId, allowTermsPrompt: false)
                            }
                        }
                    )
                    if !presented {
                        store.alertMessage = L10n.tr("error.terms_acceptance_required")
                    }
                } else {
                    store.alertMessage = L10n.tr("terms.error.still_required")
                }
            } catch {
                guard seq == versionRequestSeq else { return }
                inspectingIds.remove(externalId)
                store.alertMessage = L10n.fmt("detail.versions.resolve_failed", externalId, Formatters.friendlyError(error))
            }
        }
    }
}


// MARK: - Reviews / region prices (pushed from the detail cards)

private struct AppReviewItem: Identifiable {
    let id: String
    let rating: Int
    let title: String
    let body: String
    let author: String
    let version: String
}

/// All reviews for one storefront, newest first, with a rating filter and a
/// region switcher. An empty storefront still opens and shows the empty state.
private struct AppReviewsView: View {
    let appId: UInt64
    @State private var country: String
    @State private var reviews: [AppReviewItem] = []
    @State private var rating = 0
    @State private var page = 0
    @State private var finished = false
    @State private var loading = false
    @State private var failed = false

    init(appId: UInt64, country: String) {
        self.appId = appId
        self._country = State(initialValue: country.uppercased())
    }

    private static let regions = ["US", "CN", "HK", "TW", "JP", "KR", "GB", "SG", "TR", "NG"]

    var body: some View {
        let shown = rating == 0 ? reviews : reviews.filter { $0.rating == rating }
        List {
            Section {
                Picker("", selection: $rating) {
                    Text(L10n.tr("library.filter.all")).tag(0)
                    ForEach((1...5).reversed(), id: \.self) { Text(verbatim: "\($0) ★").tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }
            if failed && reviews.isEmpty {
                Section {
                    Button(L10n.tr("common.refresh")) { Task { await loadMore() } }
                }
            }
            ForEach(shown) { review in
                Section {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 2) {
                            ForEach(1...5, id: \.self) { star in
                                Image(systemName: star <= review.rating ? "star.fill" : "star")
                                    .font(.caption2).foregroundColor(.orange)
                            }
                            Spacer(minLength: 8)
                            Text(verbatim: review.author)
                                .font(.caption).foregroundColor(.secondary).lineLimit(1)
                        }
                        if !review.title.isEmpty {
                            Text(verbatim: review.title).font(.subheadline.weight(.semibold))
                        }
                        Text(verbatim: review.body).font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                        if !review.version.isEmpty {
                            Text(verbatim: "v\(review.version)")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .textSelection(.enabled)
                }
            }
            if !finished {
                Section {
                    Button { Task { await loadMore() } } label: {
                        HStack { Spacer(); if loading { ProgressView() } else { Text(L10n.tr("detail.reviews.all")) }; Spacer() }
                    }
                    .disabled(loading)
                    .onAppear { if reviews.isEmpty { Task { await loadMore() } } }
                }
            } else if reviews.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "text.bubble").font(.largeTitle).foregroundColor(.secondary)
                        Text(L10n.tr("detail.reviews.empty")).foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
                }
            }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(L10n.tr("detail.reviews"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    ForEach(Self.regions, id: \.self) { code in
                        Button { switchTo(code) } label: {
                            if code == country {
                                Label("\(RegionNames.flag(code)) \(RegionNames.name(code))",
                                      systemImage: "checkmark")
                            } else {
                                Text(verbatim: "\(RegionNames.flag(code)) \(RegionNames.name(code))")
                            }
                        }
                    }
                } label: {
                    Text(verbatim: RegionNames.flag(country)).font(.title3)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
    }

    private func switchTo(_ code: String) {
        guard code != country else { return }
        country = code; reviews = []; page = 0; finished = false; failed = false
        Task { await loadMore() }
    }

    private func loadMore() async {
        guard !loading, !finished else { return }
        loading = true
        defer { loading = false }
        let next = page + 1
        let requested = country
        let urlString = "https://itunes.apple.com/\(requested.lowercased())/rss/customerreviews/page=\(next)/id=\(appId)/sortby=mostrecent/json"
        guard let url = URL(string: urlString),
              let (data, _) = try? await URLSession.shared.data(from: url),
              requested == country else {
            if requested == country { failed = true }
            return
        }
        let batch = Self.parse(data)
        let known = Set(reviews.map(\.id))
        reviews += batch.filter { !known.contains($0.id) }
        page = next
        finished = batch.isEmpty || next >= 10
        failed = false
    }

    private static func parse(_ data: Data) -> [AppReviewItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feed = root["feed"] as? [String: Any] else { return [] }
        var entries = feed["entry"] as? [[String: Any]] ?? []
        if entries.isEmpty, let single = feed["entry"] as? [String: Any] { entries = [single] }
        func label(_ entry: [String: Any], _ key: String) -> String {
            (entry[key] as? [String: Any])?["label"] as? String ?? ""
        }
        return entries.compactMap { entry in
            let rating = Int(label(entry, "im:rating")) ?? 0
            guard rating > 0 else { return nil }  // first entry is app metadata
            let author = ((entry["author"] as? [String: Any])?["name"] as? [String: Any])?["label"] as? String ?? ""
            return AppReviewItem(
                id: label(entry, "id"),
                rating: rating,
                title: label(entry, "title"),
                body: label(entry, "content"),
                author: author,
                version: label(entry, "im:version"))
        }
    }
}

private enum RegionNames {
    static func flag(_ code: String) -> String {
        code.uppercased().unicodeScalars.compactMap {
            UnicodeScalar(127397 + $0.value).map(String.init)
        }.joined()
    }

    static func name(_ code: String) -> String {
        Locale(identifier: "zh-Hans").localizedString(forRegionCode: code.uppercased()) ?? code.uppercased()
    }
}

private struct RegionPriceItem: Identifiable {
    let country: String
    let priceText: String?  // nil = not listed in that storefront
    var id: String { country }
}

/// The app's price across storefronts; unlisted regions say so instead of
/// hiding, matching the reference page.
private struct RegionPricesView: View {
    let appId: UInt64
    @State private var items: [RegionPriceItem] = []
    @State private var loading = true

    private static let regions = ["CN", "HK", "TW", "US", "JP", "KR", "GB", "SG", "TR", "NG"]

    var body: some View {
        List {
            Section {
                if loading && items.isEmpty {
                    HStack(spacing: 10) { ProgressView(); Text(L10n.tr("library.loading_title")) }
                }
                ForEach(items) { item in
                    HStack(spacing: 14) {
                        Text(verbatim: RegionNames.flag(item.country)).font(.title3)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: RegionNames.name(item.country))
                            Text(verbatim: item.priceText ?? L10n.tr("detail.price.not_listed"))
                                .font(.subheadline).foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(L10n.tr("detail.price.title"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        let id = appId
        let results = await withTaskGroup(of: RegionPriceItem.self) { group in
            for code in Self.regions {
                group.addTask { await Self.lookup(appId: id, country: code) }
            }
            var out: [RegionPriceItem] = []
            for await item in group { out.append(item) }
            return out
        }
        let order = Dictionary(uniqueKeysWithValues: Self.regions.enumerated().map { ($1, $0) })
        items = results.sorted { (order[$0.country] ?? 99) < (order[$1.country] ?? 99) }
    }

    private static func lookup(appId: UInt64, country: String) async -> RegionPriceItem {
        guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(appId)&country=\(country)"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (root["results"] as? [[String: Any]])?.first else {
            return RegionPriceItem(country: country, priceText: nil)
        }
        let formatted = first["formattedPrice"] as? String
        return RegionPriceItem(country: country, priceText: formatted)
    }
}

@MainActor
private final class DetailHeaderScrollObserver: ObservableObject {
    @Published var scrolledAway = false
}

private struct DetailToolbarPrincipalIcon: View {
    @ObservedObject var observer: DetailHeaderScrollObserver
    let urlString: String?

    var body: some View {
        AppArtworkView(urlString: urlString, size: 30)
            .opacity(observer.scrolledAway ? 1 : 0)
            .animation(.easeInOut(duration: 0.18), value: observer.scrolledAway)
            .accessibilityHidden(true)
    }
}

private struct ScrolledUnderBarModifier: ViewModifier {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let action: (Bool) -> Void

    func body(content: Content) -> some View {
        let threshold: CGFloat = verticalSizeClass == .compact ? 52 : 104
        content.background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { action(proxy.frame(in: .global).maxY < threshold) }
                    .onChange(of: proxy.frame(in: .global).maxY < threshold) { action($0) }
            }
            .allowsHitTesting(false)
        )
    }
}

private extension View {
    /// Reports whether this view has scrolled up under the navigation bar.
    func onScrolledUnderBar(_ action: @escaping (Bool) -> Void) -> some View {
        modifier(ScrolledUnderBarModifier(action: action))
    }
}
