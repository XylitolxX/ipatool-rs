import SwiftUI

struct SearchTabView: View {
    @EnvironmentObject private var store: AppStoreModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var query: String = ""
    @State private var results: [FfiApp] = []
    @State private var isSearching: Bool = false
    @State private var errorMessage: String?
    @State private var hasSearched: Bool = false
    @State private var showStorefrontPicker: Bool = false
    @State private var searchTask: Task<Void, Never>?
    @State private var chartKind: ChartKind = .free
    @State private var chartApps: [ChartApp] = []
    @State private var chartGenreId: Int?
    // Session cache per kind/country/genre: switching back to a chart
    // already seen swaps instantly with a crossfade instead of blanking
    // to a skeleton and popping in again.
    @State private var chartCache: [String: [ChartApp]] = [:]
    @State private var displayedChartKey: String?
    @State private var homeAppeared = false
    @State private var rippleStart: Date?
    @AppStorage("search.recentTerms") private var recentTermsRaw: String = ""
    @State private var headerAvatar: UIImage?

    private var recentTerms: [String] {
        recentTermsRaw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    init() {}

    #if DEBUG
    init(
        fixtureQuery: String = "",
        fixtureResults: [FfiApp] = [],
        fixtureErrorMessage: String? = nil,
        fixtureHasSearched: Bool = false,
        fixtureShowStorefrontPicker: Bool = false
    ) {
        _query = State(initialValue: fixtureQuery)
        _results = State(initialValue: fixtureResults)
        _errorMessage = State(initialValue: fixtureErrorMessage)
        _hasSearched = State(initialValue: fixtureHasSearched)
        _showStorefrontPicker = State(initialValue: fixtureShowStorefrontPicker)
    }
    #endif

    var body: some View {
        AdaptiveNavigationContainer {
            VStack(spacing: 12) {
                headerRow
                searchField
                searchMainContent
            }
            .padding(.top, 8)
            // Full-bleed to the window edges (corners included): a
            // safe-area-only background leaves the launch sheet showing
            // at the corners during the opening transition.
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationBarHidden(true)
            .onAppear { reloadHeaderAvatar() }
            .onChange(of: store.account?.id) { _ in reloadHeaderAvatar() }
            .sheet(isPresented: $showStorefrontPicker) {
                StorefrontPickerSheet(
                    selectedCountry: $store.selectedCountry,
                    storefronts: store.storefronts
                )
            }
            .onChange(of: store.selectedCountry) { _ in
                loadCharts()
                if hasSearched && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    results = []
                    performSearch()
                } else {
                    searchTask?.cancel()
                    isSearching = false
                    errorMessage = nil
                    results = []
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center) {
            Text(L10n.tr("search.nav_title"))
                .font(.system(size: 34, weight: .bold))
                .foregroundColor(.primary)
            Spacer()
            Menu {
                if !store.accounts.isEmpty {
                    Section(L10n.tr("search.avatar.switch_account")) {
                        ForEach(store.accounts, id: \.id) { item in
                            Button {
                                store.switchAccount(id: item.id)
                            } label: {
                                Label(
                                    item.email,
                                    systemImage: item.id == store.account?.id
                                        ? "checkmark.circle.fill"
                                        : "person.crop.circle"
                                )
                            }
                        }
                    }
                }
                Button {
                    store.selectedTab = .account
                } label: {
                    Label(
                        L10n.tr("search.avatar.account_settings"),
                        systemImage: "person.crop.circle"
                    )
                }
            } label: {
                headerAvatarView
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("search.avatar.account_settings"))
        }
        .padding(.horizontal, 16)
        .frame(height: 42)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField(L10n.tr("search.prompt"), text: $query)
                .submitLabel(.search)
                .onSubmit { performSearch() }
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button {
                    query = ""
                    results = []
                    hasSearched = false
                    errorMessage = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(Color(UIColor.systemGray5), in: Capsule())
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var searchMainContent: some View {
        if isSearching {
            placeholderWithPlatformBar {
                VStack(spacing: 14) {
                    ProgressView()
                        .scaleEffect(1.2)
                    Text(
                        L10n.fmt(
                            "search.loading_platform",
                            store.selectedCountry,
                            store.selectedPlatform.localizedTitle
                        )
                    )
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                }
                .padding(.vertical, 20)
            }
        } else if let err = errorMessage {
            placeholderWithPlatformBar {
                VStack(spacing: 14) {
                    PlaceholderHeroIcon(systemName: "wifi.exclamationmark", color: .orange)
                    Text(L10n.tr("search.failed_title"))
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    Text(err)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button(L10n.tr("common.retry")) {
                        performSearch()
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                }
                .padding(.vertical, 20)
            }
        } else if results.isEmpty && !hasSearched {
            homeContent
        } else if results.isEmpty {
            placeholderWithPlatformBar {
                emptyPlaceholderContent
            }
        } else {
            searchResultsList
        }
    }

    @ViewBuilder
    private func placeholderWithPlatformBar<Content: View>(
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        ScrollableCenteredPlaceholder(alignment: .top, minHeight: 220) {
            platformSelectorBar
        } content: {
            content()
        }
    }

    @ViewBuilder
    private var searchResultsList: some View {
        let rows = ForEach(results, id: \.id) { app in
            NavigationLink {
                LazyView(AppDetailView(app: app))
            } label: {
                SearchAppRow(app: app, store: store)
                    .equatable()
            }
        }

        if horizontalSizeClass == .regular {
            List {
                Section {
                    rows
                } header: {
                    platformSelectorBar
                        .textCase(nil)
                        .listRowInsets(EdgeInsets(top: 0, leading: -20, bottom: 8, trailing: -20))
                }
            }
            .listStyle(.insetGrouped)
        } else {
            List {
                platformSelectorBar
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)

                rows
            }
            .listStyle(.plain)
        }
    }

    @ViewBuilder
    private var storefrontToolbarLabel: some View {
        let inner = HStack(spacing: 4) {
            if let flag = Formatters.renderableFlagEmoji(for: store.selectedCountry) {
                Text(flag)
            }
            Text(store.selectedCountry)
                .font(.subheadline.weight(.semibold))
            Image(systemName: "chevron.down")
                .font(.caption2)
        }
        .fixedSize()

        if #available(iOS 26.0, *) {
            // iOS 26 wraps navigation-bar toolbar items in a native Liquid Glass capsule.
            inner
        } else {
            inner
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.secondary.opacity(0.14))
                .clipShape(Capsule())
        }
    }

    private var platformSelectorBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(FfiPlatform.allPlatforms, id: \.self) { platform in
                    let isSelected = store.selectedPlatform == platform
                    AdaptiveFilterPill(
                        title: platform.localizedTitle,
                        systemImage: platform.systemImageName,
                        isSelected: isSelected
                    ) {
                        guard store.selectedPlatform != platform else { return }
                        store.selectedPlatform = platform
                        if hasSearched && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            performSearch()
                        }
                    }
                }
            }
            .padding(.leading, horizontalSizeClass == .regular ? 20 : 16)
            .padding(.trailing, horizontalSizeClass == .regular ? 20 : 28)
            .padding(.vertical, 8)
        }
        .horizontalTrailingFade(width: horizontalSizeClass == .regular ? 0 : 24)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.tr("search.platform_selector_accessibility"))
    }

    private var emptyPlaceholderContent: some View {
        VStack(spacing: 16) {
            PlaceholderHeroIcon(
                systemName: hasSearched ? "magnifyingglass.circle" : "sparkles.rectangle.stack"
            )
            Text(
                hasSearched
                    ? L10n.tr("search.empty.no_results_title")
                    : L10n.tr("search.empty.initial_title")
            )
            .font(.headline)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            Text(
                hasSearched
                    ? L10n.fmt(
                        "search.empty.no_results_subtitle",
                        "\(store.selectedPlatform.localizedTitle) · \(store.selectedCountry)"
                    )
                    : L10n.tr("search.empty.initial_subtitle")
            )
            .font(.subheadline)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 32)
        }
        .padding(.vertical, 20)
    }

    // MARK: - Home (reference layout)

    private var homeContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                selectorCapsules
                    .modifier(HomeEntrance(appeared: homeAppeared, delay: 0, reduceMotion: reduceMotion))

                if !recentTerms.isEmpty {
                    recentSearchesSection
                        .modifier(HomeEntrance(appeared: homeAppeared, delay: 0.08, reduceMotion: reduceMotion))
                }

                appStoreCard
                    .modifier(HomeEntrance(appeared: homeAppeared, delay: 0.16, reduceMotion: reduceMotion))

                // Always present, like the reference: while the chart
                // loads it holds its full height with skeleton rows, so
                // the card never pops in late and shoves the page, and
                // the real rows crossfade into the same geometry.
                chartCard
                    .modifier(HomeEntrance(appeared: homeAppeared, delay: 0.24, reduceMotion: reduceMotion))
            }
            .padding(.horizontal, 16)
            .padding(.top, 2)
            .padding(.bottom, 16)
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .overlay {
            // Concentric ripples expanding from the center of the
            // screen, like a calm water surface disturbed at one
            // point; purely decorative and removed once settled.
            if let rippleStart, !reduceMotion {
                CenterRipple(start: rippleStart)
            }
        }
        .onAppear {
            loadCharts()
            guard !homeAppeared else { return }
            // No bounce: content surfaces and settles while the
            // center ripples spread. Stays appeared afterwards so
            // tab switches never replay it.
            if !reduceMotion {
                rippleStart = Date()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                    rippleStart = nil
                }
            }
            withAnimation(.easeOut(duration: reduceMotion ? 0.2 : 0.9)) {
                homeAppeared = true
            }
        }
    }

    private var selectorCapsules: some View {
        HStack(spacing: 10) {
            Button {
                showStorefrontPicker = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "globe")
                    Text(shortCountryName)
                        .font(.footnote.weight(.medium))
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                .foregroundColor(.primary)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(Color(UIColor.systemGray5), in: Capsule())
            }
            .buttonStyle(.plain)

            Menu {
                ForEach(FfiPlatform.allPlatforms, id: \.self) { platform in
                    Button {
                        store.selectedPlatform = platform
                    } label: {
                        Label(platform.localizedTitle, systemImage: platform.systemImageName)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: store.selectedPlatform.systemImageName)
                    Text(platformCapsuleTitle)
                        .font(.footnote.weight(.medium))
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                .foregroundColor(.primary)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(Color(UIColor.systemGray5), in: Capsule())
            }

            Spacer()
        }
    }

    private var recentSearchesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.tr("search.recent.title"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Button(L10n.tr("search.recent.clear")) {
                    recentTermsRaw = ""
                }
                .font(.subheadline)
                .foregroundColor(.secondary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(recentTerms, id: \.self) { term in
                        Button {
                            query = term
                            performSearch()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.secondary)
                                Text(term)
                                    .foregroundColor(.primary)
                            }
                            .font(.subheadline)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color(UIColor.systemGray5), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var appStoreCard: some View {
        HomeCard {
            Text(verbatim: "App Store")
                .font(.title2.weight(.bold))

            HStack(spacing: 12) {
                NavigationLink {
                    DiscoverView(title: L10n.tr("search.store.today"), kind: .free, fixedGenreId: nil)
                } label: {
                    storeEntryCard(
                        titleKey: "search.store.today",
                        subtitleKey: "search.store.today_subtitle",
                        systemImage: "sparkles",
                        color: .purple
                    )
                }
                .buttonStyle(.plain)
                NavigationLink {
                    DiscoverView(title: L10n.tr("search.store.apps"), kind: .paid, fixedGenreId: nil)
                } label: {
                    storeEntryCard(
                        titleKey: "search.store.apps",
                        subtitleKey: "search.store.apps_subtitle",
                        systemImage: "square.grid.2x2.fill",
                        color: .blue
                    )
                }
                .buttonStyle(.plain)
                NavigationLink {
                    DiscoverView(title: L10n.tr("search.store.games"), kind: .free, fixedGenreId: 6014)
                } label: {
                    storeEntryCard(
                        titleKey: "search.store.games",
                        subtitleKey: "search.store.games_subtitle",
                        systemImage: "gamecontroller.fill",
                        color: .pink
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func storeEntryCard(
        titleKey: String,
        subtitleKey: String,
        systemImage: String,
        color: Color
    ) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: systemImage)
                    .font(.title2.weight(.semibold))
                    .foregroundColor(color)
                    .frame(width: 40, height: 40)
                    .background(
                        colorScheme == .dark
                            ? Color(UIColor.systemGray5) // #2C2C2E icon square
                            : color.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                Text(L10n.tr(titleKey))
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(L10n.tr(subtitleKey))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, minHeight: 86, alignment: .topLeading)
            .padding(12)
            .background(
                colorScheme == .dark ? Color.black.opacity(0.22) : Color.clear,
                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(
                        color.opacity(colorScheme == .dark ? 0.55 : 0.45),
                        lineWidth: 1
                    )
            )
    }

    private var chartCard: some View {
        HomeCard {
            HStack {
                Text(L10n.tr("search.chart.title"))
                    .font(.title2.weight(.bold))
                Spacer()
                NavigationLink {
                    ChartListView(
                        title: L10n.tr("search.chart.title"),
                        kind: chartKind,
                        genreId: chartGenreId
                    )
                } label: {
                    Text(L10n.tr("search.chart.view_all"))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }

            // Native segmented picker, same control the reference uses:
            // the system renders the Liquid Glass thumb and its drag
            // morph on new systems; a hand-drawn capsule cannot.
            Picker(L10n.tr("search.chart.title"), selection: $chartKind) {
                ForEach(ChartKind.allCases) { kind in
                    Text(L10n.tr(kind.titleKey)).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: chartKind) { _ in loadCharts() }

            VStack(spacing: 0) {
                if chartApps.isEmpty {
                    ForEach(0 ..< 3, id: \.self) { index in
                        chartSkeletonRow
                        if index < 2 {
                            Rectangle()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08))
                                .frame(height: 0.5)
                                .padding(.leading, 112)
                        }
                    }
                    // Vanishes instantly: fading the skeleton out under
                    // the incoming rows double-exposes bars over text.
                    .transition(.identity)
                } else {
                    ForEach(Array(chartApps.prefix(3).enumerated()), id: \.element.id) { index, app in
                        chartRow(rank: index + 1, app: app)
                            // Rows surface one after another like
                            // ripples settling: a slow ease-out fade
                            // from a barely smaller scale, no bounce
                            // or overshoot. Removal is a quick fade
                            // with no delay, so switching charts
                            // never ghosts old text under new rows.
                            .transition(
                                .asymmetric(
                                    insertion: reduceMotion
                                        ? .opacity.animation(.easeOut(duration: 0.2))
                                        : .opacity
                                            .combined(with: .scale(scale: 0.985))
                                            .animation(
                                                .easeOut(duration: 0.7)
                                                    .delay(Double(index) * 0.09)
                                            ),
                                    removal: .opacity.animation(.easeOut(duration: 0.12))
                                )
                            )
                        if index < min(chartApps.count, 3) - 1 {
                            Rectangle()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08))
                                .frame(height: 0.5)
                                .padding(.leading, 112)
                        }
                    }
                }
            }
        }
    }

    // Same geometry as chartRow (24 crown + 56 artwork + two text lines
    // + capsule, 8pt vertical padding) so the card height never changes
    // when real rows replace the skeleton.
    private var chartSkeletonRow: some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: 24, height: 1)

            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color(UIColor.systemGray5))
                .frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(UIColor.systemGray5))
                    .frame(width: 150, height: 13)
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(UIColor.systemGray5))
                    .frame(width: 64, height: 11)
            }

            Spacer(minLength: 6)

            Capsule()
                .fill(Color(UIColor.systemGray5))
                .frame(width: 52, height: 26)
        }
        .padding(.vertical, 8)
        // Synchronized gleam sweeping the placeholder shapes, like the
        // reference skeleton, instead of the whole row breathing.
        .modifier(SkeletonShimmer(enabled: !reduceMotion))
        .accessibilityHidden(true)
    }

    private func chartRow(rank: Int, app: ChartApp) -> some View {
        NavigationLink {
            LazyView(AppDetailView(app: ffiApp(from: app)))
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "crown.fill")
                    .font(.subheadline)
                    .foregroundColor(crownColor(rank: rank))
                    .frame(width: 24)

                AppArtworkView(urlString: app.artworkUrl, size: 56)
                    .equatable()

                VStack(alignment: .leading, spacing: 4) {
                    Text(app.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(localizedGenre(app.genre))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Text(L10n.tr("search.chart.view"))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color(UIColor.systemGray5), in: Capsule())
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func crownColor(rank: Int) -> Color {
        switch rank {
        case 1: return Color(red: 1, green: 214 / 255, blue: 10 / 255) // gold #FFD60A
        case 2: return Color(red: 199 / 255, green: 199 / 255, blue: 204 / 255) // silver #C7C7CC
        case 3: return Color(red: 205 / 255, green: 127 / 255, blue: 50 / 255) // bronze #CD7F32
        default: return .secondary.opacity(0.45)
        }
    }

    private func ffiApp(from chart: ChartApp) -> FfiApp {
        FfiApp(
            id: chart.id,
            bundleId: chart.bundleId,
            name: chart.name,
            version: nil,
            price: -1,
            currency: nil,
            formattedPrice: nil,
            sellerName: nil,
            artworkUrl: chart.artworkUrl,
            description: nil,
            releaseNotes: nil,
            fileSizeBytes: nil,
            minimumOsVersion: nil,
            primaryGenre: chart.genre,
            averageRating: nil,
            currentVersionReleaseDate: nil,
            platform: store.selectedPlatform
        )
    }

    private var shortCountryName: String {
        Locale.current.localizedString(forRegionCode: store.selectedCountry.uppercased())
            ?? store.selectedCountry.uppercased()
    }

    private var platformCapsuleTitle: String {
        store.selectedPlatform == .iphone ? "iOS" : store.selectedPlatform.localizedTitle
    }

    private func reloadHeaderAvatar() {
        headerAvatar = store.account.flatMap { AccountAvatarStore.loadImage(accountId: $0.id) }
    }

    @ViewBuilder
    private var headerAvatarView: some View {
        if let headerAvatar {
            Image(uiImage: headerAvatar)
                .resizable()
                .scaledToFill()
                .frame(width: 38, height: 38)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        } else if let initial = store.account?.name
            .trimmingCharacters(in: .whitespacesAndNewlines).first {
            Text(String(initial).uppercased())
                .font(.headline.weight(.semibold))
                .foregroundColor(.accentColor)
                .frame(width: 38, height: 38)
                .background(Color.accentColor.opacity(0.14), in: Circle())
        } else {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 34))
                .foregroundColor(.secondary)
        }
    }

    private func localizedGenre(_ genre: String) -> String {
        guard Locale.current.languageCode?.hasPrefix("zh") == true else { return genre }
        let map: [String: String] = [
            "Finance": "财务", "Utilities": "工具", "Productivity": "效率",
            "Entertainment": "娱乐", "Games": "游戏", "Social Networking": "社交",
            "Photo & Video": "摄影与录像", "Music": "音乐", "Education": "教育",
            "Health & Fitness": "健康健美", "Shopping": "购物", "Travel": "旅游",
            "News": "新闻", "Sports": "体育", "Business": "商务",
            "Lifestyle": "生活", "Food & Drink": "美食佳饮", "Books": "图书",
            "Reference": "参考", "Weather": "天气", "Navigation": "导航",
            "Graphics & Design": "图形与设计", "Developer Tools": "开发者工具",
            "Medical": "医疗", "Kids": "儿童", "Stickers": "贴纸",
        ]
        return map[genre] ?? genre
    }

    private func loadCharts() {
        let kind = chartKind
        let country = store.selectedCountry
        let genre = chartGenreId
        let cacheKey = "\(kind.rawValue)-\(country)-\(genre ?? 0)"
        let entrance: Animation = .easeOut(duration: reduceMotion ? 0.2 : 0.7)
        // Seen this chart before: swap straight to it with a crossfade,
        // then refresh quietly underneath.
        if let cached = chartCache[cacheKey], !cached.isEmpty, cached != chartApps {
            displayedChartKey = cacheKey
            withAnimation(entrance) { chartApps = cached }
        }
        Task {
            let apps = await ChartService.fetch(kind: kind, country: country, genreId: genre)
            guard kind == chartKind, country == store.selectedCountry, genre == chartGenreId else {
                return
            }
            // A failed/empty refresh never blanks the chart it belongs
            // to; a failed switch to a different chart falls back to
            // the skeleton instead of showing the previous chart under
            // the new label.
            guard !apps.isEmpty else {
                if displayedChartKey != cacheKey {
                    withAnimation(entrance) { chartApps = [] }
                }
                return
            }
            chartCache[cacheKey] = apps
            displayedChartKey = cacheKey
            guard apps != chartApps else { return }
            withAnimation(entrance) { chartApps = apps }
        }
    }

    private func recordRecentTerm(_ term: String) {
        var terms = recentTerms.filter { $0 != term }
        terms.insert(term, at: 0)
        recentTermsRaw = terms.prefix(12).joined(separator: "\n")
    }

    private func performSearch() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let core = store.core else { return }

        recordRecentTerm(trimmed)
        searchTask?.cancel()
        isSearching = true
        errorMessage = nil
        hasSearched = true
        let country = store.selectedCountry
        let platform = store.selectedPlatform

        searchTask = Task {
            var items: [FfiApp] = []
            var failure: Error?
            do {
                let looksLikeBundleId = trimmed.contains(".") && !trimmed.contains(" ")
                if looksLikeBundleId,
                   let exact = try await core.lookupApp(
                       bundleId: trimmed,
                       country: country,
                       platform: platform
                   )
                {
                    items.append(exact)
                }

                let searched = try await core.searchApps(
                    term: trimmed,
                    country: country,
                    platform: platform,
                    limit: 35
                )
                for app in searched where !items.contains(where: { $0.id == app.id }) {
                    items.append(app)
                }
            } catch {
                failure = error
            }

            // A newer search cancelled this one and owns the state now.
            guard !Task.isCancelled else { return }
            isSearching = false
            // Results for a platform or storefront the user has switched away from are stale.
            guard platform == store.selectedPlatform, country == store.selectedCountry else { return }
            if let failure {
                errorMessage = Formatters.friendlyError(failure)
            } else {
                results = items
            }
        }
    }
}

