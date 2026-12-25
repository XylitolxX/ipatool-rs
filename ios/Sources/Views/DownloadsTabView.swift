import Compression
import SwiftUI
import UIKit

@MainActor
private final class ShareSheetPresenter: ObservableObject {
    @Published var item: ShareItem?

    func present(filePath: String) {
        item = ShareItem(url: URL(fileURLWithPath: filePath))
    }
}

/// Row-heading press feedback matching the reference: the heading dims to
/// 60% while pressed instead of taking the system button tint.
private struct DownloadRowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(.primary)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(.easeOut(duration: configuration.isPressed ? 0.06 : 0.16),
                       value: configuration.isPressed)
    }
}

/// Reference download-row card (its reveal modifier): the row draws its own
/// card instead of using the inset-grouped cell, so the long-press preview
/// lifts the full card at the same size. Content is padded 20x12 inside a
/// 24pt-radius secondary grouped background, with 2pt outer vertical padding
/// that the preview shape insets by, and the list row itself is zero-inset,
/// clear and separator-free. Without this the preview shrinks to the bare
/// content bounds and the trailing install capsule touches the edge.
private struct DownloadRowCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        let card = content
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
            )
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(.vertical, 2)
        Group {
            if #available(iOS 16.0, *) {
                card.contentShape(
                    .contextMenuPreview,
                    DownloadPreviewShape(verticalInset: 2)
                )
            } else {
                card
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}

/// Preview shape matching the reference: 24pt card inset vertically by the
/// outer padding so the lifted preview is exactly the card, no smaller.
private struct DownloadPreviewShape: Shape {
    let verticalInset: CGFloat

    func path(in rect: CGRect) -> Path {
        let clampedInset = min(max(0, verticalInset), max(0, rect.height / 2))
        return RoundedRectangle(cornerRadius: 24, style: .continuous)
            .path(in: rect.insetBy(dx: 0, dy: clampedInset))
    }
}

/// Mirrors the reference downloads filter (全部/进行中/已暂停/已完成/失败).
private enum DownloadListFilter: String, CaseIterable, Identifiable {
    case all, active, paused, completed, failed
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .active: return "进行中"
        case .paused: return "已暂停"
        case .completed: return "已完成"
        case .failed: return "失败"
        }
    }
    var symbol: String {
        switch self {
        case .all: return "square.stack"
        case .active: return "arrow.down.circle"
        case .paused: return "pause.circle"
        case .completed: return "checkmark.circle"
        case .failed: return "exclamationmark.circle"
        }
    }
    @MainActor
    func includes(active task: ActiveDownloadTask) -> Bool {
        switch self {
        case .all: return true
        case .active: return !task.isResumable
        case .paused: return task.isPaused && task.failureMessage == nil
        case .completed: return false
        case .failed: return task.failureMessage != nil
        }
    }
    var includesCompleted: Bool { self == .all || self == .completed }
}

/// Reference page style: 20pt between the per-item card sections and
/// interactive keyboard dismissal, each behind its availability floor.
private struct DownloadsListSpacingModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.listSectionSpacing(20).scrollDismissesKeyboard(.interactively)
        } else if #available(iOS 16.0, *) {
            content.scrollDismissesKeyboard(.interactively)
        } else {
            content
        }
    }
}

/// Reference task-detail sheet presentation: medium detent first, drag to
/// large, drag indicator visible (iOS 16+; full sheet before that).
private struct DownloadSheetDetentsModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        } else {
            content
        }
    }
}

struct DownloadsTabView: View {
    @EnvironmentObject private var store: AppStoreModel
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var otaManager: OtaInstallManager

    @StateObject private var sharePresenter = ShareSheetPresenter()
    @StateObject private var wifiServer = WiFiTransferServer()
    @State private var detailItem: FfiDownloadedIpa?
    @State private var infoItem: DownloadInfoItem?
    @State private var inspectingActive: ActiveDownloadTask?
    @AppStorage("downloads.pinnedIds") private var pinnedIdsRaw: String = ""
    @State private var filter: DownloadListFilter = .all
    @State private var term: String = ""
    @FocusState private var searchFocused: Bool

    private var filteredActive: [ActiveDownloadTask] {
        downloads.activeDownloads.filter { task in
            filter.includes(active: task)
                && (term.isEmpty
                    || task.appName.localizedCaseInsensitiveContains(term)
                    || task.bundleId.localizedCaseInsensitiveContains(term)
                    || task.versionLabel.localizedCaseInsensitiveContains(term))
        }
    }

    private var filteredCompleted: [FfiDownloadedIpa] {
        guard filter.includesCompleted else { return [] }
        return downloads.completedDownloads.filter { item in
            term.isEmpty
                || item.displayName.localizedCaseInsensitiveContains(term)
                || item.bundleId.localizedCaseInsensitiveContains(term)
                || item.version.localizedCaseInsensitiveContains(term)
        }
    }

    private var headerSummary: String {
        let count = filteredActive.count + filteredCompleted.count
        return filter == .all ? "\(count) 个项目" : "\(filter.title) · \(count)"
    }

