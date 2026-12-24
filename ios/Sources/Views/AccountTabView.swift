import PhotosUI
import SwiftUI
import UIKit

private enum AccountSheetModal: Identifiable {
    case addAccount
    case editAlias(FfiAccountInfo)

    var id: String {
        switch self {
        case .addAccount:
            return "addAccount"
        case let .editAlias(acct):
            return "editAlias-\(acct.id)"
        }
    }
}

enum ProfileAliasValidator {
    /// Mirrors `ipatool_core::model::ProfileAlias::new` and cross-account uniqueness checks
    /// so invalid or conflicting aliases fail immediately inline before running SAP/2FA.
    static func validateLoginAlias(
        rawAlias: String,
        loginEmail: String,
        existingAccounts: [FfiAccountInfo]
    ) -> String? {
        let trimmed = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let bytes: [UInt8] = trimmed.utf8.map { byte in
            (byte >= 0x41 && byte <= 0x5A) ? (byte + 32) : byte
        }
        if bytes.isEmpty || bytes.count > 32 {
            return L10n.tr("account.alias.error.length")
        }
        if bytes.contains(0x40) {
            return L10n.tr("account.alias.error.at_sign")
        }
        let isLowerOrDigit: (UInt8) -> Bool = { b in
            (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
        }
        if !isLowerOrDigit(bytes[0]) {
            return L10n.tr("account.alias.error.start_char")
        }
        let validBody = bytes.dropFirst().allSatisfy { b in
            isLowerOrDigit(b) || b == 0x2E || b == 0x5F || b == 0x2D
        }
        if !validBody {
            return L10n.tr("account.alias.error.chars")
        }
        if bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
            return L10n.tr("account.alias.error.digits_only")
        }
        let lower = String(decoding: bytes, as: UTF8.self)
        if lower == "all" || lower == "default" {
            return L10n.fmt("account.alias.error.reserved", lower)
        }

        let cleanEmail = loginEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        if let conflict = existingAccounts.first(where: { acct in
            guard let existing = acct.alias else { return false }
            return existing.caseInsensitiveCompare(lower) == .orderedSame
                && acct.email.caseInsensitiveCompare(cleanEmail) != .orderedSame
        }) {
            return L10n.fmt("account.alias.error.conflict", lower, conflict.email)
        }
        return nil
    }
}

@MainActor
private final class AccountSignInController: ObservableObject {
    enum Step: Equatable {
        case credentials
        case twoFactor
        case aliasRetry(accountId: String, email: String)
    }

    @Published var email: String = ""
    @Published var password: String = ""
    @Published var aliasInput: String = ""
    @Published var twoFactorCode: String = ""
    @Published var step: Step = .credentials
    @Published var isSubmitting: Bool = false
    @Published var isFirstTimeCacheDownload: Bool = false
    @Published var errorMessage: String?

    var isAwaitingAliasRetry: Bool {
        if case .aliasRetry = step { return true }
        return false
    }

    func reset() {
        email = ""
        password = ""
        aliasInput = ""
        twoFactorCode = ""
        step = .credentials
        isSubmitting = false
        isFirstTimeCacheDownload = false
        errorMessage = nil
    }

    func cancelTwoFactor() {
        step = .credentials
        twoFactorCode = ""
        errorMessage = nil
    }

    func submitCredentials(store: AppStoreModel, onCompleted: @escaping () -> Void) {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !password.isEmpty else { return }

        if let validationError = ProfileAliasValidator.validateLoginAlias(
            rawAlias: aliasInput,
            loginEmail: trimmedEmail,
            existingAccounts: store.accounts
        ) {
            errorMessage = validationError
            return
        }

        isFirstTimeCacheDownload = (store.cacheBytes == 0)
        isSubmitting = true
        errorMessage = nil

        Task {
            do {
                try await store.signIn(email: trimmedEmail, password: password, authCode: nil)
                isSubmitting = false
                isFirstTimeCacheDownload = false
                password = ""
                completeOptionalAlias(store: store, signedInEmail: trimmedEmail, onCompleted: onCompleted)
            } catch FfiError.AuthCodeRequired {
                isSubmitting = false
                isFirstTimeCacheDownload = false
                twoFactorCode = ""
                errorMessage = nil
                step = .twoFactor
            } catch {
                isSubmitting = false
                isFirstTimeCacheDownload = false
                errorMessage = Formatters.friendlyError(error)
            }
        }
    }

    func submitTwoFactor(store: AppStoreModel, onCompleted: @escaping () -> Void) {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !code.isEmpty else { return }

        isFirstTimeCacheDownload = (store.cacheBytes == 0)
        isSubmitting = true
        errorMessage = nil

        Task {
            do {
                try await store.signIn(email: trimmedEmail, password: password, authCode: code)
                isSubmitting = false
                isFirstTimeCacheDownload = false
                password = ""
                twoFactorCode = ""
                completeOptionalAlias(store: store, signedInEmail: trimmedEmail, onCompleted: onCompleted)
            } catch {
                isSubmitting = false
                isFirstTimeCacheDownload = false
                errorMessage = Formatters.friendlyError(error)
            }
        }
    }

    func retrySaveAlias(store: AppStoreModel, onCompleted: @escaping () -> Void) {
        guard case let .aliasRetry(accountId, _) = step else { return }
        errorMessage = nil
        do {
            try store.setAccountAlias(id: accountId, alias: aliasInput)
            reset()
            onCompleted()
        } catch {
            errorMessage = Formatters.friendlyError(error)
        }
    }

    func skipAliasAndFinish(onCompleted: @escaping () -> Void) {
        reset()
        onCompleted()
    }

    private func completeOptionalAlias(
        store: AppStoreModel,
        signedInEmail: String,
        onCompleted: @escaping () -> Void
    ) {
        let wantedAlias = aliasInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wantedAlias.isEmpty, let signedInId = store.account?.id else {
            reset()
            onCompleted()
            return
        }
        do {
            try store.setAccountAlias(id: signedInId, alias: wantedAlias)
            reset()
            onCompleted()
        } catch {
            step = .aliasRetry(accountId: signedInId, email: signedInEmail)
            errorMessage = Formatters.friendlyError(error)
        }
    }
}