private struct SearchAppRow: View, Equatable {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let app: FfiApp
    /// Plain reference (not `@ObservedObject`) so rows stay `Equatable` without Combine subscriptions.
    let store: AppStoreModel

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.app == rhs.app && lhs.store === rhs.store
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

                HStack(spacing: 6) {
                    PlatformBadgePill(
                        platform: app.platform,
                        packageFormat: app.platform == .macos ? .pkg : .ipa
                    )
                    .equatable()
                    if let seller = app.sellerName, !seller.isEmpty {
                        Text(seller)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }

                HStack(spacing: 5) {
                    if let metaPrefix = versionAndSizeSummary {
                        Text(verbatim: metaPrefix)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Text(verbatim: "·")
                    }
                    Text(Formatters.price(of: app))
                        .foregroundColor(priceColor)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
                .font(.caption2.monospacedDigit())
                .foregroundColor(.secondary)
            }

            Spacer(minLength: 6)

            AdaptiveRowDownloadButton(
                accessibilityLabel: L10n.fmt("search.row.download_accessibility", app.name)
            ) {
                store.startDownload(app: app, externalVersionId: nil, versionLabel: app.version)
            }
        }
    }

    private var accessibilityLayout: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                AppArtworkView(urlString: app.artworkUrl, size: 52)
                    .equatable()
                Spacer()
                AdaptiveRowDownloadButton(
                    accessibilityLabel: L10n.fmt("search.row.download_accessibility", app.name)
                ) {
                    store.startDownload(app: app, externalVersionId: nil, versionLabel: app.version)
                }
            }

            Text(app.name)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)

            PlatformBadgePill(
                platform: app.platform,
                packageFormat: app.platform == .macos ? .pkg : .ipa
            )
            .equatable()

            if let seller = app.sellerName {
                Text(seller)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 2) {
                if let metaPrefix = versionAndSizeSummary {
                    Text(verbatim: metaPrefix)
                        .foregroundColor(.secondary)
                }
                Text(Formatters.price(of: app))
                    .foregroundColor(priceColor)
                    .fontWeight(.semibold)
            }
            .font(.subheadline.monospacedDigit())
        }
    }

    private var versionAndSizeSummary: String? {
        var parts: [String] = []
        if let ver = app.version, !ver.isEmpty {
            parts.append("v\(ver)")
        }
        if let size = app.fileSizeBytes {
            parts.append(Formatters.bytes(size))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Green for free, orange for paid, plain for an unknown (negative) price.
    private var priceColor: Color {
        if app.price == 0 {
            return .green
        }
        return app.price > 0 ? .orange : .secondary
    }
}

private struct StorefrontPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var selectedCountry: String
    let storefronts: [FfiStorefront]

    @State private var filterText: String = ""

    private func computeFilteredStorefronts() -> [FfiStorefront] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return storefronts }
        return storefronts.filter { sf in
            sf.countryCode.localizedCaseInsensitiveContains(q)
                || Formatters.countryDisplayName(sf.countryCode).localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        let matchingStorefronts = computeFilteredStorefronts()
        AdaptiveNavigationContainer {
            List {
                if filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section(L10n.tr("storefront.popular_section")) {
                        ForEach(AppStoreModel.popularCountryCodes, id: \.self) { code in
                            row(code: code)
                        }
                    }
                }

                Section(L10n.fmt("storefront.all_section", matchingStorefronts.count)) {
                    ForEach(matchingStorefronts, id: \.countryCode) { sf in
                        row(code: sf.countryCode)
                    }
                }
            }
            .searchable(
                text: $filterText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: L10n.tr("storefront.search_prompt")
            )
            .navigationTitle(L10n.tr("storefront.nav_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.close")) { dismiss() }
                }
            }
        }
    }

    private func row(code: String) -> some View {
        Button {
            selectedCountry = code
            dismiss()
        } label: {
            HStack {
                Text(Formatters.countryDisplayName(code))
                    .foregroundColor(.primary)
                Spacer()
                if selectedCountry == code {
                    Image(systemName: "checkmark")
                        .foregroundColor(.accentColor)
                }
            }
        }
    }
}