    private var pinnedIds: Set<String> {
        Set(pinnedIdsRaw.split(separator: ",").map(String.init))
    }

    private func togglePin(_ item: FfiDownloadedIpa) {
        var ids = pinnedIds
        if ids.contains(item.id) { ids.remove(item.id) } else { ids.insert(item.id) }
        pinnedIdsRaw = ids.sorted().joined(separator: ",")
    }

    private func copyLocalLink(_ item: FfiDownloadedIpa) {
        wifiServer.start()
        let ip = WiFiTransferServer.localIPAddress() ?? "127.0.0.1"
        let name = (item.filePath as NSString).lastPathComponent
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        UIPasteboard.general.string = "http://\(ip):8080/file/\(encoded)"
    }

    private func ffiApp(from item: FfiDownloadedIpa) -> FfiApp {
        FfiApp(
            id: item.appId, bundleId: item.bundleId, name: item.displayName,
            version: item.version, price: -1.0, currency: nil, formattedPrice: nil,
            sellerName: nil, artworkUrl: item.artworkUrl, description: nil,
            releaseNotes: nil, fileSizeBytes: item.fileSize, minimumOsVersion: nil,
            primaryGenre: nil, averageRating: nil, currentVersionReleaseDate: nil,
            platform: item.platform
        )
    }

