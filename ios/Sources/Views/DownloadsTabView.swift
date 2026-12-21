import SwiftUI

@MainActor
private final class ShareSheetPresenter: ObservableObject {
    @Published var item: ShareItem?

    func present(filePath: String) {
        item = ShareItem(url: URL(fileURLWithPath: filePath))
    }
}

struct DownloadsTabView: View {
    @EnvironmentObject private var store: AppStoreModel
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var otaManager: OtaInstallManager

    @StateObject private var sharePresenter = ShareSheetPresenter()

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
                        if otaManager.hasActiveSession {
                            Section(L10n.tr("downloads.ota.section")) {
                                ForEach(otaManager.sessions) { session in
                                    OtaSessionStatusCard(
                                        sessionState: session,
                                        otaManager: otaManager
                                    )
                                }
                            }
                        }

                        if !downloads.activeDownloads.isEmpty {
                            Section(L10n.fmt("downloads.active.section", downloads.activeDownloads.count)) {
                                ForEach(downloads.activeDownloads) { task in
                                    ActiveDownloadRow(
                                        task: task,
                                        isDifferentFromActiveAccount: store.account?.id != task.accountId,
                                        store: store
                                    )
                                }
                            }
                        }

                        Section(L10n.fmt("downloads.completed.section_packages", downloads.completedDownloads.count)) {
                            if downloads.completedDownloads.isEmpty {
                                Text(L10n.tr("downloads.completed.empty_row"))
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            } else {
                                ForEach(downloads.completedDownloads, id: \.id) { item in
                                    CompletedIpaRow(
                                        item: item,
                                        isTrollStoreAvailable: otaManager.isTrollStoreAvailable,
                                        store: store,
                                        otaManager: otaManager,
                                        sharePresenter: sharePresenter
                                    )
                                    .equatable()
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button(role: .destructive) {
                                            store.deleteCompletedDownload(item)
                                        } label: {
                                            Label(L10n.tr("common.delete"), systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .refreshable {
                        await store.refreshDownloadsAndCacheAsync()
                        otaManager.refreshCapabilities()
                    }
                }
            }
            .navigationTitle(L10n.tr("downloads.nav_title"))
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
        .padding(.vertical, 4)
    }

    private var standardHeader: some View {
        HStack(alignment: .top, spacing: 10) {
            AppArtworkView(urlString: task.artworkUrl, size: 48)
                .equatable()

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 8) {
                    Text(task.appName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 4)

                    if !task.isResumable {
                        controlButtons
                    }
                }

                HStack(spacing: 5) {
                    PlatformBadgePill(
                        platform: task.platform,
                        packageFormat: task.platform == .macos ? .pkg : .ipa
                    )
                    .equatable()
                    .layoutPriority(1)

                    accountBadgeView
                }

                HStack(spacing: 4) {
                    Text(task.bundleId)
                        .font(.system(.caption2, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: "·")
                        .font(.caption2)
                    Text(verbatim: task.versionLabel)
                        .font(.caption2.monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                }
                .foregroundColor(.secondary)
            }
        }
    }

    private var accessibilityHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                AppArtworkView(urlString: task.artworkUrl, size: 46)
                    .equatable()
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
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let item: FfiDownloadedIpa
    let isTrollStoreAvailable: Bool
    let store: AppStoreModel
    let otaManager: OtaInstallManager
    let sharePresenter: ShareSheetPresenter

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item
            && lhs.isTrollStoreAvailable == rhs.isTrollStoreAvailable
            && lhs.store === rhs.store
            && lhs.otaManager === rhs.otaManager
            && lhs.sharePresenter === rhs.sharePresenter
    }

    private var canInstallLocally: Bool {
        item.supportsLocalIosInstall && item.packageFormat == .ipa
    }

    private var isWideLayout: Bool {
        horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize
    }

    private var nonIosExportHint: String {
        if item.packageFormat == .pkg || item.platform == .macos {
            return L10n.tr("downloads.row.non_ios_hint_pkg")
        }
        let platTitle = item.platform.localizedTitle
        return L10n.fmt("downloads.row.non_ios_hint_ipa", platTitle)
    }

    private var completedMetadataSummary: String {
        var parts = [
            "v\(item.version)",
            Formatters.bytes(item.fileSize),
        ]
        if let appleId = item.appleId, !appleId.isEmpty {
            parts.append(appleId)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isWideLayout {
                HStack(alignment: .center, spacing: 14) {
                    packageHeaderContent
                    Spacer(minLength: 12)
                    wideActionControls
                }
            } else {
                packageHeaderContent

                if !canInstallLocally {
                    Text(nonIosExportHint)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                compactActionControls
            }

            if isWideLayout && !canInstallLocally {
                Text(nonIosExportHint)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private var packageHeaderContent: some View {
        HStack(alignment: .top, spacing: 12) {
            AppArtworkView(urlString: item.artworkUrl, size: 52)
                .equatable()

            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    PlatformBadgePill(
                        platform: item.platform,
                        packageFormat: item.packageFormat
                    )
                    .equatable()

                    if item.hasSinf {
                        Text(L10n.tr("downloads.badge.sinf"))
                            .font(.caption2.weight(.bold))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.blue.opacity(0.16))
                            .foregroundColor(.blue)
                            .clipShape(Capsule())
                    }
                }

                Text(item.bundleId)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(verbatim: completedMetadataSummary)
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
            }
        }
    }

    @ViewBuilder
    private var wideActionControls: some View {
        HStack(spacing: 8) {
            if canInstallLocally {
                Button {
                    otaManager.startLoopbackOtaInstall(ipa: item, core: store.core)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.app.fill")
                        Text(L10n.tr("downloads.row.install_ota"))
                            .lineLimit(1)
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)

                if isTrollStoreAvailable {
                    Button {
                        otaManager.installViaTrollStore(ipa: item, core: store.core)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "bolt.shield.fill")
                            Text(L10n.tr("downloads.row.install_trollstore"))
                                .lineLimit(1)
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 4)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .tint(.purple)
                }

                exportButton(fullWidth: false)
            } else {
                Button {} label: {
                    HStack(spacing: 5) {
                        Image(systemName: "iphone.slash")
                        Text(L10n.tr("downloads.row.install_disabled"))
                            .lineLimit(1)
                    }
                    .font(.caption)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .disabled(true)

                Button {
                    sharePresenter.present(filePath: item.filePath)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "square.and.arrow.up")
                        Text(L10n.tr("downloads.row.export_share"))
                            .lineLimit(1)
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var compactActionControls: some View {
        if canInstallLocally {
            VStack(spacing: 8) {
                AdaptivePairStack(spacing: 8) {
                    Button {
                        otaManager.startLoopbackOtaInstall(ipa: item, core: store.core)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down.app.fill")
                            Text(L10n.tr("downloads.row.install_ota"))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                } second: {
                    if isTrollStoreAvailable {
                        Button {
                            otaManager.installViaTrollStore(ipa: item, core: store.core)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "bolt.shield.fill")
                                Text(L10n.tr("downloads.row.install_trollstore"))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .tint(.purple)
                    } else {
                        exportButton(fullWidth: false)
                    }
                }

                if isTrollStoreAvailable {
                    exportButton(fullWidth: true)
                }
            }
        } else {
            AdaptivePairStack(spacing: 8) {
                Button {} label: {
                    HStack(spacing: 5) {
                        Image(systemName: "iphone.slash")
                        Text(L10n.tr("downloads.row.install_disabled"))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .font(.caption)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .disabled(true)
            } second: {
                Button {
                    sharePresenter.present(filePath: item.filePath)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "square.and.arrow.up")
                        Text(L10n.tr("downloads.row.export_share"))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }
        }
    }

    private func exportButton(fullWidth: Bool) -> some View {
        Button {
            sharePresenter.present(filePath: item.filePath)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "square.and.arrow.up")
                Text(L10n.tr(fullWidth ? "downloads.row.export_share" : "downloads.row.export"))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .font(.caption.weight(.medium))
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .padding(.horizontal, fullWidth ? 0 : 4)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .fixedSize(horizontal: !fullWidth, vertical: false)
    }
}