struct AccountTabView: View {
    @EnvironmentObject private var store: AppStoreModel
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var updateChecker: AppUpdateChecker
    @EnvironmentObject private var otaManager: OtaInstallManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @StateObject private var initialSignIn = AccountSignInController()
    @State private var activeSheet: AccountSheetModal?
    @State private var showAvatarPicker: Bool = false
    /// Custom avatar for `avatarAccountId` only; reloaded whenever the active account changes
    /// so switching accounts switches the avatar with it.
    @State private var avatarImage: UIImage?
    @State private var avatarAccountId: String?
    @AppStorage("proModeEnabled") private var proModeEnabled = false
    @AppStorage("appLockEnabled") private var appLockEnabled = false

    var body: some View {
        AdaptiveNavigationContainer {
            accountListWithAboutNavigation
        }
    }

    @ViewBuilder
    private var accountListWithAboutNavigation: some View {
        let baseList = List {
            if initialSignIn.isAwaitingAliasRetry {
                AccountSignInSectionView(
                    controller: initialSignIn,
                    isAddSheet: false,
                    onCompleted: {}
                )
            }

            if let account = store.account {
                signedInSection(account)
            } else if !store.accounts.isEmpty {
                allAccountsSection(activeId: nil)
            } else if !initialSignIn.isAwaitingAliasRetry {
                AccountSignInSectionView(
                    controller: initialSignIn,
                    isAddSheet: false,
                    onCompleted: {}
                )
            }

            settingsSection

            if store.account != nil {
                signOutSection
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(L10n.tr("account.nav_title"))
        .sheet(item: $activeSheet) { modal in
            switch modal {
            case .addAccount:
                AddAccountSheetView()
                    .environmentObject(store)
            case let .editAlias(targetAccount):
                EditAliasSheetView(targetAccount: targetAccount)
                    .environmentObject(store)
            }
        }
        .onAppear {
            reloadAvatarForCurrentAccount()
        }
        .onChange(of: store.account?.id) { _ in
            reloadAvatarForCurrentAccount()
        }

        if #available(iOS 16.0, *) {
            baseList.navigationDestination(isPresented: $store.shouldOpenAbout) {
                AboutView()
            }
        } else {
            baseList.background(
                NavigationLink(
                    destination: LazyView(AboutView()),
                    isActive: $store.shouldOpenAbout,
                    label: { EmptyView() }
                )
                .hidden()
            )
        }
    }

    private func signedInSection(_ account: FfiAccountInfo) -> some View {
        Section {
            HStack(alignment: .center, spacing: 16) {
                Button {
                    showAvatarPicker = true
                } label: {
                    ZStack(alignment: .bottomTrailing) {
                        profileAvatar(for: account, size: 68)
                        Image(systemName: "camera.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 22, height: 22)
                            .background(Color.accentColor, in: Circle())
                            .overlay(Circle().stroke(Color(UIColor.systemBackground), lineWidth: 2))
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("account.avatar.change_button"))
                .contextMenu {
                    avatarMenuItems(for: account)
                }
                // Anchored on the avatar button (not the List) so the iOS 15 sheet
                // fallback does not compete with the List's own `.sheet(item:)`.
                .modifier(
                    AccountAvatarPickerModifier(isPresented: $showAvatarPicker) { picked in
                        savePickedAvatar(picked)
                    }
                )
                VStack(alignment: .leading, spacing: 4) {
                    Text(account.name.isEmpty ? account.email : account.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Text(account.email)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(
                        L10n.fmt(
                            "account.signed_in.storefront_region_value",
                            account.countryCode.uppercased()
                        )
                    )
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                }
                Spacer(minLength: 4)
                Text(L10n.tr("account.signed_in.active_badge"))
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.16), in: Capsule())
                    .foregroundColor(.green)
            }
            .padding(.vertical, 8)

            NavigationLink {
                List {
                    allAccountsSection(activeId: account.id)
                }
                .listStyle(.insetGrouped)
                .navigationTitle(L10n.tr("account.accounts.switch_title"))
                .navigationBarTitleDisplayMode(.inline)
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "person.2")
                        .font(.body)
                        .frame(width: 26)
                    Text(L10n.tr("account.accounts.switch_title"))
                        .foregroundColor(.primary)
                    Spacer()
                    Text("\(max(store.accounts.count - 1, 0))")
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 4)
            }

            Button {
                activeSheet = .addAccount
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "plus")
                        .font(.body.weight(.medium))
                        .frame(width: 26)
                    Text(L10n.tr("account.accounts.add_button"))
                        .foregroundColor(.primary)
                    Spacer()
                }
                .padding(.vertical, 4)
            }