    var body: some View {
        AdaptiveNavigationContainer {
            Group {
                if downloads.activeDownloads.isEmpty
                    && downloads.completedDownloads.isEmpty
                    && !otaManager.hasActiveSession
                {
                    emptyView
                } else {
                    List {
                        Section {
                            searchInput
                                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)

                        if otaManager.hasActiveSession && filter == .all {
                            Section(L10n.tr("downloads.ota.section")) {
                                ForEach(otaManager.sessions) { session in
                                    OtaSessionStatusCard(
                                        sessionState: session,
                                        otaManager: otaManager
                                    )
                                }
                            }
                        }

                        if filteredActive.isEmpty && filteredCompleted.isEmpty {
                            Section {
                                VStack(spacing: 8) {
                                    Text("没有匹配任务")
                                        .font(.headline)
                                    Text("试试其他筛选条件。")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                    Button("显示全部") { term = ""; filter = .all }
                                        .font(.subheadline.weight(.semibold))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                            } header: {
                                listHeader
                            }
                        }

                        ForEach(Array(filteredActive.enumerated()), id: \.element.id) { index, task in
                            Section {
                                ActiveDownloadRow(
                                    task: task,
                                    isDifferentFromActiveAccount: store.account?.id != task.accountId,
                                    store: store,
                                    inspecting: { inspectingActive = task }
                                )
                                .modifier(DownloadRowCardModifier())
                            } header: {
                                if index == 0 { listHeader }
                            }
                        }

                        ForEach(Array(filteredCompleted.enumerated()), id: \.element.id) { index, item in
                            Section {
                                CompletedIpaRow(
                                    item: item,
                                    isPinned: pinnedIds.contains(item.id),
                                    isTrollStoreAvailable: otaManager.isTrollStoreAvailable,
                                    store: store,
                                    otaManager: otaManager,
                                    sharePresenter: sharePresenter,
                                    inspecting: { infoItem = DownloadInfoItem(item: item, isPackage: false) }
                                )
                                .equatable()
                                .modifier(DownloadRowCardModifier())
                                .contextMenu {
                                    Button { detailItem = item } label: {
                                        Label("查看应用详情", systemImage: "arrow.up.forward.app")
                                    }
                                    Button { togglePin(item) } label: {
                                        Label(pinnedIds.contains(item.id) ? "取消保留" : "保留此版本",
                                              systemImage: pinnedIds.contains(item.id) ? "pin.slash" : "pin")
                                    }
                                    Button { infoItem = DownloadInfoItem(item: item, isPackage: false) } label: {
                                        Label("任务详情", systemImage: "info.circle")
                                    }
                                    Button { infoItem = DownloadInfoItem(item: item, isPackage: true) } label: {
                                        Label("安装包信息", systemImage: "doc.text.magnifyingglass")
                                    }
                                    Button { sharePresenter.present(filePath: item.filePath) } label: {
                                        Label("导出文件", systemImage: "square.and.arrow.up")
                                    }
                                    if item.supportsLocalIosInstall && item.packageFormat == .ipa {
                                        Button { otaManager.startLoopbackOtaInstall(ipa: item, core: store.core) } label: {
                                            Label("安装", systemImage: "square.and.arrow.down")
                                        }
                                    }
                                    Button { copyLocalLink(item) } label: {
                                        Label("复制本机链接", systemImage: "link")
                                    }
                                    Button(role: .destructive) { store.deleteCompletedDownload(item) } label: {
                                        Label("删除任务及文件", systemImage: "trash")
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        store.deleteCompletedDownload(item)
                                    } label: {
                                        Label(L10n.tr("common.delete"), systemImage: "trash")
                                    }
                                }
                            } header: {
                                if index == 0 && filteredActive.isEmpty { listHeader }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .modifier(DownloadsListSpacingModifier())
                    .refreshable {
                        await store.refreshDownloadsAndCacheAsync()
                        otaManager.refreshCapabilities()
                    }
                }
            }
            .navigationTitle(L10n.tr("downloads.nav_title"))
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        store.refreshDownloadsAndCache()
                        otaManager.refreshCapabilities()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .sheet(item: $sharePresenter.item) { item in
                ActivityShareSheet(items: [item.url])
            }
            .sheet(item: $infoItem) { info in
                DownloadInfoSheet(
                    item: info.item,
                    isPackage: info.isPackage,
                    onViewApp: {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            detailItem = info.item
                        }
                    },
                    onExport: {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            sharePresenter.present(filePath: info.item.filePath)
                        }
                    }
                )
                .modifier(DownloadSheetDetentsModifier())
            }
            .sheet(item: $inspectingActive) { task in
                ActiveTaskDetailSheet(task: task)
                    .modifier(DownloadSheetDetentsModifier())
            }
            .background(
                NavigationLink(
                    isActive: Binding(
                        get: { detailItem != nil },
                        set: { if !$0 { detailItem = nil } }
                    )
                ) {
                    if let detailItem {
                        AppDetailView(app: ffiApp(from: detailItem))
                    }
                } label: { EmptyView() }
                .hidden()
            )
            .onAppear {
                downloads.setDownloadsTabVisible(true)
            }
            .onDisappear {
                if store.selectedTab != .downloads {
                    downloads.setDownloadsTabVisible(false)
                }
            }
        }
    }


    /// Capsule search field matching the reference SearchInput(capsule: true):
    /// tertiary fill, 22pt radius, 44pt tall, clear button inside.
    private var searchInput: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundColor(.secondary)
            TextField("搜索名称、版本或 Bundle ID", text: $term)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit { searchFocused = false }
            if !term.isEmpty {
                Button { term = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(Color(.tertiaryLabel))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("清空输入")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(minHeight: 44)
        .background(Color(.tertiarySystemFill),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { searchFocused = true }
    }

    /// First-section header: item count on the left, filter menu on the right.
    private var listHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(headerSummary)
            Spacer()
            Menu {
                ForEach(DownloadListFilter.allCases) { item in
                    Button { filter = item } label: {
                        Label(item.title, systemImage: item.symbol)
                    }
                    .accessibilityAddTraits(filter == item ? .isSelected : [])
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                    Text(filter.title)
                }
            }
            .accessibilityLabel("筛选下载任务，当前\(filter.title)")
        }
        .font(.subheadline)
        .foregroundColor(.secondary)
        .textCase(nil)
    }

    private var emptyView: some View {
        ScrollableCenteredPlaceholder {
            VStack(spacing: 16) {
                PlaceholderHeroIcon(systemName: "tray.and.arrow.down")
                Text(L10n.tr("downloads.empty.title"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(L10n.tr("downloads.empty.subtitle"))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            .padding(.vertical, 20)
        }
    }
}

private struct ActiveDownloadRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @ObservedObject var task: ActiveDownloadTask
    let isDifferentFromActiveAccount: Bool
    /// Plain reference (not `@ObservedObject`) so row actions do not subscribe to `AppStoreModel`.
    let store: AppStoreModel
    /// Tapping the heading opens the task-detail sheet, like the reference;
    /// the trailing pause/cancel controls stay separate buttons.
    let inspecting: () -> Void

    private var percentText: String? {
        guard let fraction = task.fractionCompleted else { return nil }
        return "\(Int((fraction * 100).rounded()))%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize {
                accessibilityHeader
            } else {
                standardHeader
            }

            if let fraction = task.fractionCompleted {
                ProgressView(value: fraction, total: 1.0)
                    .tint(task.isResumable || task.isRetrying ? .orange : .accentColor)
            } else if !task.isResumable {
                ProgressView()
            }

            AdaptivePairStack(spacing: 6, expandBetweenInHorizontal: true) {
                Text(task.stageText)
                    .foregroundColor(task.isRetrying ? .orange : .secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
            } second: {
                if let progressSummary = activeProgressSummary {
                    Text(verbatim: progressSummary)
                        .font(.caption2.monospacedDigit())
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                        .layoutPriority(1)
                }
            }
            .font(.caption2)
            .foregroundColor(.secondary)

            if let failure = task.failureMessage {
                Text(failure)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if task.isResumable {
                resumableActionBar
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 8)
    }

    private var standardHeader: some View {
        HStack(alignment: .center, spacing: 14) {
            Button(action: inspecting) { headingContent }
                .buttonStyle(DownloadRowPressStyle())
            if !task.isResumable {
                controlButtons
            }
        }
    }

    private var headingContent: some View {
        HStack(alignment: .center, spacing: 14) {
            AppArtworkView(urlString: task.artworkUrl, size: 64)
                .equatable()

            VStack(alignment: .leading, spacing: 4) {
                Text(task.appName)
                    .font(.body.weight(.medium))
                    .lineLimit(2)

                HStack(spacing: 6) {
                    Image(systemName: task.platform.systemImageName)
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.secondary)
                        .frame(minWidth: 16)
                        .accessibilityLabel(task.platform.localizedTitle)
                    Text(verbatim: task.versionLabel)
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    accountBadgeView
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    private var accessibilityHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button(action: inspecting) {
                    AppArtworkView(urlString: task.artworkUrl, size: 64)
                        .equatable()
                }
                .buttonStyle(DownloadRowPressStyle())
                Spacer()
                if !task.isResumable {
                    controlButtons
                }
            }

            Text(task.appName)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                PlatformBadgePill(
                    platform: task.platform,
                    packageFormat: task.platform == .macos ? .pkg : .ipa
                )
                .equatable()
                accountBadgeView
            }

            Text("\(task.bundleId) · \(task.versionLabel)")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var accountBadgeView: some View {
        if !task.accountLabel.isEmpty {
            HStack(spacing: 3) {
                if let flag = Formatters.renderableFlagEmoji(for: task.accountCountryCode) {
                    Text(flag)
                        .font(.caption2)
                        .fixedSize()
                }
                Text(task.accountLabel)
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                isDifferentFromActiveAccount
                    ? Color.accentColor.opacity(0.16)
                    : Color.secondary.opacity(0.14)
            )
            .foregroundColor(isDifferentFromActiveAccount ? .accentColor : .secondary)
            .clipShape(Capsule())
        }
    }

    private var controlButtons: some View {
        HStack(spacing: 8) {
            Button {
                store.pauseActiveDownload(id: task.id)
            } label: {
                Image(systemName: "pause.circle.fill")
                    .font(.title3)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.tr("downloads.active.pause_accessibility"))

            Button(role: .destructive) {
                store.cancelAndRemoveActiveDownload(id: task.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.tr("downloads.active.cancel_accessibility"))
        }
    }

    @ViewBuilder
    private var resumableActionBar: some View {
        let resumeBtn = Button {
            store.resumeDownload(id: task.id)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.clockwise.circle.fill")
                Text(L10n.tr("common.resume"))
                    .lineLimit(1)
            }
            .font(.caption.weight(.semibold))
            .frame(maxWidth: horizontalSizeClass == .regular ? nil : .infinity)
            .padding(.horizontal, horizontalSizeClass == .regular ? 8 : 0)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.small)

        let removeBtn = Button(role: .destructive) {
            store.cancelAndRemoveActiveDownload(id: task.id)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "trash")
                Text(L10n.tr("common.remove"))
                    .lineLimit(1)
            }
            .font(.caption)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)

        if horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize {
            HStack(spacing: 10) {
                Spacer()
                removeBtn
                resumeBtn
            }
        } else {
            AdaptivePairStack(spacing: 8) {
                resumeBtn
            } second: {
                removeBtn
            }
        }
    }

    private var activeProgressSummary: String? {
        if task.isInitializingDecrypter {
            let size = task.totalBytes ?? task.receivedBytes
            return size > 0 ? Formatters.bytes(size) : nil
        }
        var parts: [String] = []
        if let pct = percentText {
            parts.append(pct)
        }
        if let total = task.displayedTotalBytes, total > 0 {
            parts.append("\(Formatters.bytes(task.displayedBytes)) / \(Formatters.bytes(total))")
        } else if task.displayedBytes > 0 {
            parts.append(Formatters.bytes(task.displayedBytes))
        }
        if task.bytesPerSec > 0 && !task.isResumable {
            parts.append(Formatters.speed(task.bytesPerSec))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private struct OtaSessionStatusCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ObservedObject var sessionState: OtaSessionState
    /// Plain reference for actions so only `sessionState` triggers redraws here.
    let otaManager: OtaInstallManager

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    headerSummary
                    closeButton
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    headerSummary
                    Spacer(minLength: 6)
                    closeButton
                }
            }

            switch sessionState.phase {
            case .idle:
                EmptyView()
            case .startingServer:
                HStack(spacing: 8) {
                    ProgressView()
                    Text(L10n.tr("downloads.ota.starting_server"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            case .awaitingCaTrust:
                Text(L10n.tr("downloads.ota.awaiting_ca_trust"))
                    .font(.caption)
                    .foregroundColor(.orange)
                Button(L10n.tr("downloads.ota.open_ca_guide_button")) {
                    otaManager.openCaGuide(for: sessionState.id)
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
            case .promptingSystemInstall:
                Text(L10n.tr("downloads.ota.prompting_install"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                switch sessionState.activeTransport {
                case .zeroCaRemote:
                    AdaptivePairStack(spacing: 8) {
                        Button(L10n.tr("downloads.ota.retrigger_button")) {
                            otaManager.retriggerSystemPrompt(for: sessionState.id)
                        }
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    } second: {
                        Button(L10n.tr("downloads.ota.switch_local_ca_button")) {
                            otaManager.switchToOfflineLocalCa(for: sessionState.id)
                        }
                        .font(.caption)
                        .lineLimit(1)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }
                case .offlineLocalCa, .none:
                    AdaptivePairStack(spacing: 8) {
                        Button(L10n.tr("downloads.ota.retrigger_button")) {
                            otaManager.retriggerSystemPrompt(for: sessionState.id)
                        }
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    } second: {
                        Button(L10n.tr("downloads.ota.ca_guide_short_button")) {
                            otaManager.openCaGuide(for: sessionState.id)
                        }
                        .font(.caption)
                        .lineLimit(1)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }
                case .trollStore:
                    Button(L10n.tr("downloads.ota.retrigger_button")) {
                        otaManager.retriggerSystemPrompt(for: sessionState.id)
                    }
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                }
            case let .transferring(sent, total, speed):
                let fraction = total > 0 ? min(1.0, Double(sent) / Double(total)) : 0
                let pct = Int((fraction * 100).rounded())
                ProgressView(value: fraction, total: 1.0)
                AdaptivePairStack(spacing: 6, expandBetweenInHorizontal: true) {
                    Text(L10n.tr("downloads.ota.transferring"))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                } second: {
                    Text(verbatim: "\(pct)% · \(Formatters.bytes(sent)) / \(Formatters.bytes(total)) · \(Formatters.speed(speed))")
                        .font(.caption2.monospacedDigit())
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                        .layoutPriority(1)
                }
                .font(.caption2)
                .foregroundColor(.secondary)
            case .completed:
                Text(L10n.tr("downloads.ota.completed"))
                    .font(.caption)
                    .foregroundColor(.green)
            case let .failed(msg):
                Text(L10n.fmt("downloads.ota.failed", msg))
                    .font(.caption)
                    .foregroundColor(.red)
                if sessionState.activeSession != nil {
                    Button(L10n.tr("downloads.ota.ca_guide_short_button")) {
                        otaManager.openCaGuide(for: sessionState.id)
                    }
                    .font(.caption)
                    .lineLimit(1)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var transportCaption: String? {
        guard let info = sessionState.activeSession else { return nil }
        switch sessionState.activeTransport {
        case let .zeroCaRemote(host):
            return L10n.fmt("downloads.ota.route_zero_ca", host)
        case let .offlineLocalCa(host):
            return L10n.fmt("downloads.ota.route_offline_ca", host)
        case .trollStore:
            return "TrollStore · 127.0.0.1"
        case .none:
            return info.host
        }
    }

    private var statusIcon: String {
        switch sessionState.phase {
        case .completed:
            return "checkmark.circle.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        case .awaitingCaTrust:
            return "lock.shield"
        default:
            return "antenna.radiowaves.left.and.right"
        }
    }

    private var headerSummary: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: statusIcon)
                .font(.body.weight(.semibold))
                .foregroundColor(statusColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(sessionState.displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                    .fixedSize(horizontal: false, vertical: true)
                if let routeCaption = transportCaption {
                    Text(routeCaption)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .truncationMode(.middle)
                        .minimumScaleFactor(0.85)
                        .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                }
            }
        }
    }

    private var closeButton: some View {
        Button(L10n.tr("common.close")) {
            otaManager.stopSession(id: sessionState.id)
        }
        .font(.caption.weight(.medium))
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var statusColor: Color {
        switch sessionState.phase {
        case .completed:
            return .green
        case .failed:
            return .red
        case .awaitingCaTrust:
            return .orange
        default:
            return .accentColor
        }
    }
}

private struct CompletedIpaRow: View, Equatable {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let item: FfiDownloadedIpa
    let isPinned: Bool
    let isTrollStoreAvailable: Bool
    let store: AppStoreModel
    let otaManager: OtaInstallManager
    let sharePresenter: ShareSheetPresenter
    /// Tapping the heading opens the task-detail sheet, like the reference;
    /// the trailing install/export capsule stays a separate button.
    let inspecting: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item
            && lhs.isPinned == rhs.isPinned
            && lhs.isTrollStoreAvailable == rhs.isTrollStoreAvailable
            && lhs.store === rhs.store
            && lhs.otaManager === rhs.otaManager
            && lhs.sharePresenter === rhs.sharePresenter
    }

    private var canInstallLocally: Bool {
        item.supportsLocalIosInstall && item.packageFormat == .ipa
    }

    private var nonIosExportHint: String {
        if item.packageFormat == .pkg || item.platform == .macos {
            return L10n.tr("downloads.row.non_ios_hint_pkg")
        }
        return L10n.fmt("downloads.row.non_ios_hint_ipa", item.platform.localizedTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    Button(action: inspecting) { heading }
                        .buttonStyle(DownloadRowPressStyle())
                    trailingControls
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(spacing: 10) {
                    Button(action: inspecting) { heading }
                        .buttonStyle(DownloadRowPressStyle())
                    trailingControls
                }
            }
            if !canInstallLocally {
                Text(nonIosExportHint)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 8)
    }

    /// Reference row heading: 64pt artwork, name, platform glyph +
    /// version · size, then the green completed status line.
    private var heading: some View {
        HStack(alignment: .center, spacing: 14) {
            AppArtworkView(urlString: item.artworkUrl, size: 64)
                .equatable()

            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(2)

                HStack(spacing: 6) {
                    Image(systemName: item.platform.systemImageName)
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.secondary)
                        .frame(minWidth: 16)
                        .accessibilityLabel(item.platform.localizedTitle)
                    Text(verbatim: "v\(item.version) · \(Formatters.bytes(item.fileSize))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark")
                            .imageScale(.small)
                            .accessibilityHidden(true)
                        Text("已完成")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.green)

                    if isPinned {
                        HStack(spacing: 3) {
                            Image(systemName: "pin.fill")
                                .imageScale(.small)
                                .accessibilityHidden(true)
                            Text("已保留")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.orange)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    /// Trailing capsule like the reference AppStoreActionButton filled phase:
    /// primary fill (white in dark mode), bold subheadline, 74pt minimum.
    @ViewBuilder
    private var trailingControls: some View {
        if canInstallLocally {
            VStack(spacing: 6) {
                Button {
                    otaManager.startLoopbackOtaInstall(ipa: item, core: store.core)
                } label: {
                    Text(L10n.tr("downloads.row.install_ota"))
                        .font(.subheadline.weight(.bold))
                        .lineLimit(1)
                        .foregroundColor(Color(.systemBackground))
                        .padding(.horizontal, 16)
                        .frame(minWidth: 74, minHeight: 34)
                        .background(Color.primary, in: Capsule())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(L10n.tr("downloads.row.install_ota"))

                if isTrollStoreAvailable {
                    Button {
                        otaManager.installViaTrollStore(ipa: item, core: store.core)
                    } label: {
                        Text(L10n.tr("downloads.row.install_trollstore"))
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .foregroundColor(.purple)
                            .padding(.horizontal, 12)
                            .frame(minWidth: 74, minHeight: 28)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.borderless)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        } else {
            Button {
                sharePresenter.present(filePath: item.filePath)
            } label: {
                Text(L10n.tr("downloads.row.export"))
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 16)
                    .frame(minWidth: 74, minHeight: 34)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.borderless)
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct DownloadInfoItem: Identifiable {
    let id = UUID()
    let item: FfiDownloadedIpa
    let isPackage: Bool
}

/// Task-detail sheet matching the reference layout: header card with the
/// completed status and a view-app row, a 任务信息 section, the package
/// build rows with a push into 安装包信息, then the export row. Opened by
/// tapping the row heading (and from the long-press menu); the menu's
/// 安装包信息 entry opens the same sheet straight on the package page.
private struct DownloadInfoSheet: View {
    let item: FfiDownloadedIpa
    let isPackage: Bool
    let onViewApp: () -> Void
    let onExport: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var plist: [String: Any] = [:]
    @State private var entryCount: Int?

    private var clientName: String {
        switch item.platform {
        case .iphone, .ipad: return "iOS"
        case .appletv: return "tvOS"
        case .macos: return "macOS"
        case .visionos: return "visionOS"
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
            Spacer(minLength: 16)
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func optionalRow(_ title: String, _ value: String?) -> some View {
        if let value, !value.isEmpty { row(title, value) }
    }

    var body: some View {
        NavigationView {
            Group {
                if isPackage {
                    packagePage(showsDone: true)
                } else {
                    taskPage
                }
            }
        }
        .onAppear(perform: loadPackageFacts)
    }

    private var taskPage: some View {
        Form {
            Section {
                HStack(alignment: .center, spacing: 14) {
                    AppArtworkView(urlString: item.artworkUrl, size: 64)
                        .equatable()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.displayName)
                            .font(.body.weight(.medium))
                            .lineLimit(2)
                        Text(verbatim: "v\(item.version) · \(Formatters.bytes(item.fileSize))")
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 4)
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                    Text("已完成")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.green)
                Button {
                    dismiss()
                    onViewApp()
                } label: {
                    Label("查看应用详情", systemImage: "arrow.up.forward.square")
                        .foregroundColor(.primary)
                }
            }
            Section("任务信息") {
                HStack {
                    Text("客户端")
                    Spacer(minLength: 16)
                    HStack(spacing: 6) {
                        Image(systemName: item.platform.systemImageName)
                            .font(.footnote.weight(.medium))
                        Text(clientName)
                    }
                    .foregroundColor(.secondary)
                }
                row("添加时间", Date(timeIntervalSince1970: TimeInterval(item.downloadedAtUnix))
                    .formatted(date: .abbreviated, time: .shortened))
                row("大小", Formatters.bytes(item.fileSize))
                row("包内版本", item.version)
                optionalRow("构建号", item.buildVersion)
                optionalRow("商店版本 ID", item.externalVersionId)
                optionalRow("Apple 账号", item.appleId)
            }
            if item.packageFormat == .ipa {
                Section {
                    row("适用设备", devicesText)
                    optionalRow("编译 SDK", sdkText)
                    optionalRow("Xcode 版本", xcodeText)
                    NavigationLink {
                        packagePage(showsDone: false)
                    } label: {
                        Label("安装包信息", systemImage: "info.circle")
                    }
                }
            }
            Section {
                Button {
                    dismiss()
                    onExport()
                } label: {
                    Label("导出文件", systemImage: "square.and.arrow.up")
                        .foregroundColor(.primary)
                }
            }
        }
        .navigationTitle("任务详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
    }

    private func packagePage(showsDone: Bool) -> some View {
        Form {
            Section("概览") {
                HStack {
                    Text("客户端")
                    Spacer(minLength: 16)
                    HStack(spacing: 6) {
                        Image(systemName: item.platform.systemImageName)
                            .font(.footnote.weight(.medium))
                        Text(clientName)
                    }
                    .foregroundColor(.secondary)
                }
                row("Bundle ID", item.bundleId)
                row("版本", item.version)
                optionalRow("构建号", item.buildVersion)
                optionalRow("商店版本 ID", item.externalVersionId)
                optionalRow("最低系统", minimumOSText)
                optionalRow("编译 SDK", sdkText)
                optionalRow("Xcode 版本", xcodeText)
                row("适用设备", devicesText)
            }
            Section("文件") {
                row("文件", (item.filePath as NSString).lastPathComponent)
                row("大小", Formatters.bytes(item.fileSize))
                row("格式", item.packageFormat == .pkg ? "PKG" : "IPA")
                row("签名票据", item.hasSinf ? "有 (SINF)" : "无")
                if let entryCount { row("包内文件", "\(entryCount)") }
                row("路径", item.filePath)
            }
        }
        .navigationTitle("安装包信息")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    // MARK: Package facts from the IPA's Info.plist

    private var devicesText: String {
        let family = (plist["UIDeviceFamily"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
        var names: [String] = []
        if family.contains(1) { names.append("iPhone") }
        if family.contains(2) { names.append("iPad") }
        if family.contains(3) { names.append("Apple TV") }
        if family.contains(4) { names.append("Apple Watch") }
        if family.contains(7) { names.append("Apple Vision") }
        if names.isEmpty { return item.platform.localizedTitle }
        return names.joined(separator: " 和 ")
    }

    private var sdkText: String? {
        guard let sdk = plist["DTSDKName"] as? String, !sdk.isEmpty else { return nil }
        let digits = sdk.drop { !$0.isNumber }
        let name = digits.isEmpty ? sdk : "\(clientName) \(digits)"
        if let build = plist["DTSDKBuild"] as? String, !build.isEmpty {
            return "\(name) (\(build))"
        }
        return name
    }

    private var xcodeText: String? {
        guard let raw = plist["DTXcode"] as? String, raw.count >= 3,
              raw.allSatisfy(\.isNumber) else { return nil }
        let chars = Array(raw)
        var version = "\(chars[0])\(chars[1]).\(chars[2])"
        if chars.count > 3, chars[3] != "0" { version += ".\(chars[3])" }
        if let build = plist["DTXcodeBuild"] as? String, !build.isEmpty {
            return "Xcode \(version) (\(build))"
        }
        return "Xcode \(version)"
    }

    private var minimumOSText: String? {
        guard let version = plist["MinimumOSVersion"] as? String, !version.isEmpty else { return nil }
        return "\(clientName) \(version)"
    }

    private func loadPackageFacts() {
        guard item.packageFormat == .ipa else { return }
        let url = URL(fileURLWithPath: item.filePath)
        DispatchQueue.global(qos: .userInitiated).async {
            let facts = PackagePlistReader.infoPlist(at: url)
            let count = ZipInspector.entries(of: url).count
            DispatchQueue.main.async {
                plist = facts
                entryCount = count
            }
        }
    }
}

/// Task-detail sheet for a still-running/paused task: same header and
/// 任务信息 shape, with the live stage instead of the package rows.
private struct ActiveTaskDetailSheet: View {
    @ObservedObject var task: ActiveDownloadTask
    @Environment(\.dismiss) private var dismiss

    private var clientName: String {
        switch task.platform {
        case .iphone, .ipad: return "iOS"
        case .appletv: return "tvOS"
        case .macos: return "macOS"
        case .visionos: return "visionOS"
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
            Spacer(minLength: 16)
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack(alignment: .center, spacing: 14) {
                        AppArtworkView(urlString: task.artworkUrl, size: 64)
                            .equatable()
                        VStack(alignment: .leading, spacing: 4) {
                            Text(task.appName)
                                .font(.body.weight(.medium))
                                .lineLimit(2)
                            Text(verbatim: task.versionLabel)
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 4)
                    Text(task.stageText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(task.failureMessage == nil ? .secondary : .red)
                }
                Section("任务信息") {
                    HStack {
                        Text("客户端")
                        Spacer(minLength: 16)
                        HStack(spacing: 6) {
                            Image(systemName: task.platform.systemImageName)
                                .font(.footnote.weight(.medium))
                            Text(clientName)
                        }
                        .foregroundColor(.secondary)
                    }
                    row("状态", task.stageText)
                    if let total = task.displayedTotalBytes, total > 0 {
                        row("已下载", "\(Formatters.bytes(task.displayedBytes)) / \(Formatters.bytes(total))")
                    } else if task.displayedBytes > 0 {
                        row("已下载", Formatters.bytes(task.displayedBytes))
                    }
                    if let vid = task.externalVersionId ?? task.resolvedExternalVersionId, !vid.isEmpty {
                        row("商店版本 ID", vid)
                    }
                    row("Bundle ID", task.bundleId)
                    if !task.accountLabel.isEmpty {
                        row("Apple 账号", task.accountLabel)
                    }
                    if let failure = task.failureMessage {
                        row("未完成原因", failure)
                    }
                }
            }
            .navigationTitle("任务详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

/// Reads `Payload/*.app/Info.plist` out of an IPA (ZIP central directory,
/// stored/deflate entries only) for the package build rows.
private enum PackagePlistReader {
    static func infoPlist(at url: URL) -> [String: Any] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [:] }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize > 22 else { return [:] }
        let tailLength = Swift.min(fileSize, 65_557)
        try? handle.seek(toOffset: fileSize - tailLength)
        guard let tail = try? handle.read(upToCount: Int(tailLength)), tail.count >= 22 else { return [:] }
        var eocd: Int? = nil
        for i in stride(from: tail.count - 22, through: 0, by: -1) {
            if tail[i] == 0x50, tail[i + 1] == 0x4B, tail[i + 2] == 0x05, tail[i + 3] == 0x06 {
                eocd = i
                break
            }
        }
        guard let eocd else { return [:] }
        func u16(_ d: Data, _ o: Int) -> Int { Int(d[o]) | (Int(d[o + 1]) << 8) }
        func u32(_ d: Data, _ o: Int) -> UInt64 {
            UInt64(d[o]) | (UInt64(d[o + 1]) << 8) | (UInt64(d[o + 2]) << 16) | (UInt64(d[o + 3]) << 24)
        }
        let cdSize = u32(tail, eocd + 12)
        let cdOffset = u32(tail, eocd + 16)
        guard cdSize > 0, cdSize < 64 * 1024 * 1024 else { return [:] }
        try? handle.seek(toOffset: cdOffset)
        guard let cd = try? handle.read(upToCount: Int(cdSize)) else { return [:] }
        var pos = 0
        while pos + 46 <= cd.count {
            guard cd[pos] == 0x50, cd[pos + 1] == 0x4B, cd[pos + 2] == 0x01, cd[pos + 3] == 0x02 else { break }
            let method = u16(cd, pos + 10)
            let compressed = u32(cd, pos + 20)
            let uncompressed = u32(cd, pos + 24)
            let nameLength = u16(cd, pos + 28)
            let extraLength = u16(cd, pos + 30)
            let commentLength = u16(cd, pos + 32)
            let localOffset = u32(cd, pos + 42)
            let nameStart = pos + 46
            guard nameStart + nameLength <= cd.count else { break }
            let name = String(data: cd.subdata(in: nameStart..<(nameStart + nameLength)), encoding: .utf8) ?? ""
            let parts = name.split(separator: "/")
            if parts.count == 3, parts[0] == "Payload", parts[1].hasSuffix(".app"),
               parts[2] == "Info.plist",
               let data = entryData(handle: handle, method: method,
                                    compressed: Int(compressed), uncompressed: Int(uncompressed),
                                    localOffset: localOffset),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
               let dict = plist as? [String: Any] {
                return dict
            }
            pos = nameStart + nameLength + extraLength + commentLength
        }
        return [:]
    }

    private static func entryData(handle: FileHandle, method: Int,
                                  compressed: Int, uncompressed: Int,
                                  localOffset: UInt64) -> Data? {
        guard compressed > 0, uncompressed > 0, uncompressed < 16 * 1024 * 1024 else { return nil }
        try? handle.seek(toOffset: localOffset)
        guard let header = try? handle.read(upToCount: 30), header.count == 30,
              header[0] == 0x50, header[1] == 0x4B, header[2] == 0x03, header[3] == 0x04
        else { return nil }
        func u16(_ d: Data, _ o: Int) -> Int { Int(d[o]) | (Int(d[o + 1]) << 8) }
        let nameLength = u16(header, 26)
        let extraLength = u16(header, 28)
        try? handle.seek(toOffset: localOffset + 30 + UInt64(nameLength + extraLength))
        guard let raw = try? handle.read(upToCount: compressed), raw.count == compressed else { return nil }
        switch method {
        case 0:
            return raw
        case 8:
            var output = Data(count: uncompressed)
            let decoded = output.withUnsafeMutableBytes { dst -> Int in
                guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return raw.withUnsafeBytes { src -> Int in
                    guard let srcBase = src.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                    return compression_decode_buffer(
                        dstBase, uncompressed, srcBase, raw.count, nil, COMPRESSION_ZLIB
                    )
                }
            }
            guard decoded == uncompressed else { return nil }
            return output
        default:
            return nil
        }
    }
}
