import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DiscoveredReader: Identifiable, Sendable {
    let address: String
    let name: String
    var id: String { address }
}

struct PaperConnectionCheck: Identifiable, Sendable {
    let id: String
    let ok: Bool
    let message: String
}

struct PaperAccessPoint: Decodable, Identifiable, Sendable {
    let name: String
    let security: String?
    let connected: Bool?
    var id: String { name + "\u{0}" + (security ?? "") }
    var securityLabel: String {
        switch security {
        case "nonsec", "open": tr("开放", "Open")
        case "psk": tr("WPA2 个人级", "WPA2 Personal")
        case "eap": tr("802.1X 企业级", "802.1X Enterprise")
        default: security ?? tr("安全方式未知", "Unknown Security")
        }
    }
}

struct PaperNetworkDetails: Sendable {
    let address: String
    let model: String?
    let firmware: String?
    let penBatteryLevel: Int?
    let wifiEnabled: Bool?
    let connectedNetwork: String?
    let savedNetworks: [PaperAccessPoint]?

    var penBatteryLabel: String {
        switch penBatteryLevel {
        case 100: tr("正常档（上报 100）", "Normal (reported as 100)")
        case 15: tr("低电量档（上报 15）", "Low (reported as 15)")
        case 5: tr("极低电量档（上报 5）", "Very low (reported as 5)")
        case let value?: tr("\(value)%（固件上报）", "\(value)% (reported by firmware)")
        case nil: tr("未读到", "Unavailable")
        }
    }
}

struct PaperWiFiProfile: Encodable, Sendable {
    let ssid: String
    let security: String
    let password: String?
    let identity: String?
    let anonymousIdentity: String?
    let caPath: String?
    let clientPath: String?
    let clientPassword: String?
}

struct NetworkSettings: View {
    private enum Page: CaseIterable, Identifiable {
        case connection, wifi
        var id: Self { self }
        var label: String {
            switch self {
            case .connection: tr("设备连接", "Connection")
            case .wifi: tr("电子纸 Wi‑Fi", "Device Wi-Fi")
            }
        }
    }