// MARK: - Entrance motion

/// First-appear entrance for the home cards: each card surfaces from
/// a soft blur at a barely smaller scale on a long ease-out, staggered
/// outward, like the water surface calming after ripples pass. No
/// spring, no overshoot. Applied once; `appeared` stays true, so
/// returning to the tab does not replay it.
private struct HomeEntrance: ViewModifier {
    let appeared: Bool
    let delay: Double
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        content
            .opacity(appeared ? 1 : 0)
            .blur(radius: reduceMotion || appeared ? 0 : 7)
            .scaleEffect(reduceMotion || appeared ? 1 : 0.985)
            .animation(
                reduceMotion
                    ? .easeOut(duration: 0.2)
                    : .easeOut(duration: 1.0).delay(delay),
                value: appeared
            )
    }
}

/// Concentric rings expanding from the center of the screen and
/// fading as they spread, like ripples on calm water. Driven by
/// TimelineView from a fixed start date so every ring stays in sync;
/// the caller removes the view once the last ring has faded.
private struct CenterRipple: View {
    let start: Date
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation) { timeline in
                let elapsed = timeline.date.timeIntervalSince(start)
                let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                let maxRadius = max(geo.size.width, geo.size.height) * 0.75
                ZStack {
                    ForEach(0 ..< 4, id: \.self) { ring in
                        let progress = (elapsed - Double(ring) * 0.28) / 1.7
                        if progress > 0, progress < 1 {
                            // Ease-out expansion: fast at first, then
                            // slowing as the ripple spreads and fades.
                            let eased = 1 - pow(1 - progress, 3)
                            Circle()
                                .strokeBorder(
                                    Color(red: 0.35, green: 0.62, blue: 0.95)
                                        .opacity((colorScheme == .dark ? 0.30 : 0.38) * (1 - progress)),
                                    lineWidth: 1.6 * (1 - progress) + 0.4
                                )
                                .frame(
                                    width: maxRadius * 2 * eased,
                                    height: maxRadius * 2 * eased
                                )
                                .position(center)
                        }
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A soft highlight band sweeping left to right across skeleton shapes,
/// masked to the shapes themselves. Driven by TimelineView so every
/// skeleton row stays in sync without repeat-forever state animations.
private struct SkeletonShimmer: ViewModifier {
    let enabled: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if enabled {
            content.overlay {
                GeometryReader { geo in
                    TimelineView(.animation) { timeline in
                        let cycle = 1.4
                        let phase = timeline.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: cycle) / cycle
                        LinearGradient(
                            colors: [
                                .clear,
                                Color.white.opacity(colorScheme == .dark ? 0.10 : 0.45),
                                .clear,
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: geo.size.width * 0.55)
                        .offset(x: (phase * 1.9 - 0.7) * geo.size.width)
                    }
                }
                .mask { content }
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}
