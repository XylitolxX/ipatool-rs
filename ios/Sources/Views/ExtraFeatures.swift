import SwiftUI
import UIKit
import Network
import LocalAuthentication
import UniformTypeIdentifiers

// Features aligned with iPadn's surface that ipatool was missing:
// packages (pro mode), Wi-Fi transfer, TestFlight entry, full chart
// lists + category discovery, app lock. Independent implementation.

private func T(_ zh: String, _ en: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
}

// MARK: - Package library (pro mode)

struct PackageFile: Identifiable, Equatable {
    let url: URL
    let size: Int64
    let modified: Date
    var id: String { url.path }
    var name: String { url.lastPathComponent }
}

enum PackageLibrary {
    static func directories() -> [URL] {
        var dirs: [URL] = []
        let fm = FileManager.default
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            dirs.append(docs)
        }
        if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            dirs.append(support.appendingPathComponent("ipatool/downloads", isDirectory: true))
            dirs.append(support.appendingPathComponent("ipatool", isDirectory: true))
        }
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            dirs.append(caches)
        }
        return dirs
    }

    static func scan() -> [PackageFile] {
        let fm = FileManager.default
        var seen = Set<String>()
        var result: [PackageFile] = []
        for dir in directories() {
            guard let enumerator = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let url as URL in enumerator {
                guard url.pathExtension.lowercased() == "ipa" else { continue }
                let key = url.standardizedFileURL.path
                guard seen.insert(key).inserted else { continue }
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                result.append(PackageFile(
                    url: url,
                    size: Int64(values?.fileSize ?? 0),
                    modified: values?.contentModificationDate ?? .distantPast
                ))
            }
        }
        return result.sorted { $0.modified > $1.modified }
    }

    static func importPackage(from source: URL) throws -> URL {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw NSError(domain: "PackageLibrary", code: 1)
        }
        let packagesDir = docs.appendingPathComponent("Packages", isDirectory: true)
        try fm.createDirectory(at: packagesDir, withIntermediateDirectories: true)
        var dest = packagesDir.appendingPathComponent(source.lastPathComponent)
        if fm.fileExists(atPath: dest.path) {
            let stamp = Int(Date().timeIntervalSince1970)
            dest = packagesDir.appendingPathComponent(
                "\(source.deletingPathExtension().lastPathComponent)-\(stamp).ipa"
            )
        }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try fm.copyItem(at: source, to: dest)
        return dest
    }
}

// MARK: - ZIP (IPA) entry listing

struct ZipEntry: Identifiable, Equatable {
    let name: String
    let compressedSize: Int64
    let uncompressedSize: Int64
    var id: String { name }
}

enum ZipInspector {
    /// Parse the ZIP central directory (no extraction, no decryption).
    static func entries(of url: URL) -> [ZipEntry] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize > 22 else { return [] }
        let tailLength = Swift.min(fileSize, 65_557)
        try? handle.seek(toOffset: fileSize - tailLength)
        guard let tail = try? handle.read(upToCount: Int(tailLength)) else { return [] }
        // Find End Of Central Directory record (signature 0x06054b50).
        var eocdOffset: Int? = nil
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail[i] == 0x50, tail[i + 1] == 0x4B, tail[i + 2] == 0x05, tail[i + 3] == 0x06 {
                    eocdOffset = i
                    break
                }
            }
        }
        guard let eocd = eocdOffset else { return [] }
        func u16(_ data: Data, _ offset: Int) -> Int {
            Int(data[offset]) | (Int(data[offset + 1]) << 8)
        }
        func u32(_ data: Data, _ offset: Int) -> UInt64 {
            UInt64(data[offset]) | (UInt64(data[offset + 1]) << 8)
                | (UInt64(data[offset + 2]) << 16) | (UInt64(data[offset + 3]) << 24)
        }
        let total = u16(tail, eocd + 10)
        let cdSize = u32(tail, eocd + 12)
        let cdOffset = u32(tail, eocd + 16)
        guard total > 0, cdSize > 0, cdSize < 64 * 1024 * 1024 else { return [] }
        try? handle.seek(toOffset: cdOffset)
        guard let cd = try? handle.read(upToCount: Int(cdSize)) else { return [] }
        var entries: [ZipEntry] = []
        var pos = 0
        while pos + 46 <= cd.count {
            guard cd[pos] == 0x50, cd[pos + 1] == 0x4B, cd[pos + 2] == 0x01, cd[pos + 3] == 0x02 else { break }
            let compressed = u32(cd, pos + 20)
            let uncompressed = u32(cd, pos + 24)
            let nameLength = u16(cd, pos + 28)
            let extraLength = u16(cd, pos + 30)
            let commentLength = u16(cd, pos + 32)
            let nameStart = pos + 46
            guard nameStart + nameLength <= cd.count else { break }
            let nameData = cd.subdata(in: nameStart..<(nameStart + nameLength))
            let name = String(data: nameData, encoding: .utf8) ?? ""
            if !name.isEmpty {
                entries.append(ZipEntry(
                    name: name,
                    compressedSize: Int64(compressed),
                    uncompressedSize: Int64(uncompressed)
                ))
            }
            pos = nameStart + nameLength + extraLength + commentLength
            if entries.count >= 20_000 { break }
        }
        return entries
    }
}