            Button {
                activeSheet = .editAlias(account)
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "tag")
                        .font(.body)
                        .frame(width: 26)
                    Text(L10n.tr("account.signed_in.alias"))
                        .foregroundColor(.primary)
                    Spacer()
                    Text(account.alias ?? L10n.tr("account.signed_in.alias_none"))
                        .font(
                            account.alias != nil
                                ? .system(.subheadline, design: .monospaced)
                                : .subheadline
                        )
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                }
                .padding(.vertical, 4)
            }

            Menu {
                avatarMenuItems(for: account)
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "person.crop.circle")
                        .font(.body)
                        .frame(width: 26)
                    Text(L10n.tr("account.avatar.title"))
                        .foregroundColor(.primary)
                    Spacer()
                    Text(
                        hasCustomAvatar(for: account)
                            ? L10n.tr("account.avatar.custom_value")
                            : L10n.tr("account.avatar.default_value")
                    )
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
        }
    }

    @ViewBuilder
    private func avatarMenuItems(for account: FfiAccountInfo) -> some View {
        Button {
            showAvatarPicker = true
        } label: {
            Label(L10n.tr("account.avatar.change_button"), systemImage: "photo")
        }
        if hasCustomAvatar(for: account) {
            Button(role: .destructive) {
                restoreDefaultAvatar(for: account)
            } label: {
                Label(
                    L10n.tr("account.avatar.restore_button"),
                    systemImage: "person.crop.circle.badge.xmark"
                )
            }
        }
    }

    private func hasCustomAvatar(for account: FfiAccountInfo) -> Bool {
        avatarAccountId == account.id && avatarImage != nil
    }

    private func reloadAvatarForCurrentAccount() {
        guard let account = store.account else {
            avatarImage = nil
            avatarAccountId = nil
            return
        }
        avatarAccountId = account.id
        avatarImage = AccountAvatarStore.loadImage(accountId: account.id)
    }

    private func savePickedAvatar(_ picked: UIImage) {
        guard let account = store.account else { return }
        guard let saved = AccountAvatarStore.save(picked, accountId: account.id) else {
            store.toast.show(
                L10n.tr("account.avatar.save_failed"),
                systemImage: "exclamationmark.triangle"
            )
            return
        }
        avatarAccountId = account.id
        avatarImage = saved
        store.toast.show(
            L10n.tr("account.avatar.updated"),
            systemImage: "checkmark.circle.fill"
        )
    }

    private func restoreDefaultAvatar(for account: FfiAccountInfo) {
        AccountAvatarStore.remove(accountId: account.id)
        if avatarAccountId == account.id {
            avatarImage = nil
        }
        store.toast.show(
            L10n.tr("account.avatar.restored"),
            systemImage: "person.crop.circle"
        )
    }

    private var signOutSection: some View {
        Section {
            Button(role: .destructive) {
                store.signOut()
            } label: {
                Text(L10n.tr("account.signed_in.sign_out"))
                    .font(.body.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
        }
    }

    private func profileAvatar(for account: FfiAccountInfo, size: CGFloat = 42) -> some View {
        let initial = account.name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .first
            .map { String($0).uppercased() }
        return ZStack {
            Circle()
                .fill(Color.accentColor.opacity(0.14))
            if hasCustomAvatar(for: account), let avatarImage {
                Image(uiImage: avatarImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else if let initial, !initial.isEmpty {
                Text(initial)
                    .font(.headline.weight(.semibold))
                    .foregroundColor(.accentColor)
            } else {
                Image(systemName: "person.fill")
                    .font(.body.weight(.semibold))
                    .foregroundColor(.accentColor)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func allAccountsSection(activeId: String?) -> some View {
        Section {
            ForEach(store.accounts, id: \.id) { item in
                let isActive = (activeId != nil) ? (item.id == activeId) : item.active
                Button {
                    if !isActive {
                        store.switchAccount(id: item.id)
                    }
                } label: {
                    HStack(spacing: 10) {
                        if let flag = Formatters.renderableFlagEmoji(for: item.countryCode) {
                            Text(flag)
                                .font(.title3)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            AdaptivePairStack(spacing: 6) {
                                HStack(spacing: 6) {
                                    if let alias = item.alias, !alias.isEmpty {
                                        Text(alias)
                                            .font(.system(.caption, design: .monospaced).weight(.bold))
                                            .lineLimit(1)
                                            .fixedSize()
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(Color.accentColor.opacity(0.15))
                                            .foregroundColor(.accentColor)
                                            .clipShape(Capsule())
                                    }

                                    Text(item.countryCode)
                                        .font(.caption2.weight(.semibold))
                                        .lineLimit(1)
                                        .fixedSize()
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(Color.secondary.opacity(0.14))
                                        .foregroundColor(.secondary)
                                        .clipShape(Capsule())
                                }
                            } second: {
                                if !item.name.isEmpty && item.name != item.email {
                                    Text(item.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                }
                            }

                            Text(item.email)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer(minLength: 4)

                        if isActive {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                                .font(.body)
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        store.removeAccount(id: item.id)
                    } label: {
                        Label(L10n.tr("account.accounts.remove_action"), systemImage: "trash")
                    }

                    Button {
                        activeSheet = .editAlias(item)
                    } label: {
                        Label(L10n.tr("account.accounts.alias_action"), systemImage: "tag")
                    }
                    .tint(.indigo)
                }
            }

            Button {
                activeSheet = .addAccount
            } label: {
                Label(L10n.tr("account.accounts.add_button"), systemImage: "person.badge.plus")
            }
        } header: {
            Text(L10n.fmt("account.accounts.section", store.accounts.count))
        } footer: {
            Text(L10n.tr("account.accounts.footer"))
        }
    }

    private var installModeSummary: String {
        otaManager.installMode == .automatic
            ? L10n.tr("account.ota.mode.automatic_short")
            : L10n.tr("account.ota.mode.offline_short")
    }

    private var settingsSection: some View {
        Section {
            Button {
                store.selectedTab = .library
            } label: {
                settingsRowLabel(
                    title: L10n.tr("tab.library"),
                    value: nil,
                    icon: "bag.fill",
                    color: .purple
                )
            }

            Button {
                store.selectedTab = .downloads
            } label: {
                settingsRowLabel(
                    title: L10n.tr("tab.downloads"),
                    value: downloads.activeDownloads.isEmpty
                        ? nil
                        : "\(downloads.activeDownloads.count)",
                    icon: "arrow.down.circle.fill",
                    color: .blue
                )
            }

            if proModeEnabled {
                NavigationLink {
                    LazyView(PackagesView())
                } label: {
                    settingsRowLabel(
                        title: Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "应用包" : "Packages",
                        value: nil,
                        icon: "shippingbox.fill",
                        color: .orange
                    )
                }
            }

            NavigationLink {
                LazyView(WiFiTransferView())
            } label: {
                settingsRowLabel(
                    title: Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "Wi-Fi 传输" : "Wi-Fi Transfer",
                    value: nil,
                    icon: "wifi",
                    color: .teal
                )
            }

            NavigationLink {
                LazyView(TestFlightView())
            } label: {
                settingsRowLabel(
                    title: "TestFlight",
                    value: nil,
                    icon: "paperplane.fill",
                    color: .blue
                )
            }

            Toggle(isOn: $proModeEnabled) {
                settingsRowLabel(
                    title: Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "专业模式" : "Pro Mode",
                    value: nil,
                    icon: "wrench.and.screwdriver.fill",
                    color: .indigo
                )
            }

            Toggle(isOn: $appLockEnabled) {
                settingsRowLabel(
                    title: Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "应用锁" : "App Lock",
                    value: nil,
                    icon: "lock.fill",
                    color: .green
                )
            }

            NavigationLink {
                LazyView(InstallSettingsView())
            } label: {
                settingsRowLabel(
                    title: L10n.tr("account.ota.section"),
                    value: installModeSummary,
                    icon: "antenna.radiowaves.left.and.right",
                    color: .blue
                )
            }

            NavigationLink {
                LazyView(StorageSettingsView())
            } label: {
                settingsRowLabel(
                    title: L10n.tr("account.storage.nav_title"),
                    value: Formatters.bytes(downloads.cacheBytes),
                    icon: "internaldrive",
                    color: .orange
                )
            }

            NavigationLink {
                LazyView(DiagnosticsSettingsView())
            } label: {
                settingsRowLabel(
                    title: L10n.tr("account.diagnostics.nav_title"),
                    value: nil,
                    icon: "wrench.and.screwdriver",
                    color: .indigo
                )
            }

            Button {
                store.shouldOpenAbout = true
            } label: {
                HStack(spacing: 12) {
                    SettingsIconBadge(systemName: "info.circle", color: .gray)
                    Text(L10n.tr("account.about.section"))
                        .foregroundColor(.primary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .layoutPriority(1)
                    Spacer(minLength: 8)
                    if let update = updateChecker.availableUpdate {
                        Text(update.displayTag)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(Color.accentColor, in: Capsule())
                            .fixedSize()
                    } else {
                        Text(appVersion)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                }
            }
        }
    }

    private func settingsRowLabel(
        title: String,
        value: String?,
        icon: String,
        color: Color
    ) -> some View {
        HStack(spacing: 12) {
            SettingsIconBadge(systemName: icon, color: color)
            if let value {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .foregroundColor(.primary)
                        Text(value)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    Spacer(minLength: 4)
                } else if #available(iOS 16.0, *) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            Text(title)
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 8)
                            Text(value)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title)
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Text(value)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    Text(title)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 8)
                    Text(value)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else {
                Text(title)
                    .foregroundColor(.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .layoutPriority(1)
                Spacer(minLength: 8)
            }
        }
    }

    private var appVersion: String {
        let ver = AppUpdateChecker.currentAppVersion
        return ver == "0.0.0" ? "—" : "v\(ver)"
    }

    private func infoRow(title: String, value: String, monospaced: Bool = false) -> some View {
        AdaptiveKeyValueRow(title: title, value: value, monospaced: monospaced)
    }
}

private struct InstallSettingsView: View {
    @EnvironmentObject private var otaManager: OtaInstallManager

    @State private var reflectorUrlDraft: String = ""
    @State private var reflectorUrlError: String?
    @State private var reflectorUrlSaved: Bool = false

    var body: some View {
        Form {
            Section {
                Picker(
                    L10n.tr("account.ota.mode_label"),
                    selection: Binding(
                        get: { otaManager.installMode },
                        set: { otaManager.setInstallMode($0) }
                    )
                ) {
                    Text(L10n.tr("account.ota.mode.automatic"))
                        .tag(OtaInstallMode.automatic)
                    Text(L10n.tr("account.ota.mode.offline_ca"))
                        .tag(OtaInstallMode.offlineLocalCa)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text(L10n.tr("account.ota.mode_label"))
            } footer: {
                Text(
                    otaManager.installMode == .automatic
                        ? L10n.fmt("account.ota.footer_automatic", otaManager.effectiveReflectorBaseUrl)
                        : L10n.tr("account.ota.footer_offline_ca")
                )
            }

            if otaManager.installMode == .automatic {
                Section {
                    HStack(spacing: 8) {
                        TextField(
                            OtaInstallManager.defaultReflectorBaseUrl,
                            text: $reflectorUrlDraft
                        )
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .font(.system(.subheadline, design: .monospaced))
                        .onChange(of: reflectorUrlDraft) { newValue in
                            reflectorUrlError = nil
                            if newValue != otaManager.customReflectorUrl {
                                reflectorUrlSaved = false
                            }
                        }

                        Button(L10n.tr("common.save")) {
                            let err = otaManager.setCustomReflectorUrl(reflectorUrlDraft)
                            reflectorUrlError = err
                            if err == nil {
                                reflectorUrlDraft = otaManager.customReflectorUrl
                                reflectorUrlSaved = true
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if let err = reflectorUrlError {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.red)
                    } else if reflectorUrlSaved {
                        Text(
                            L10n.fmt(
                                "account.ota.reflector_saved",
                                otaManager.effectiveReflectorBaseUrl
                            )
                        )
                        .font(.caption)
                        .foregroundColor(.green)
                    }

                    if !otaManager.customReflectorUrl.isEmpty {
                        Button(L10n.tr("account.ota.reset_default")) {
                            _ = otaManager.setCustomReflectorUrl("")
                            reflectorUrlDraft = ""
                            reflectorUrlError = nil
                            reflectorUrlSaved = true
                        }
                    }
                } header: {
                    Text(L10n.tr("account.ota.reflector_label"))
                } footer: {
                    Text(L10n.tr("account.ota.reflector_footer"))
                }
            }

            Section {
                if otaManager.canEnableTrollStoreSchemeManually {
                    Toggle(
                        L10n.tr("account.environment.trollstore_status"),
                        isOn: Binding(
                            get: { otaManager.manualTrollStoreSchemeEnabled },
                            set: { otaManager.setManualTrollStoreSchemeEnabled($0) }
                        )
                    )
                } else {
                    AdaptiveKeyValueRow(
                        title: L10n.tr("account.environment.trollstore_status"),
                        value: otaManager.isTrollStoreAvailable
                            ? L10n.tr("account.environment.trollstore_ready")
                            : L10n.tr("account.environment.trollstore_not_detected")
                    )
                }
            } footer: {
                if otaManager.canEnableTrollStoreSchemeManually {
                    Text(L10n.tr("account.environment.trollstore_manual_hint"))
                }
            }
        }
        .navigationTitle(L10n.tr("account.ota.section"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            reflectorUrlDraft = otaManager.customReflectorUrl
        }
    }
}

private struct StorageSettingsView: View {
    @EnvironmentObject private var store: AppStoreModel
    @EnvironmentObject private var downloads: DownloadManager

    var body: some View {
        Form {
            Section {
                AdaptiveKeyValueRow(
                    title: L10n.tr("account.environment.purgeable_cache"),
                    value: Formatters.bytes(downloads.cacheBytes)
                )
                AdaptiveKeyValueRow(
                    title: L10n.tr("account.storage.downloaded_packages"),
                    value: "\(downloads.completedDownloads.count)"
                )
            }

            Section {
                Button(role: .destructive) {
                    store.clearAssetCache()
                } label: {
                    HStack {
                        Image(systemName: "trash")
                        Text(L10n.tr("account.environment.clear_cache_button"))
                    }
                }
                .disabled(downloads.hasRunningDownloads || downloads.cacheBytes == 0)
            } footer: {
                Text(
                    downloads.hasRunningDownloads
                        ? L10n.tr("account.environment.clear_cache_busy_hint")
                        : L10n.tr("account.storage.footer")
                )
            }
        }
        .navigationTitle(L10n.tr("account.storage.nav_title"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            store.refreshDownloadsAndCache()
        }
    }
}

struct DiagnosticsSettingsView: View {
    @EnvironmentObject private var store: AppStoreModel
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var otaManager: OtaInstallManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var logLineCount: Int = 0
    @State private var shareItem: ShareItem?

    private func makeSnapshot() -> DiagnosticLogger.EnvironmentSnapshot {
        let reflectorHost: String
        if otaManager.customReflectorUrl.isEmpty {
            reflectorHost = "default (\(URL(string: OtaInstallManager.defaultReflectorBaseUrl)?.host ?? ""))"
        } else {
            reflectorHost = URL(string: otaManager.customReflectorUrl)?.host ?? otaManager.customReflectorUrl
        }
        let trollStoreStatus: String
        if otaManager.isTrollStoreAutoDetected {
            trollStoreStatus = "auto-detected"
        } else if otaManager.isTrollStoreAvailable {
            trollStoreStatus = "manual-enabled"
        } else {
            trollStoreStatus = "unavailable"
        }
        return DiagnosticLogger.EnvironmentSnapshot(
            appVersion: AppUpdateChecker.currentAppVersion,
            buildNumber: AppUpdateChecker.currentBuildNumber,
            activeRegion: store.account?.countryCode,
            accountCount: store.accounts.count,
            installMode: otaManager.installMode.rawValue,
            reflectorHost: reflectorHost,
            trollStoreStatus: trollStoreStatus,
            cacheBytes: downloads.cacheBytes,
            activeDownloadCount: downloads.activeDownloads.count,
            completedDownloadCount: downloads.completedDownloads.count,
            otaCaFingerprint: store.otaCaFingerprint
        )
    }

    var body: some View {
        Form {
            if let account = store.account {
                Section(L10n.tr("account.nav_title")) {
                    copyableRow(
                        title: L10n.tr("account.signed_in.storefront_id"),
                        value: account.storeFront.isEmpty ? "—" : account.storeFront,
                        canCopy: !account.storeFront.isEmpty
                    )
                    copyableRow(
                        title: L10n.tr("account.signed_in.dsid"),
                        value: account.directoryServicesId,
                        canCopy: !account.directoryServicesId.isEmpty
                    )
                }
            }

            Section {
                copyableRow(
                    title: L10n.tr("account.environment.device_guid"),
                    value: store.deviceGuid,
                    canCopy: !store.deviceGuid.isEmpty
                )

                if !store.otaCaFingerprint.isEmpty {
                    copyableRow(
                        title: L10n.tr("account.environment.ota_ca_fingerprint"),
                        value: store.otaCaFingerprint,
                        canCopy: true
                    )
                }

                copyableRow(
                    title: L10n.tr("account.about.engine"),
                    value: L10n.tr("account.about.engine_value"),
                    canCopy: true
                )
            } header: {
                Text(L10n.tr("account.diagnostics.device_section"))
            } footer: {
                Text(L10n.tr("account.diagnostics.footer"))
            }

            Section {
                NavigationLink {
                    LazyView(DiagnosticLogPreviewView(snapshot: makeSnapshot()))
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "doc.text.magnifyingglass", color: .blue)
                        if dynamicTypeSize.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("account.diagnostics.view_logs"))
                                    .foregroundColor(.primary)
                                Text(L10n.fmt("account.diagnostics.log_count", logLineCount))
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                            Spacer(minLength: 4)
                        } else {
                            Text(L10n.tr("account.diagnostics.view_logs"))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .layoutPriority(1)
                            Spacer(minLength: 8)
                            Text(L10n.fmt("account.diagnostics.log_count", logLineCount))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }

                Button {
                    if let fileUrl = DiagnosticLogger.shared.exportTemporaryLogFile(snapshot: makeSnapshot()) {
                        shareItem = ShareItem(url: fileUrl)
                    } else {
                        store.alertMessage = L10n.tr("account.diagnostics.export_failed")
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "square.and.arrow.up", color: .green)
                        Text(L10n.tr("account.diagnostics.export_logs"))
                            .foregroundColor(.primary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                            .layoutPriority(1)
                        Spacer(minLength: 8)
                    }
                }

                Button(role: .destructive) {
                    DiagnosticLogger.shared.clearAll()
                    logLineCount = 0
                    store.toast.show(
                        L10n.tr("account.diagnostics.logs_cleared"),
                        systemImage: "checkmark.circle.fill"
                    )
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "trash", color: .red)
                            .opacity(logLineCount == 0 ? 0.4 : 1.0)
                        Text(L10n.tr("account.diagnostics.clear_logs"))
                    }
                }
                .disabled(logLineCount == 0)
            } header: {
                Text(L10n.tr("account.diagnostics.logs_section"))
            } footer: {
                Text(L10n.tr("account.diagnostics.logs_footer"))
            }
        }
        .navigationTitle(L10n.tr("account.diagnostics.nav_title"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            logLineCount = DiagnosticLogger.shared.totalLineCount()
        }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(items: [item.url])
        }
    }

    @ViewBuilder
    private func copyableRow(title: String, value: String, canCopy: Bool) -> some View {
        if canCopy {
            Button {
                UIPasteboard.general.string = value
                store.toast.show(
                    L10n.fmt("account.diagnostics.copied", title),
                    systemImage: "doc.on.doc"
                )
            } label: {
                AdaptiveKeyValueRow(title: title, value: value, monospaced: true)
                    .foregroundColor(.primary)
            }
            .buttonStyle(.plain)
        } else {
            AdaptiveKeyValueRow(title: title, value: value, monospaced: true)
        }
    }
}

private struct DiagnosticLogPreviewView: View {
    @EnvironmentObject private var store: AppStoreModel
    let snapshot: DiagnosticLogger.EnvironmentSnapshot

    @State private var reportText: String = ""
    @State private var shareItem: ShareItem?

    var body: some View {
        ScrollView {
            Text(reportText)
                .font(.system(.caption2, design: .monospaced))
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .textSelection(.enabled)
        }
        .background(Color(UIColor.systemGroupedBackground))
        .navigationTitle(L10n.tr("account.diagnostics.logs_section"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    UIPasteboard.general.string = reportText
                    store.toast.show(
                        L10n.fmt("account.diagnostics.copied", L10n.tr("account.diagnostics.logs_section")),
                        systemImage: "doc.on.doc"
                    )
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .accessibilityLabel(L10n.tr("common.copy"))

                Button {
                    if let fileUrl = DiagnosticLogger.shared.exportTemporaryLogFile(snapshot: snapshot) {
                        shareItem = ShareItem(url: fileUrl)
                    } else {
                        store.alertMessage = L10n.tr("account.diagnostics.export_failed")
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel(L10n.tr("account.diagnostics.export_logs"))
            }
        }
        .onAppear {
            reportText = DiagnosticLogger.shared.buildReport(snapshot: snapshot)
        }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(items: [item.url])
        }
    }
}

struct AboutView: View {
    @EnvironmentObject private var store: AppStoreModel
    @EnvironmentObject private var updateChecker: AppUpdateChecker
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var versionSubtitle: String {
        let ver = AppUpdateChecker.currentAppVersion
        let versionLabel = ver == "0.0.0" ? "—" : "v\(ver)"
        return "\(versionLabel) · MIT License"
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    BundleAppIconView(size: 72)
                    Text("ipatool")
                        .font(.title2.weight(.bold))
                        .foregroundColor(.primary)
                    Text(versionSubtitle)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))

            Section {
                if let update = updateChecker.availableUpdate {
                    Link(destination: update.releaseUrl) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "arrow.down.circle.fill", color: .green)
                            Text(L10n.tr("about.update.available_title"))
                                .foregroundColor(.primary)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                                .layoutPriority(1)
                            Spacer(minLength: 8)
                            Text(update.displayTag)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2.5)
                                .background(Color.green, in: Capsule())
                                .fixedSize()
                            Image(systemName: "arrow.up.right")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                    }
                }

                Button {
                    Task {
                        await updateChecker.checkManually()
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "arrow.triangle.2.circlepath", color: .blue)
                        if dynamicTypeSize.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.tr("about.update.check_action"))
                                    .foregroundColor(.primary)
                                updateCheckTrailingStatus
                            }
                            Spacer(minLength: 4)
                        } else if #available(iOS 16.0, *) {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) {
                                    Text(L10n.tr("about.update.check_action"))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                    Spacer(minLength: 8)
                                    updateCheckTrailingStatus
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.tr("about.update.check_action"))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    updateCheckTrailingStatus
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        } else {
                            Text(L10n.tr("about.update.check_action"))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .layoutPriority(1)
                            Spacer(minLength: 8)
                            updateCheckTrailingStatus
                        }
                    }
                }
                .disabled(updateChecker.status == .checking)
            } footer: {
                if let update = updateChecker.availableUpdate {
                    Text(update.releaseSummary ?? L10n.tr("about.update.available_footer"))
                }
            }

            Section {
                externalLinkRow(
                    title: L10n.tr("about.link.github_star"),
                    subtitle: "Kosthi/ipatool-rs",
                    badge: SettingsIconBadge(
                        assetName: "GitHubMark",
                        color: Color(red: 0.14, green: 0.16, blue: 0.18),
                        subtleDarkOutline: true
                    ),
                    destination: AppLinks.githubRepo
                )

                externalLinkRow(
                    title: L10n.tr("about.link.telegram"),
                    subtitle: "@ipatool_rs",
                    badge: SettingsIconBadge(
                        systemName: "paperplane.fill",
                        color: Color(red: 0.15, green: 0.65, blue: 0.90)
                    ),
                    destination: AppLinks.telegramGroup
                )

                externalLinkRow(
                    title: L10n.tr("about.link.issues"),
                    subtitle: nil,
                    badge: SettingsIconBadge(
                        systemName: "exclamationmark.bubble.fill",
                        color: .orange
                    ),
                    destination: AppLinks.githubIssues
                )

                externalLinkRow(
                    title: L10n.tr("about.link.releases"),
                    subtitle: nil,
                    badge: SettingsIconBadge(
                        systemName: "shippingbox.fill",
                        color: .purple
                    ),
                    destination: AppLinks.githubReleases
                )
            } header: {
                Text(L10n.tr("about.community.section"))
            } footer: {
                Text(L10n.tr("about.community.footer"))
            }
        }
        .navigationTitle(L10n.tr("account.about.section"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            updateChecker.markUpdateSeen()
        }
        .onChange(of: updateChecker.hasUnseenUpdate) { unseen in
            if unseen {
                updateChecker.markUpdateSeen()
            }
        }
    }

    @ViewBuilder
    private var updateCheckTrailingStatus: some View {
        switch updateChecker.status {
        case .checking:
            ProgressView()
        case .upToDate:
            Text(L10n.tr("about.update.up_to_date"))
                .font(.subheadline)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        case let .failed(message):
            Text(message)
                .font(.subheadline)
                .foregroundColor(.orange)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        case .idle, .updateAvailable:
            EmptyView()
        }
    }

    private func externalLinkRow(
        title: String,
        subtitle: String?,
        badge: SettingsIconBadge,
        destination: URL
    ) -> some View {
        Link(destination: destination) {
            HStack(spacing: 12) {
                badge
                if let subtitle {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title)
                                .foregroundColor(.primary)
                            Text(subtitle)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 8)
                    } else if #available(iOS 16.0, *) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                Text(title)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Spacer(minLength: 8)
                                Text(subtitle)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Text(subtitle)
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        Text(title)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        Spacer(minLength: 8)
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                } else {
                    Text(title)
                        .foregroundColor(.primary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .layoutPriority(1)
                    Spacer(minLength: 8)
                }
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            }
        }
    }
}

