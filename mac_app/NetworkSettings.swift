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
        case "nonsec", "open": "开放"
        case "psk": "WPA2 个人级"
        case "eap": "802.1X 企业级"
        default: security ?? "安全方式未知"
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
        case 100: "正常档（上报 100）"
        case 15: "低电量档（上报 15）"
        case 5: "极低电量档（上报 5）"
        case let value?: "\(value)%（固件上报）"
        case nil: "未读到"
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
    private enum Page: String, CaseIterable, Identifiable {
        case connection = "设备连接"
        case wifi = "电子纸 Wi‑Fi"
        var id: Self { self }
    }

    private enum Security: String, CaseIterable, Identifiable {
        case psk, nonsec, peap, tls
        var id: Self { self }
        var enterprise: Bool { self == .peap || self == .tls }
        var label: String {
            switch self {
            case .psk: "WPA2 个人级"
            case .nonsec: "开放网络"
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
                Text("网络设置").font(.title2.bold())
                Spacer()
                Picker("页面", selection: $page) {
                    ForEach(Page.allCases) { Text($0.rawValue).tag($0) }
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
                if model.canCancel { Button("停止") { model.cancel() } }
                Button("完成") { dismiss() }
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
        .confirmationDialog("将 Wi‑Fi 写入电子纸？", isPresented: $confirmWrite, titleVisibility: .visible) {
            Button("写入并尝试连接") { submitProfile() }
        } message: {
            Text("电子纸可能立即尝试加入 \(ssid)，当前连接可能断开。换网后请在 App 中查找设备或输入新 IP。")
        }
    }

    private var connectionPage: some View {
        Group {
            section("连接地址") {
                HStack {
                    TextField("电子纸 IP 地址", text: $model.address)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("连接地址")
                Button("检测连接") { model.diagnoseConnection() }.disabled(model.busy || model.host.isEmpty)
                    Button("发现设备") { model.discover() }
                }
                .disabled(model.busy)
                Text("让 Mac 和电子纸加入同一个局域网，或让 Mac 加入电子纸自己的 Wi‑Fi 接入点。")
                    .font(.caption).foregroundStyle(.secondary)

                ForEach(model.discoveredReaders) { reader in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(reader.name)
                            Text(reader.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("使用此地址") {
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

            section("当前设备") {
                if let network = model.networkDetails {
                    LabeledContent("地址", value: network.address)
                    if let model = network.model { LabeledContent("型号", value: model) }
                    if let version = network.firmware { LabeledContent("固件", value: version) }
                    LabeledContent("手写笔电量", value: network.penBatteryLabel)
                    if network.penBatteryLevel != nil {
                        Text("电量可能是上次记录。可把笔尖靠近屏幕，再读取设备状态。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let enabled = network.wifiEnabled { LabeledContent("Wi‑Fi", value: enabled ? "已开启" : "已关闭") }
                    if let connected = network.connectedNetwork { LabeledContent("已连接", value: connected) }
                } else {
                    Text("连接后可读取设备型号、当前网络和已保存的 Wi‑Fi。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    Button("读取设备状态") { model.loadNetwork() }
                    Button("连接并读取 PDF") {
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
            section("附近的 Wi‑Fi") {
                HStack {
                    if let connected = model.networkDetails?.connectedNetwork {
                        Label("已连接 \(connected)", systemImage: "wifi").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("扫描附近 Wi‑Fi") { model.scanNetworks() }.disabled(model.busy)
                }
                if let networks = model.nearbyNetworks {
                    if networks.isEmpty {
                        Text("电子纸没有找到可用的 Wi‑Fi。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(networks) { network in
                        HStack {
                            accessPointLabel(network)
                            Button("使用") { startProfile(for: network) }
                                .disabled(model.busy)
                        }
                    }
                }
            }

            section("添加 Wi‑Fi") {
                HStack {
                    if model.networkTrusted {
                        Label("已保存设备身份", systemImage: "checkmark.shield")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("首次写入 Wi‑Fi 前，用电子纸屏幕上的 PIN 验证设备身份。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(model.networkTrusted ? "重新验证…" : "验证设备…") { model.verifyNetworkDevice() }
                        .disabled(model.busy || model.host.isEmpty)
                }

                DisclosureGroup("新建网络配置", isExpanded: $adding) {
                    profileFields.padding(.top, 10)
                }
            }

            section("已保存的 Wi‑Fi") {
                if let networks = model.networkDetails?.savedNetworks {
                    if networks.isEmpty { Text("设备还没有保存 Wi‑Fi。") }
                    ForEach(networks) { accessPointLabel($0) }
                } else {
                    Text("读取网络状态后显示。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Button("刷新已保存网络") { model.loadNetwork() }.disabled(model.busy)
            }
        }
    }

    private var pinEntry: some View {
        HStack(spacing: 12) {
            Text("输入电子纸屏幕上显示的 PIN。").font(.callout)
            Spacer()
            SecureField("验证 PIN", text: $pin)
                .textFieldStyle(.roundedBorder)
                .frame(width: 130)
            Button("验证") { model.sendPIN(pin) }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(pin.isEmpty || !pin.utf8.allSatisfy { (48...57).contains($0) })
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }

    private var profileFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Wi‑Fi 名称（SSID）", text: $ssid).textFieldStyle(.roundedBorder)
            Picker("安全方式", selection: $security) {
                ForEach(Security.allCases) { Text($0.label).tag($0) }
            }
            if security == .psk || security == .peap {
                SecureField("Wi‑Fi 密码", text: $password).textFieldStyle(.roundedBorder)
            }
            if security.enterprise {
                TextField("EAP 身份（用户名）", text: $identity).textFieldStyle(.roundedBorder)
                TextField("匿名身份（可选）", text: $anonymousIdentity).textFieldStyle(.roundedBorder)
                certificateField("CA 证书", file: caFile) { chooseCertificate(client: false) }
                if security == .tls {
                    certificateField("客户端证书（PKCS#12）", file: clientFile) { chooseCertificate(client: true) }
                    SecureField("客户端证书密码", text: $clientPassword).textFieldStyle(.roundedBorder)
                }
                Text("若网络只标注「EAP (AES)」，请向管理员确认 EAP 类型和证书。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("写入电子纸…") { confirmWrite = true }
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
            Text(network.connected == true ? "已连接" : network.securityLabel)
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func certificateField(_ label: String, file: URL?, pick: @escaping () -> Void) -> some View {
        HStack {
            Text(label)
            Spacer()
            if let file { Text(file.lastPathComponent).lineLimit(1).foregroundStyle(.secondary) }
            Button("选择…", action: pick)
                .accessibilityLabel("选择\(label)")
        }
    }

    private func chooseCertificate(client: Bool) {
        let panel = NSOpenPanel()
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