    private enum Security: String, CaseIterable, Identifiable {
        case psk, nonsec, peap, tls
        var id: Self { self }
        var enterprise: Bool { self == .peap || self == .tls }
        var label: String {
            switch self {
            case .psk: tr("WPA2 个人级", "WPA2 Personal")
            case .nonsec: tr("开放网络", "Open Network")
            case .peap: "802.1X PEAP / MSCHAPv2"
            case .tls: "802.1X EAP‑TLS"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: PaperDeskModel
    @State private var page = Page.connection
    @State private var adding = false
    @State private var pin = ""
    @State private var ssid = ""
    @State private var security = Security.psk
    @State private var identity = ""
    @State private var anonymousIdentity = ""
    @State private var password = ""
    @State private var caFile: URL?
    @State private var clientFile: URL?
    @State private var clientPassword = ""
    @State private var confirmWrite = false

    private var profileReady: Bool {
        guard model.networkTrusted, !model.host.isEmpty, !ssid.isEmpty, ssid.utf8.count <= 32 else { return false }
        switch security {
        case .nonsec: return true
        case .psk: return password.utf8.count >= 8 && password.utf8.count <= 64
        case .peap: return !identity.isEmpty && !password.isEmpty && caFile != nil
        case .tls: return !identity.isEmpty && caFile != nil && clientFile != nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(tr("网络设置", "Network Settings")).font(.title2.bold())
                Spacer()
                Picker(tr("页面", "Page"), selection: $page) {
                    ForEach(Page.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 224)
            }
            .padding(22)
            Divider()
            if model.operation == .trust && model.showPIN {
                pinEntry
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if page == .connection { connectionPage } else { wifiPage }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let problem = model.problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 9)
            }
            Divider()
            HStack(spacing: 10) {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.status).font(.callout)
                Spacer()
                if model.canCancel { Button(tr("停止", "Stop")) { model.cancel() } }
                Button(tr("完成", "Done")) { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 680, height: 578)
        .interactiveDismissDisabled(model.busy)
        .onAppear { model.clearConnectionMessage() }
        .onChange(of: model.showPIN) { _, _ in
            pin = ""
        }
        .task {
            if !model.host.isEmpty && model.networkDetails == nil { model.loadNetwork() }
        }
        .confirmationDialog(tr("将 Wi‑Fi 写入电子纸？", "Save Wi-Fi to Digital Paper?"), isPresented: $confirmWrite, titleVisibility: .visible) {
            Button(tr("写入并尝试连接", "Save and Try to Connect")) { submitProfile() }
        } message: {
            Text(tr("电子纸可能立即尝试加入 \(ssid)，当前连接可能断开。换网后请在 App 中查找设备或输入新 IP。", "Digital Paper may try to join \(ssid) immediately and drop the current connection. After it switches networks, use Discover Devices or enter the new IP address."))
        }
    }

    private var connectionPage: some View {
        Group {
            section(tr("连接地址", "Connection Address")) {
                HStack {
                    TextField(tr("电子纸 IP 地址", "Digital Paper IP Address"), text: $model.address)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(tr("连接地址", "Connection Address"))
                    Button(tr("检测连接", "Test Connection")) { model.diagnoseConnection() }.disabled(model.busy || model.host.isEmpty)
                    Button(tr("发现设备", "Discover Devices")) { model.discover() }
                }
                .disabled(model.busy)
                Text(tr("让 Mac 和电子纸加入同一个局域网，或让 Mac 加入电子纸自己的 Wi‑Fi 接入点。", "Connect your Mac and Digital Paper to the same local network, or connect your Mac to the Digital Paper Wi-Fi hotspot."))
                    .font(.caption).foregroundStyle(.secondary)

                ForEach(model.discoveredReaders) { reader in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(reader.name)
                            Text(reader.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(tr("使用此地址", "Use This Address")) {
                            model.address = reader.address
                            model.loadNetwork()
                        }
                        .disabled(model.busy)
                    }
                }
                ForEach(model.connectionChecks) { result in
                    Label(result.message, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(result.ok ? Color.primary : Color.orange)
                }
            }

            section(tr("当前设备", "Current Device")) {
                if let network = model.networkDetails {
                    LabeledContent(tr("地址", "Address"), value: network.address)
                    if let model = network.model { LabeledContent(tr("型号", "Model"), value: model) }
                    if let version = network.firmware { LabeledContent(tr("固件", "Firmware"), value: version) }
                    LabeledContent(tr("手写笔电量", "Pen Battery"), value: network.penBatteryLabel)
                    if network.penBatteryLevel != nil {
                        Text(tr("电量可能是上次记录。可把笔尖靠近屏幕，再读取设备状态。", "The battery level may be from a previous reading. Bring the pen tip close to the screen, then read the device status again."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let enabled = network.wifiEnabled { LabeledContent("Wi‑Fi", value: enabled ? tr("已开启", "On") : tr("已关闭", "Off")) }
                    if let connected = network.connectedNetwork { LabeledContent(tr("已连接", "Connected"), value: connected) }
                } else {
                    Text(tr("连接后可读取设备型号、当前网络和已保存的 Wi‑Fi。", "Connect to read the device model, current network, and saved Wi-Fi networks."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    Button(tr("读取设备状态", "Read Device Status")) { model.loadNetwork() }
                    Button(tr("连接并读取 PDF", "Connect and Load PDFs")) {
                        dismiss()
                        model.refresh()
                    }
                    Spacer()
                }
                .disabled(model.busy)
            }
        }
    }

    private var wifiPage: some View {
        Group {
            section(tr("附近的 Wi‑Fi", "Nearby Wi-Fi")) {
                HStack {
                    if let connected = model.networkDetails?.connectedNetwork {
                        Label(tr("已连接 \(connected)", "Connected to \(connected)"), systemImage: "wifi").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(tr("扫描附近 Wi‑Fi", "Scan for Wi-Fi")) { model.scanNetworks() }.disabled(model.busy)
                }
                if let networks = model.nearbyNetworks {
                    if networks.isEmpty {
                        Text(tr("电子纸没有找到可用的 Wi‑Fi。", "Digital Paper found no available Wi-Fi networks."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(networks) { network in
                        HStack {
                            accessPointLabel(network)
                            Button(tr("使用", "Use")) { startProfile(for: network) }
                                .disabled(model.busy)
                        }
                    }
                }
            }

            section(tr("添加 Wi‑Fi", "Add Wi-Fi")) {
                HStack {
                    if model.networkTrusted {
                        Label(tr("已保存设备身份", "Device Identity Saved"), systemImage: "checkmark.shield")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(tr("首次写入 Wi‑Fi 前，用电子纸屏幕上的 PIN 验证设备身份。", "Before saving a Wi-Fi network for the first time, verify the device using the PIN shown on its screen."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(model.networkTrusted ? tr("重新验证…", "Verify Again…") : tr("验证设备…", "Verify Device…")) { model.verifyNetworkDevice() }
                        .disabled(model.busy || model.host.isEmpty)
                }

                DisclosureGroup(tr("新建网络配置", "New Network Profile"), isExpanded: $adding) {
                    profileFields.padding(.top, 10)
                }
            }

            section(tr("已保存的 Wi‑Fi", "Saved Wi-Fi Networks")) {
                if let networks = model.networkDetails?.savedNetworks {
                    if networks.isEmpty { Text(tr("设备还没有保存 Wi‑Fi。", "No Wi-Fi networks are saved on the device.")) }
                    ForEach(networks) { accessPointLabel($0) }
                } else {
                    Text(tr("读取网络状态后显示。", "Read the network status to see saved networks."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Button(tr("刷新已保存网络", "Refresh Saved Networks")) { model.loadNetwork() }.disabled(model.busy)
            }
        }
    }

    private var pinEntry: some View {
        HStack(spacing: 12) {
            Text(tr("输入电子纸屏幕上显示的 PIN。", "Enter the PIN shown on the Digital Paper screen.")).font(.callout)
            Spacer()
            SecureField(tr("验证 PIN", "Verification PIN"), text: $pin)
                .textFieldStyle(.roundedBorder)
                .frame(width: 130)
            Button(tr("验证", "Verify")) { model.sendPIN(pin) }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(pin.isEmpty || !pin.utf8.allSatisfy { (48...57).contains($0) })
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }

    private var profileFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(tr("Wi‑Fi 名称（SSID）", "Wi-Fi Name (SSID)"), text: $ssid).textFieldStyle(.roundedBorder)
            Picker(tr("安全方式", "Security"), selection: $security) {
                ForEach(Security.allCases) { Text($0.label).tag($0) }
            }
            if security == .psk || security == .peap {
                SecureField(tr("Wi‑Fi 密码", "Wi-Fi Password"), text: $password).textFieldStyle(.roundedBorder)
            }
            if security.enterprise {
                TextField(tr("EAP 身份（用户名）", "EAP Identity (Username)"), text: $identity).textFieldStyle(.roundedBorder)
                TextField(tr("匿名身份（可选）", "Anonymous Identity (Optional)"), text: $anonymousIdentity).textFieldStyle(.roundedBorder)
                certificateField(tr("CA 证书", "CA Certificate"), file: caFile) { chooseCertificate(client: false) }
                if security == .tls {
                    certificateField(tr("客户端证书（PKCS#12）", "Client Certificate (PKCS#12)"), file: clientFile) { chooseCertificate(client: true) }
                    SecureField(tr("客户端证书密码", "Client Certificate Password"), text: $clientPassword).textFieldStyle(.roundedBorder)
                }
                Text(tr("若网络只标注「EAP (AES)」，请向管理员确认 EAP 类型和证书。", "If the network is labeled only “EAP (AES)”, ask your administrator which EAP type and certificates to use."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button(tr("写入电子纸…", "Save to Digital Paper…")) { confirmWrite = true }
                .buttonStyle(.borderedProminent)
                .disabled(!profileReady)
        }
        .disabled(model.busy)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))
    }

    private func accessPointLabel(_ network: PaperAccessPoint) -> some View {
        HStack {
            Text(network.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(network.connected == true ? tr("已连接", "Connected") : network.securityLabel)
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func certificateField(_ label: String, file: URL?, pick: @escaping () -> Void) -> some View {
        HStack {
            Text(label)
            Spacer()
            if let file { Text(file.lastPathComponent).lineLimit(1).foregroundStyle(.secondary) }
            Button(tr("选择…", "Choose…"), action: pick)
                .accessibilityLabel(tr("选择\(label)", "Choose \(label)"))
        }
    }

    private func chooseCertificate(client: Bool) {
        let panel = NSOpenPanel()
        panel.title = client
            ? tr("选择客户端证书", "Choose Client Certificate")
            : tr("选择 CA 证书", "Choose CA Certificate")
        panel.prompt = tr("选择", "Choose")
        panel.allowedContentTypes = (client ? ["p12", "pfx"] : ["pem", "cer", "crt"])
            .compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { result in
            guard result == .OK, let file = panel.url else { return }
            if client { clientFile = file } else { caFile = file }
        }
    }

    private func startProfile(for network: PaperAccessPoint) {
        ssid = network.name
        password = ""
        clientPassword = ""
        switch network.security {
        case "eap": security = .peap
        case "nonsec", "open": security = .nonsec
        default: security = .psk
        }
        adding = true
    }

    private func submitProfile() {
        guard profileReady else { return }
        model.applyWiFi(PaperWiFiProfile(
            ssid: ssid, security: security.rawValue,
            password: security == .psk || security == .peap ? password : nil,
            identity: security.enterprise ? identity : nil,
            anonymousIdentity: security.enterprise ? anonymousIdentity : nil,
            caPath: security.enterprise ? caFile?.path : nil,
            clientPath: security == .tls ? clientFile?.path : nil,
            clientPassword: security == .tls ? clientPassword : nil
        ))
        password = ""
        clientPassword = ""
    }
}