struct PackagesView: View {
    @State private var packages: [PackageFile] = []
    @State private var showImporter = false
    @State private var errorMessage: String?
    @State private var shareItem: PackageFile?

    var body: some View {
        List {
            if packages.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(T("暂无应用包", "No packages yet"))
                            .font(.headline)
                        Text(T("下载完成的 IPA 和导入的 IPA 会出现在这里，可浏览包内文件、导出分享。",
                               "Downloaded and imported IPAs appear here. Browse contents or export them."))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 6)
                }
            }
            ForEach(packages) { package in
                NavigationLink {
                    PackageDetailView(package: package)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "shippingbox.fill")
                            .font(.title3)
                            .foregroundColor(.orange)
                            .frame(width: 34)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(package.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text("\(Formatters.bytes(UInt64(max(package.size, 0)))) · \(package.modified.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        try? FileManager.default.removeItem(at: package.url)
                        reload()
                    } label: {
                        Label(T("删除", "Delete"), systemImage: "trash")
                    }
                    Button {
                        shareItem = package
                    } label: {
                        Label(T("导出", "Export"), systemImage: "square.and.arrow.up")
                    }
                    .tint(.blue)
                }
            }
        }
        .navigationTitle(T("应用包", "Packages"))
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    showImporter = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(T("导入 IPA", "Import IPA"))
            }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    do {
                        _ = try PackageLibrary.importPackage(from: url)
                        reload()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .sheet(item: $shareItem) { package in
            ShareSheet(items: [package.url])
        }
        .alert(T("导入失败", "Import failed"), isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button(T("好", "OK"), role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .onAppear { reload() }
    }

    private func reload() {
        DispatchQueue.global(qos: .userInitiated).async {
            let found = PackageLibrary.scan()
            DispatchQueue.main.async { packages = found }
        }
    }
}

struct PackageDetailView: View {
    let package: PackageFile
    @State private var entries: [ZipEntry] = []
    @State private var filter = ""
    @State private var showShare = false

    private var filtered: [ZipEntry] {
        filter.isEmpty ? entries : entries.filter { $0.name.localizedCaseInsensitiveContains(filter) }
    }

    var body: some View {
        List {
            Section {
                HStack { Text(T("文件", "File")); Spacer(); Text(package.name).foregroundColor(.secondary) }
                HStack { Text(T("大小", "Size")); Spacer(); Text(Formatters.bytes(UInt64(max(package.size, 0)))).foregroundColor(.secondary) }
                HStack { Text(T("包内文件", "Entries")); Spacer(); Text("\(entries.count)").foregroundColor(.secondary) }
                Button {
                    showShare = true
                } label: {
                    Label(T("导出 / 分享 IPA", "Export / Share IPA"), systemImage: "square.and.arrow.up")
                }
            }
            Section {
                ForEach(filtered.prefix(2000)) { entry in
                    HStack {
                        Text(entry.name)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text(Formatters.bytes(UInt64(max(entry.uncompressedSize, 0))))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text(T("包内文件列表", "Contents"))
            }
        }
        .navigationTitle(T("应用包详情", "Package"))
        .searchable(text: $filter, prompt: T("搜索包内文件", "Search entries"))
        .sheet(isPresented: $showShare) {
            ShareSheet(items: [package.url])
        }
        .onAppear {
            DispatchQueue.global(qos: .userInitiated).async {
                let found = ZipInspector.entries(of: package.url)
                DispatchQueue.main.async { entries = found }
            }
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - Wi-Fi transfer (local HTTP server)

final class WiFiTransferServer: ObservableObject {
    @Published var isRunning = false
    @Published var addressText = ""
    @Published var errorMessage: String?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "wifi-transfer")

    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: params, on: 8080)
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            newListener.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self?.isRunning = true
                        let ip = Self.localIPAddress() ?? "—"
                        self?.addressText = "http://\(ip):8080"
                    case .failed(let error):
                        self?.isRunning = false
                        self?.errorMessage = error.localizedDescription
                        self?.listener = nil
                    default:
                        break
                    }
                }
            }
            listener = newListener
            newListener.start(queue: queue)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        addressText = ""
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let firstLine = request.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            if path == "/" || path == "/index.html" {
                self.sendIndex(connection)
            } else if path.hasPrefix("/file/") {
                let name = String(path.dropFirst(6)).removingPercentEncoding ?? ""
                self.sendFile(named: name, connection: connection)
            } else {
                self.send(connection, status: "404 Not Found", type: "text/plain", body: Data("Not found".utf8))
            }
        }
    }

    private func sendIndex(_ connection: NWConnection) {
        let packages = PackageLibrary.scan()
        var rows = ""
        for package in packages {
            let encoded = package.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? package.name
            rows += "<li><a href=\"/file/\(encoded)\">\(package.name)</a> (\(Formatters.bytes(UInt64(max(package.size, 0)))))</li>"
        }
        if rows.isEmpty { rows = "<li>No IPA files yet</li>" }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><title>IPATooL Wi-Fi</title>\
        <meta name="viewport" content="width=device-width, initial-scale=1"></head>\
        <body style="font-family:-apple-system,sans-serif;margin:24px"><h2>IPATooL</h2><ul>\(rows)</ul></body></html>
        """
        send(connection, status: "200 OK", type: "text/html; charset=utf-8", body: Data(html.utf8))
    }

    private func sendFile(named name: String, connection: NWConnection) {
        guard let package = PackageLibrary.scan().first(where: { $0.name == name }),
              let handle = try? FileHandle(forReadingFrom: package.url) else {
            send(connection, status: "404 Not Found", type: "text/plain", body: Data("Not found".utf8))
            return
        }
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n"
            + "Content-Disposition: attachment; filename=\"\(package.name)\"\r\n"
            + "Content-Length: \(package.size)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] _ in
            self?.stream(handle: handle, connection: connection)
        })
    }

    private func stream(handle: FileHandle, connection: NWConnection) {
        let chunk = (try? handle.read(upToCount: 256 * 1024)) ?? nil
        guard let chunk, !chunk.isEmpty else {
            try? handle.close()
            connection.cancel()
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            self?.stream(handle: handle, connection: connection)
        })
    }

    private func send(_ connection: NWConnection, status: String, type: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    static func localIPAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let interface = current.pointee
            if interface.ifa_addr.pointee.sa_family == UInt8(AF_INET),
               let name = interface.ifa_name,
               String(cString: name) == "en0" {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(
                    interface.ifa_addr,
                    socklen_t(interface.ifa_addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                address = String(cString: hostname)
            }
            pointer = interface.ifa_next
        }
        return address
    }
}

struct WiFiTransferView: View {
    @StateObject private var server = WiFiTransferServer()

    var body: some View {
        List {
            Section {
                Toggle(T("开启 Wi-Fi 传输", "Wi-Fi transfer"), isOn: Binding(
                    get: { server.isRunning },
                    set: { $0 ? server.start() : server.stop() }
                ))
                if server.isRunning {
                    HStack { Text(T("地址", "Address")); Spacer(); Text(server.addressText).foregroundColor(.secondary) }
                    Text(T("同一 Wi-Fi 下用电脑浏览器打开上面的地址，即可下载本机 IPA。",
                           "Open the address in a browser on the same Wi-Fi to download IPAs from this device."))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                if let error = server.errorMessage {
                    Text(error)
                        .font(.subheadline)
                        .foregroundColor(.red)
                }
            } footer: {
                Text(T("仅在局域网内提供下载，关闭开关即停止。保持 App 在前台。",
                       "Serves downloads on your local network only. Keep the app in the foreground."))
            }
        }
        .navigationTitle(T("Wi-Fi 传输", "Wi-Fi Transfer"))
        .onDisappear { server.stop() }
    }
}

// MARK: - TestFlight entry

struct TestFlightView: View {
    @State private var inviteLink = ""
    @State private var message: String?

    var body: some View {
        List {
            Section {
                Button {
                    open("itms-beta://")
                } label: {
                    Label(T("打开 TestFlight", "Open TestFlight"), systemImage: "paperplane.fill")
                }
            }
            Section {
                TextField("https://testflight.apple.com/join/…", text: $inviteLink)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .keyboardType(.URL)
                Button(T("用 TestFlight 打开", "Open in TestFlight")) {
                    let trimmed = inviteLink.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.contains("testflight.apple.com/join/") else {
                        message = T("链接不对，应为 testflight.apple.com/join/ 开头。",
                                    "Invalid link; expected testflight.apple.com/join/…")
                        return
                    }
                    open(trimmed)
                }
                if let message {
                    Text(message)
                        .font(.subheadline)
                        .foregroundColor(.orange)
                }
            } header: {
                Text(T("邀请链接", "Invite link"))
            } footer: {
                Text(T("TestFlight 测试版的下载与安装由苹果 TestFlight App 完成，这里提供入口与邀请链接跳转。",
                       "TestFlight builds are installed by Apple's TestFlight app; this provides the entry and invite-link handoff."))
            }
        }
        .navigationTitle("TestFlight")
    }

    private func open(_ string: String) {
        guard let url = URL(string: string) else { return }
        UIApplication.shared.open(url) { success in
            if !success {
                message = T("打不开，可能未安装 TestFlight。", "Could not open; TestFlight may not be installed.")
            }
        }
    }
}

// MARK: - Full chart list + category discovery

struct ChartListView: View {
    @EnvironmentObject private var store: AppStoreModel
    let title: String
    let kind: ChartKind
    let genreId: Int?
    @State private var apps: [ChartApp] = []
    @State private var isLoading = true

    var body: some View {
        List {
            if isLoading {
                HStack {
                    ProgressView()
                    Text(T("加载中…", "Loading…")).foregroundColor(.secondary)
                }
            }
            ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
                NavigationLink {
                    LazyView(AppDetailView(app: ffiApp(from: app)))
                } label: {
                    HStack(spacing: 12) {
                        Text("\(index + 1)")
                            .font(.headline)
                            .foregroundColor(.secondary)
                            .frame(width: 32)
                        AppArtworkView(urlString: app.artworkUrl, size: 48)
                            .equatable()
                        VStack(alignment: .leading, spacing: 3) {
                            Text(app.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(app.genre)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
        .navigationTitle(title)
        .task {
            apps = await ChartService.fetch(
                kind: kind, country: store.selectedCountry, genreId: genreId, limit: 100
            )
            isLoading = false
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
}

struct DiscoverView: View {
    let title: String
    let kind: ChartKind
    let fixedGenreId: Int?

    private let genres: [(id: Int, zh: String, en: String, icon: String)] = [
        (6014, "游戏", "Games", "gamecontroller.fill"),
        (6005, "社交", "Social Networking", "person.2.fill"),
        (6008, "照片与视频", "Photo & Video", "camera.fill"),
        (6016, "娱乐", "Entertainment", "play.tv.fill"),
        (6007, "效率", "Productivity", "checkmark.circle.fill"),
        (6012, "生活", "Lifestyle", "heart.fill"),
        (6011, "音乐", "Music", "music.note"),
        (6015, "财务", "Finance", "creditcard.fill"),
        (6002, "工具", "Utilities", "wrench.fill"),
        (6013, "健康健美", "Health & Fitness", "figure.run"),
        (6017, "教育", "Education", "graduationcap.fill"),
        (6004, "体育", "Sports", "sportscourt.fill"),
        (6003, "旅游", "Travel", "airplane"),
        (6024, "购物", "Shopping", "bag.fill"),
        (6023, "美食佳饮", "Food & Drink", "fork.knife"),
        (6009, "新闻", "News", "newspaper.fill"),
        (6000, "商务", "Business", "briefcase.fill"),
        (6018, "图书", "Books", "book.fill"),
        (6027, "图形与设计", "Graphics & Design", "paintbrush.fill"),
        (6026, "开发者工具", "Developer Tools", "hammer.fill"),
    ]

    var body: some View {
        List {
            Section {
                NavigationLink {
                    ChartListView(title: title, kind: kind, genreId: fixedGenreId)
                } label: {
                    Label(T("全部榜单", "Full chart"), systemImage: "list.number")
                }
            }
            Section {
                ForEach(genres, id: \.id) { genre in
                    NavigationLink {
                        ChartListView(title: T(genre.zh, genre.en), kind: kind, genreId: genre.id)
                    } label: {
                        Label(T(genre.zh, genre.en), systemImage: genre.icon)
                    }
                }
            } header: {
                Text(T("分类榜单", "Categories"))
            }
        }
        .navigationTitle(title)
    }
}

// MARK: - App lock

struct AppLockGate: ViewModifier {
    @AppStorage("appLockEnabled") private var appLockEnabled = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var isUnlocked = false
    @State private var isAuthenticating = false

    func body(content: Content) -> some View {
        ZStack {
            content
            if appLockEnabled && !isUnlocked {
                VStack(spacing: 16) {
                    Image(systemName: "lock.fill")
                        .font(.largeTitle)
                    Text(T("已锁定", "Locked"))
                        .font(.headline)
                    Button(T("解锁", "Unlock")) { authenticate() }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(UIColor.systemBackground))
                .onAppear { authenticate() }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                isUnlocked = false
            }
        }
    }

    private func authenticate() {
        guard !isAuthenticating else { return }
        isAuthenticating = true
        let context = LAContext()
        var error: NSError?
        let policy: LAPolicy = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
            ? .deviceOwnerAuthenticationWithBiometrics
            : .deviceOwnerAuthentication
        context.evaluatePolicy(policy, localizedReason: T("解锁 IPATooL", "Unlock IPATooL")) { success, _ in
            DispatchQueue.main.async {
                isAuthenticating = false
                if success { isUnlocked = true }
            }
        }
    }
}