private struct BundleAppIconView: View {
    let size: CGFloat

    private static let loadedIcon: UIImage? = {
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let name = files.last,
           let image = UIImage(named: name)
        {
            return image
        }
        return UIImage(named: "AppIcon")
    }()

    var body: some View {
        let cornerRadius = size * 0.225
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Group {
            if let image = Self.loadedIcon {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.accentColor
                    Image(systemName: "arrow.down.app.fill")
                        .font(.system(size: size * 0.48, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
        .accessibilityHidden(true)
    }
}

private struct AccountSignInSectionView: View {
    @EnvironmentObject private var store: AppStoreModel
    @ObservedObject var controller: AccountSignInController
    let isAddSheet: Bool
    let onCompleted: () -> Void
    @FocusState private var isTwoFactorFieldFocused: Bool

    var body: some View {
        switch controller.step {
        case .credentials:
            credentialsSection
        case .twoFactor:
            twoFactorSection
        case let .aliasRetry(_, signedInEmail):
            aliasRetrySection(signedInEmail: signedInEmail)
        }
    }

    private var credentialsSection: some View {
        Section {
            TextField(L10n.tr("account.signin.email_placeholder"), text: $controller.email)
                .keyboardType(.emailAddress)
                .textContentType(.username)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .disabled(controller.isSubmitting)

            SecureField(L10n.tr("account.signin.password_placeholder"), text: $controller.password)
                .textContentType(.password)
                .disabled(controller.isSubmitting)

            TextField(L10n.tr("account.alias.optional_placeholder"), text: $controller.aliasInput)
                .keyboardType(.asciiCapable)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .disabled(controller.isSubmitting)

            if let err = controller.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Button {
                controller.submitCredentials(store: store, onCompleted: onCompleted)
            } label: {
                HStack {
                    if controller.isSubmitting {
                        ProgressView()
                            .padding(.trailing, 6)
                        Text(
                            controller.isFirstTimeCacheDownload
                                ? L10n.tr("account.signin.loading_first_time")
                                : L10n.tr("account.signin.loading")
                        )
                        .multilineTextAlignment(.leading)
                    } else {
                        Image(systemName: "key.fill")
                        Text(L10n.tr("account.signin.button"))
                            .fontWeight(.semibold)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .disabled(
                controller.isSubmitting
                    || controller.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || controller.password.isEmpty
            )

            if controller.isSubmitting && controller.isFirstTimeCacheDownload {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundColor(.accentColor)
                    Text(L10n.tr("account.signin.first_time_notice"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text(isAddSheet ? L10n.tr("account.add.section") : L10n.tr("account.signin.section"))
        } footer: {
            Text(isAddSheet ? L10n.tr("account.add.footer") : L10n.tr("account.signin.footer"))
        }
    }

    private var twoFactorSection: some View {
        Section {
            TextField(L10n.tr("account.2fa.code_placeholder"), text: $controller.twoFactorCode)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(.body.monospacedDigit())
                .focused($isTwoFactorFieldFocused)
                .disabled(controller.isSubmitting)
                .onAppear {
                    isTwoFactorFieldFocused = true
                }

            if let err = controller.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Button {
                controller.submitTwoFactor(store: store, onCompleted: onCompleted)
            } label: {
                HStack {
                    if controller.isSubmitting {
                        ProgressView()
                            .padding(.trailing, 6)
                    }
                    Text(L10n.tr("account.2fa.submit_button"))
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
            }
            .disabled(
                controller.isSubmitting
                    || controller.twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines).count < 6
            )

            if !isAddSheet {
                Button(role: .cancel) {
                    controller.cancelTwoFactor()
                } label: {
                    Text(L10n.tr("common.cancel"))
                        .frame(maxWidth: .infinity)
                }
                .disabled(controller.isSubmitting)
            }
        } header: {
            Text(L10n.tr("account.2fa.section"))
        } footer: {
            Text(
                L10n.fmt(
                    "account.2fa.prompt",
                    controller.email.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            )
        }
    }

    private func aliasRetrySection(signedInEmail: String) -> some View {
        Section {
            Text(L10n.fmt("account.alias.retry_prompt", signedInEmail))
                .font(.subheadline)
                .foregroundColor(.secondary)

            TextField(L10n.tr("account.alias.placeholder"), text: $controller.aliasInput)
                .keyboardType(.asciiCapable)
                .autocapitalization(.none)
                .disableAutocorrection(true)

            if let err = controller.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Button {
                controller.retrySaveAlias(store: store, onCompleted: onCompleted)
            } label: {
                Text(L10n.tr("common.save"))
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }

            Button {
                controller.skipAliasAndFinish(onCompleted: onCompleted)
            } label: {
                Text(L10n.tr("account.alias.skip_button"))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
            }
        } header: {
            Text(L10n.tr("account.alias.nav_title"))
        } footer: {
            Text(L10n.tr("account.alias.footer"))
        }
    }
}

struct AddAccountSheetView: View {
    @EnvironmentObject private var store: AppStoreModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller: AccountSignInController

    init() {
        _controller = StateObject(wrappedValue: AccountSignInController())
    }

    #if DEBUG
    init(fixtureTwoFactorEmail: String) {
        let ctrl = AccountSignInController()
        ctrl.step = .twoFactor
        ctrl.email = fixtureTwoFactorEmail
        _controller = StateObject(wrappedValue: ctrl)
    }
    #endif

    private var sheetTitle: String {
        switch controller.step {
        case .credentials:
            return L10n.tr("account.add.nav_title")
        case .twoFactor:
            return L10n.tr("account.2fa.nav_title")
        case .aliasRetry:
            return L10n.tr("account.alias.nav_title")
        }
    }

    var body: some View {
        AdaptiveNavigationContainer {
            Form {
                AccountSignInSectionView(
                    controller: controller,
                    isAddSheet: true,
                    onCompleted: {
                        dismiss()
                    }
                )
            }
            .navigationTitle(sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(
                        controller.isAwaitingAliasRetry
                            ? L10n.tr("common.close")
                            : L10n.tr("common.cancel")
                    ) {
                        if controller.isAwaitingAliasRetry {
                            controller.skipAliasAndFinish {
                                dismiss()
                            }
                        } else {
                            dismiss()
                        }
                    }
                    .disabled(controller.isSubmitting)
                }
            }
        }
    }
}

private struct EditAliasSheetView: View {
    @EnvironmentObject private var store: AppStoreModel
    @Environment(\.dismiss) private var dismiss

    let targetAccount: FfiAccountInfo

    @State private var aliasText: String
    @State private var errorMessage: String?

    init(targetAccount: FfiAccountInfo) {
        self.targetAccount = targetAccount
        _aliasText = State(initialValue: targetAccount.alias ?? "")
    }

    var body: some View {
        AdaptiveNavigationContainer {
            Form {
                Section {
                    TextField(L10n.tr("account.alias.placeholder"), text: $aliasText)
                        .keyboardType(.asciiCapable)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    if let err = errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                } header: {
                    Text(L10n.fmt("account.alias.section", targetAccount.email))
                } footer: {
                    Text(L10n.tr("account.alias.footer"))
                }

                if targetAccount.alias != nil {
                    Section {
                        Button(role: .destructive) {
                            saveAlias(nil)
                        } label: {
                            Label(L10n.tr("account.alias.clear_button"), systemImage: "xmark.circle")
                        }
                    }
                }
            }
            .navigationTitle(L10n.tr("account.alias.nav_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.cancel")) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.tr("common.save")) {
                        saveAlias(aliasText)
                    }
                }
            }
        }
    }

    private func saveAlias(_ value: String?) {
        errorMessage = nil
        do {
            try store.setAccountAlias(id: targetAccount.id, alias: value)
            dismiss()
        } catch {
            errorMessage = Formatters.friendlyError(error)
        }
    }
}

// MARK: - Custom account avatar

/// Per-account avatar images stored in the app sandbox:
/// `Documents/AccountAvatars/avatar-<sanitized account id>-<hash>.jpg`.
/// The hash suffix keeps ids that sanitize to the same string from colliding.
private enum AccountAvatarStore {
    private static let maxPixelSize: CGFloat = 512

    private static func fileURL(accountId: String) -> URL? {
        guard let documents = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        let sanitized = String(
            accountId.map { ch -> Character in
                (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ".")
                    ? ch
                    : "_"
            }
        )
        let base = sanitized.isEmpty ? "account" : sanitized
        // FNV-1a over the raw id: stable across launches, unlike `hashValue`.
        var hash: UInt32 = 0x811c_9dc5
        for byte in accountId.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 0x0100_0193
        }
        let fileName = String(format: "avatar-%@-%08x.jpg", base, hash)
        return documents
            .appendingPathComponent("AccountAvatars", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    static func loadImage(accountId: String) -> UIImage? {
        guard let url = fileURL(accountId: accountId),
              let data = try? Data(contentsOf: url)
        else {
            return nil
        }
        return UIImage(data: data)
    }

    /// Center-crops to a square, downscales to at most 512×512, and writes JPEG (0.85)
    /// atomically. Returns the processed image for immediate display, or nil on failure.
    static func save(_ image: UIImage, accountId: String) -> UIImage? {
        guard let url = fileURL(accountId: accountId),
              image.size.width > 0,
              image.size.height > 0
        else {
            return nil
        }
        let side = min(maxPixelSize, max(image.size.width, image.size.height))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let processed = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side),
            format: format
        ).image { _ in
            // Aspect-fill into the square: the overflow is center-cropped.
            let scale = max(side / image.size.width, side / image.size.height)
            let drawSize = CGSize(
                width: image.size.width * scale,
                height: image.size.height * scale
            )
            let origin = CGPoint(
                x: (side - drawSize.width) / 2,
                y: (side - drawSize.height) / 2
            )
            image.draw(in: CGRect(origin: origin, size: drawSize))
        }
        guard let data = processed.jpegData(compressionQuality: 0.85) else {
            return nil
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        return processed
    }

    static func remove(accountId: String) {
        guard let url = fileURL(accountId: accountId) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Presents the system photo picker for avatar selection.
/// iOS 16+ uses SwiftUI `PhotosPicker`; iOS 15 falls back to `PHPickerViewController`
/// (also PhotosUI, iOS 14+). `UIImagePickerController` is deliberately not used: it
/// requires `NSPhotoLibraryUsageDescription`, which this app does not declare, while
/// both PhotosUI pickers run out of process and need no photo-library permission.
private struct AccountAvatarPickerModifier: ViewModifier {
    @Binding var isPresented: Bool
    let onPick: (UIImage) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.modifier(
                ModernAccountAvatarPickerModifier(
                    isPresented: $isPresented,
                    onPick: onPick
                )
            )
        } else {
            content.sheet(isPresented: $isPresented) {
                LegacyAccountAvatarPickerView(onPick: onPick)
                    .ignoresSafeArea()
            }
        }
    }
}

@available(iOS 16.0, *)
private struct ModernAccountAvatarPickerModifier: ViewModifier {
    @Binding var isPresented: Bool
    let onPick: (UIImage) -> Void
    @State private var selection: PhotosPickerItem?

    func body(content: Content) -> some View {
        content
            .photosPicker(
                isPresented: $isPresented,
                selection: $selection,
                matching: .images
            )
            .onChange(of: selection) { newSelection in
                guard let newSelection else { return }
                selection = nil
                Task {
                    guard let data = try? await newSelection.loadTransferable(type: Data.self),
                          let image = UIImage(data: data)
                    else {
                        return
                    }
                    await MainActor.run {
                        onPick(image)
                    }
                }
            }
    }
}

/// iOS 15 fallback: `PHPickerViewController` wrapped for SwiftUI.
private struct LegacyAccountAvatarPickerView: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let onPick: (UIImage) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.selectionLimit = 1
        configuration.filter = .images
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(
        _ uiViewController: PHPickerViewController,
        context: Context
    ) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, dismiss: { dismiss() })
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onPick: (UIImage) -> Void
        private let dismiss: () -> Void

        init(onPick: @escaping (UIImage) -> Void, dismiss: @escaping () -> Void) {
            self.onPick = onPick
            self.dismiss = dismiss
        }

        func picker(
            _ picker: PHPickerViewController,
            didFinishPicking results: [PHPickerResult]
        ) {
            dismiss()
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self)
            else {
                return
            }
            let onPick = self.onPick
            provider.loadObject(ofClass: UIImage.self) { object, _ in
                guard let image = object as? UIImage else { return }
                DispatchQueue.main.async {
                    onPick(image)
                }
            }
        }
    }
}
