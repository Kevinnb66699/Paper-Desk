import AppKit
import Darwin
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if PAPER_DESK_SPARKLE
import Sparkle
#endif

struct PaperFile: Identifiable {
    let path: String
    let isNote: Bool
    let documentID: String?
    var id: String { path }
    var name: String { String(path.split(separator: "/").last ?? "") }
    var folderPath: String { path.lastIndex(of: "/").map { String(path[..<$0]) } ?? "Document" }
    var folder: String {
        path.split(separator: "/").dropFirst().dropLast().joined(separator: "/")
    }
}

private struct DeviceEvent: Decodable, Sendable {
    let type: String
    let code: String?
    let path: String?
    let documentID: String?
    let previousPath: String?
    let folders: [String]?
    let isNote: Bool?
    let status: String?
    let message: String?
    let address: String?
    let name: String?
    let model: String?
    let firmware: String?
    let penBatteryLevel: Int?
    let wifiEnabled: Bool?
    let connectedNetwork: String?
    let networks: [PaperAccessPoint]?
    let trusted: Bool?
    let check: String?
    let ok: Bool?
    let dateTime: String?
    let timeZone: String?
    let source: String?
    let verified: Bool?
    let image: Data?
}

struct PaperClock: Sendable {
    let instant: Date?
    let timeZone: TimeZone?
    let fromResponseHeader: Bool
    let verified: Bool
    let message: String?
}

struct PaperMoveResult: Identifiable {
    enum Status: String { case moved, skipped, failed, unconfirmed }

    let source: String
    let status: Status
    let file: PaperFile?
    let message: String?
    var id: String { source }
}

private struct FileMoveRequest: Encodable {
    let path: String
    let documentID: String
}

private struct FileMoveSelection: Identifiable {
    let id = UUID()
    let files: [PaperFile]
    let initialFolder: String
}

private struct LocalPDFSelection: Identifiable {
    let id = UUID()
    let urls: [URL]
    let initialFolder: String
}

struct PaperUploadResult: Identifiable {
    enum Status: String { case uploaded, skipped, failed }

    let id: Int
    let name: String
    let status: Status
    let file: PaperFile?
    let message: String?
}

@MainActor
final class PaperDeskModel: ObservableObject {
    enum Operation: String, Sendable {
        case list, export, upload, pair, discover, diagnose, network, scan, trust, clock, folders, screenshot
        case wifiProfile = "wifi-profile"
        case setClock = "set-clock"
        case createFolder = "create-folder"
        case deleteFolder = "delete-folder"
        case deleteFile = "delete-file"
        case renameFile = "rename-file"
        case convertNote = "convert-note"
        case moveFiles = "move-files"
    }

    @Published var address = UserDefaults.standard.string(forKey: "deviceAddress") ?? "" {
        didSet {
            UserDefaults.standard.set(address, forKey: "deviceAddress")
            guard address != oldValue else { return }
            networkDetails = nil
            nearbyNetworks = nil
            connectionChecks = []
            networkTrusted = false
            clock = nil
        }
    }
    @Published var destination = PaperDeskModel.initialDestination() {
        didSet { UserDefaults.standard.set(destination.path, forKey: "exportDirectory") }
    }
    @Published private(set) var files: [PaperFile] = []
    @Published private(set) var operation: Operation?
    @Published private(set) var status = tr("等待连接", "Waiting for connection")
    @Published private(set) var problem: String?
    @Published private(set) var progress = 0
    @Published private(set) var total = 0
    @Published var showPIN = false
    @Published private(set) var discoveredReaders: [DiscoveredReader] = []
    @Published private(set) var connectionChecks: [PaperConnectionCheck] = []
    @Published private(set) var networkDetails: PaperNetworkDetails?
    @Published private(set) var nearbyNetworks: [PaperAccessPoint]?
    @Published private(set) var networkTrusted = false
    @Published private(set) var clock: PaperClock?
    @Published private(set) var deviceFolders: [String] = []
    @Published private(set) var createdFolder: String?
    @Published private(set) var deletedFolder: String?
    @Published private(set) var renamedFile: (previousPath: String, file: PaperFile)?
    @Published private(set) var convertedNote: PaperFile?
    @Published private(set) var conversionNeedsVerification = false
    @Published private(set) var moveResults: [PaperMoveResult] = []
    @Published private(set) var uploadResults: [PaperUploadResult] = []
    @Published private(set) var uploadNeedsVerification = false
    @Published private(set) var latestScreenshot: Data?

    private var loadedAddress: String?
    private var connectedAddress: String?
    private var folderAddress: String?
    private var deletedFile: String?
    private var pendingMoves: [String: String] = [:]
    private var completed = false
    private var stopping = false
    private var saved = 0
    private var skipped = 0
    private var failed = 0
    private var process: Process?
    private var input: FileHandle?
    private var pendingScreenshot: Data?
    private var screenshotCompletion: ((Bool, String) -> Void)?

    var host: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    var ready: Bool { loadedAddress == host }
    var foldersReady: Bool { ready && folderAddress != nil && folderAddress == connectedAddress && !deviceFolders.isEmpty }
    var busy: Bool { operation != nil }
    var canCancel: Bool {
        guard let operation else { return false }
        return operation != .wifiProfile && operation != .setClock
            && operation != .createFolder && operation != .deleteFolder && operation != .moveFiles
            && operation != .upload && operation != .deleteFile && operation != .renameFile
            && operation != .convertNote
    }

    private static func initialDestination() -> URL {
        if let path = UserDefaults.standard.string(forKey: "exportDirectory") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let project = Bundle.main.bundleURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: project.appendingPathComponent("export_notes.py").path) {
            return project.appendingPathComponent("exports", isDirectory: true)
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Paper Desk", isDirectory: true)
    }

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = tr("选择文件夹", "Choose Folder")
        if FileManager.default.fileExists(atPath: destination.path) {
            panel.directoryURL = destination
        }
        let rememberFolder: (NSApplication.ModalResponse) -> Void = { [weak self] result in
            if result == .OK, let folder = panel.url { self?.destination = folder }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: rememberFolder)
        } else {
            panel.begin(completionHandler: rememberFolder)
        }
    }

    func showDestination() {
        NSWorkspace.shared.open(destination)
    }

    func takeScreenshot(completion: @escaping (Bool, String) -> Void) {
        guard !busy else {
            completion(false, tr("Paper Desk 正在处理另一项操作。", "Paper Desk is already running another operation."))
            return
        }
        let savedAddress = UserDefaults.standard.string(forKey: "lastConnectedAddress") ?? ""
        let target = !host.isEmpty ? host : (connectedAddress ?? savedAddress)
        guard !target.isEmpty else {
            problem = tr("请先在 Paper Desk 连接电子纸。", "Connect your Digital Paper in Paper Desk first.")
            completion(false, problem ?? "")
            return
        }
        pendingScreenshot = nil
        screenshotCompletion = completion
        run(.screenshot, deviceAddress: target, status: tr("正在截取电子纸屏幕…", "Capturing Digital Paper screen…"))
        if operation == nil {
            screenshotCompletion = nil
            completion(false, problem ?? tr("无法启动截图。", "Could not start the screenshot."))
        }
    }

    func saveLatestScreenshot() {
        guard let latestScreenshot else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let timestamp = formatter.string(from: .now)
        panel.nameFieldStringValue = tr("电子纸截图-\(timestamp).png", "Digital Paper Screenshot-\(timestamp).png")
        let save: (NSApplication.ModalResponse) -> Void = { [weak self] result in
            guard result == .OK, let url = panel.url else { return }
            do {
                try latestScreenshot.write(to: url, options: .atomic)
                self?.problem = nil
                self?.status = tr("已保存截图 · \(url.lastPathComponent)", "Screenshot saved · \(url.lastPathComponent)")
            } catch {
                self?.problem = tr("无法保存截图。\(error.localizedDescription)", "Could not save screenshot. \(error.localizedDescription)")
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: save)
        } else {
            panel.begin(completionHandler: save)
        }
    }

    func refresh() {
        guard !busy else { return }
        files = []
        deviceFolders = []
        folderAddress = nil
        loadedAddress = nil
        connectedAddress = nil
        run(.list, arguments: ["--all"], status: tr("正在读取电子纸文件…", "Reading Digital Paper files…"))
    }

    func loadFolders(force: Bool = false) {
        guard ready, !busy, let connectedAddress else { return }
        createdFolder = nil
        deletedFolder = nil
        moveResults = []
        uploadResults = []
        uploadNeedsVerification = false
        problem = nil
        if foldersReady && !force { return }
        folderAddress = nil
        run(.folders, deviceAddress: connectedAddress, status: tr("正在读取电子纸文件夹…", "Reading Digital Paper folders…"))
    }

    func createFolder(name: String, parent: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard foldersReady, !busy, !name.isEmpty, deviceFolders.contains(parent), let folderAddress else { return }
        run(.createFolder, arguments: ["--parent=\(parent)", "--name=\(name)"],
            deviceAddress: folderAddress, status: tr("正在创建电子纸文件夹…", "Creating folder on Digital Paper…"))
    }

    func deleteFolder(_ path: String) {
        guard foldersReady, !busy, path.hasPrefix("Document/"), deviceFolders.contains(path),
              let folderAddress else { return }
        run(.deleteFolder, arguments: ["--path=\(path)"], deviceAddress: folderAddress,
            status: tr("正在删除电子纸文件夹…", "Deleting folder from Digital Paper…"))
    }

    func deleteFile(_ file: PaperFile) {
        guard ready, !busy, let connectedAddress, let documentID = file.documentID,
              files.contains(where: { $0.path == file.path && $0.documentID == documentID }) else { return }
        deletedFile = nil
        run(.deleteFile, arguments: ["--path=\(file.path)", "--id=\(documentID)"],
            deviceAddress: connectedAddress, status: tr("正在删除并核对电子纸文件…", "Deleting file from Digital Paper and verifying…"))
    }

    func renameFile(_ file: PaperFile, to name: String) {
        guard ready, !busy, let connectedAddress, let documentID = file.documentID,
              files.contains(where: { $0.path == file.path && $0.documentID == documentID }) else { return }
        renamedFile = nil
        guard !name.contains("\0") else {
            problem = tr("文件名不能包含控制字符。", "File names cannot contain control characters.")
            return
        }
        run(.renameFile, arguments: ["--path=\(file.path)", "--id=\(documentID)", "--name=\(name)"],
            deviceAddress: connectedAddress, status: tr("正在重命名并核对电子纸文件…", "Renaming file on Digital Paper and verifying…"))
    }

    func convertToNote(_ file: PaperFile) {
        guard ready, !busy, !file.isNote, let connectedAddress, let documentID = file.documentID,
              files.contains(where: { $0.path == file.path && $0.documentID == documentID }) else { return }
        convertedNote = nil
        conversionNeedsVerification = false
        run(.convertNote, arguments: ["--path=\(file.path)", "--id=\(documentID)"],
            deviceAddress: connectedAddress, status: tr("正在转换并核对原生笔记…", "Converting to a native note and verifying…"))
    }

    func moveFiles(_ selected: [PaperFile], to folder: String) {
        guard foldersReady, !busy, !selected.isEmpty, deviceFolders.contains(folder), let folderAddress else { return }
        let current = Dictionary(files.compactMap { file in file.documentID.map { (file.path, $0) } },
                                 uniquingKeysWith: { first, _ in first })
        let items = selected.compactMap { file -> FileMoveRequest? in
            guard let id = file.documentID, current[file.path] == id else { return nil }
            return FileMoveRequest(path: file.path, documentID: id)
        }
        guard items.count == selected.count, Set(items.map(\.path)).count == items.count,
              var request = try? JSONEncoder().encode(items) else {
            problem = tr("所选文件已变更。请刷新列表后重新选择。", "The selected files have changed. Refresh the list and select them again.")
            return
        }
        request.append(0x0A)
        pendingMoves = Dictionary(uniqueKeysWithValues: items.map { ($0.path, $0.documentID) })
        moveResults = []
        total = items.count
        progress = 0
        run(.moveFiles, arguments: ["--parent=\(folder)"], request: request,
            deviceAddress: folderAddress, status: tr("正在移动并核对 PDF · 0 / \(total)", "Moving and verifying PDFs · 0 / \(total)"))
    }

    func uploadPDFs(_ files: [URL], to folder: String) {
        guard ready, !busy, !files.isEmpty, deviceFolders.contains(folder), let folderAddress,
              folderAddress == connectedAddress else { return }
        guard var request = try? JSONEncoder().encode(files.map(\.path)) else { return }
        request.append(0x0A)
        total = files.count
        progress = 0
        uploadResults = []
        uploadNeedsVerification = false
        run(.upload, arguments: ["--parent=\(folder)"], request: request,
            deviceAddress: folderAddress, status: tr("正在上传并核对 PDF · 0 / \(total)", "Uploading and verifying PDFs · 0 / \(total)"))
    }

    func verifyFileTransferDevice() {
        guard ready, !busy, let connectedAddress else { return }
        run(.trust, deviceAddress: connectedAddress, status: tr("正在向电子纸请求验证 PIN…", "Requesting a verification PIN from Digital Paper…"))
    }

    func clearConnectionMessage() {
        problem = nil
        connectionChecks = []
    }

    func pair() {
        guard !busy, !host.isEmpty else { return }
        run(.pair, status: tr("正在向电子纸请求配对 PIN…", "Requesting a pairing PIN from Digital Paper…"))
    }

    func discover() {
        guard !busy else { return }
        discoveredReaders = []
        run(.discover, status: tr("正在查找局域网中的电子纸…", "Looking for Digital Paper on the local network…"))
    }

    func diagnoseConnection() {
        guard !busy, !host.isEmpty else { return }
        connectionChecks = []
        networkDetails = nil
        run(.diagnose, status: tr("正在检测连接…", "Checking connection…"))
    }

    func loadNetwork() {
        guard !busy else { return }
        run(.network, status: tr("正在读取电子纸的网络设置…", "Reading Digital Paper network settings…"))
    }

    func scanNetworks() {
        guard !busy else { return }
        nearbyNetworks = nil
        run(.scan, status: tr("电子纸正在扫描附近的 Wi‑Fi…", "Digital Paper is scanning for nearby Wi-Fi networks…"))
    }

    func readClock() {
        guard !busy else { return }
        clock = nil
        run(.clock, status: tr("正在读取电子纸时间…", "Reading Digital Paper time…"))
    }

    func setClock(_ date: Date? = nil) {
        guard !busy else { return }
        let arguments = date.map { ["--at", ISO8601DateFormatter().string(from: $0)] } ?? []
        clock = nil
        run(.setClock, arguments: arguments, status: tr("正在设置电子纸时间…", "Setting Digital Paper time…"))
    }

    func verifyNetworkDevice() {
        guard !busy, !host.isEmpty else { return }
        run(.trust, status: tr("正在向电子纸请求验证 PIN…", "Requesting a verification PIN from Digital Paper…"))
    }

    func applyWiFi(_ profile: PaperWiFiProfile) {
        guard !busy, !host.isEmpty, networkTrusted,
              var request = try? JSONEncoder().encode(profile) else { return }
        request.append(0x0A)
        run(.wifiProfile, request: request, status: tr("正在向电子纸写入 Wi‑Fi…", "Saving Wi-Fi settings to Digital Paper…"))
    }

    func export(_ documents: [PaperFile], overwrite: Bool) {
        guard ready, !busy, !documents.isEmpty else { return }
        guard var request = try? JSONEncoder().encode(documents.map(\.path)) else { return }
        request.append(0x0A)
        total = documents.count
        progress = 0
        saved = 0
        skipped = 0
        failed = 0
        var arguments = ["--output", destination.path]
        if overwrite { arguments.append("--overwrite") }
        run(.export, arguments: arguments, request: request, status: tr("正在准备导出…", "Preparing export…"))
    }

    func sendPIN(_ value: String) {
        guard let input, operation == .pair || operation == .trust else { return }
        showPIN = false
        status = tr("正在验证 PIN…", "Verifying PIN…")
        do {
            try input.write(contentsOf: Data((value + "\n").utf8))
            try input.close()
            self.input = nil
        } catch {
            problem = tr("无法提交 PIN。请重试配对。", "Could not submit the PIN. Try pairing again.")
            if let process, process.isRunning { process.terminate() }
        }
    }

    func cancel() {
        guard canCancel, let process, process.isRunning else { return }
        stopping = true
        showPIN = false
        status = tr("正在停止…", "Stopping…")
        process.terminate()
    }

    private func run(_ action: Operation, arguments: [String] = [], request: Data? = nil,
                     deviceAddress: String? = nil, status: String) {
        problem = nil
        stopping = false
        completed = false
        guard let resources = Bundle.main.resourceURL else {
            problem = tr("找不到 App 的运行组件。请重新构建 Paper Desk。", "App runtime components could not be found. Rebuild Paper Desk.")
            return
        }

        let worker = Process()
        let output = Pipe()
        let input = Pipe()
        let target = deviceAddress ?? host
        worker.executableURL = resources.appendingPathComponent("Runtime/bin/python3")
        worker.arguments = ["-E", "-s", "-B", "-u", resources.appendingPathComponent("device_bridge.py").path, action.rawValue]
            + (target.isEmpty ? [] : ["--addr", target]) + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PAPER_DESK_LANGUAGE"] = AppLanguage.code
        worker.environment = environment
        worker.standardOutput = output
        worker.standardError = output
        worker.standardInput = input

        do {
            try worker.run()
        } catch {
            problem = tr("无法启动设备组件。\(error.localizedDescription)", "Could not start the device component. \(error.localizedDescription)")
            return
        }
        process = worker
        self.input = input.fileHandleForWriting
        operation = action
        self.status = status

        DispatchQueue.global(qos: .userInitiated).async {
            var diagnostic = ""
            let writer = input.fileHandleForWriting
            if action != .pair && action != .trust {
                if let request { try? writer.write(contentsOf: request) }
                try? writer.close()
            }

            let decoder = JSONDecoder()
            let reader = output.fileHandleForReading
            var buffer = Data()
            var bytes = [UInt8](repeating: 0, count: 4096)
            // The PIN event is shorter than a full buffer and the worker waits for our reply.
            while true {
                let count = bytes.withUnsafeMutableBytes {
                    Darwin.read(reader.fileDescriptor, $0.baseAddress, $0.count)
                }
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    diagnostic = tr("无法读取电子纸操作结果。", "Could not read the result from Digital Paper.")
                    worker.terminate()
                    break
                }
                let checkedBytes = buffer.count
                buffer.append(contentsOf: bytes.prefix(count))
                // The partial line from the previous read was already checked.
                var searchStart = buffer.startIndex + checkedBytes
                while let newline = buffer[searchStart...].firstIndex(of: 0x0A) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    searchStart = buffer.startIndex
                    if let event = try? decoder.decode(DeviceEvent.self, from: line) {
                        DispatchQueue.main.async { self.receive(event) }
                    } else if let line = String(data: line, encoding: .utf8), !line.isEmpty {
                        diagnostic = String(line.prefix(500))
                    }
                }
            }
            worker.waitUntilExit()
            let result = worker.terminationStatus
            let details = diagnostic
            DispatchQueue.main.async { self.finish(action, address: target, result: result, diagnostic: details) }
        }
    }

    private func receive(_ event: DeviceEvent) {
        switch event.type {
        case "connected":
            connectedAddress = event.address
            if let address = event.address, !address.isEmpty {
                UserDefaults.standard.set(address, forKey: "lastConnectedAddress")
            }
        case "screenshot":
            if operation == .screenshot { pendingScreenshot = event.image }
        case "document":
            if let path = event.path {
                files.append(PaperFile(path: path, isNote: event.isNote == true, documentID: event.documentID))
            }
        case "folders":
            deviceFolders = (event.folders ?? []).sorted {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
            folderAddress = event.address
        case "folder-created":
            createdFolder = event.path
        case "folder-deleted":
            deletedFolder = event.path
        case "file-deleted":
            if operation == .deleteFile { deletedFile = event.path }
        case "file-renamed":
            guard operation == .renameFile, let previousPath = event.previousPath,
                  let path = event.path, let documentID = event.documentID else { return }
            renamedFile = (previousPath, PaperFile(path: path, isNote: event.isNote == true, documentID: documentID))
        case "note-converted":
            guard operation == .convertNote, let path = event.path,
                  let documentID = event.documentID, event.isNote == true else { return }
            convertedNote = PaperFile(path: path, isNote: true, documentID: documentID)
        case "move-file-result":
            guard operation == .moveFiles, let source = event.previousPath, let expectedID = pendingMoves[source],
                  let value = event.status, let outcome = PaperMoveResult.Status(rawValue: value),
                  outcome != .unconfirmed else { return }
            var moved: PaperFile?
            if outcome == .moved {
                guard let path = event.path, let isNote = event.isNote, event.documentID == expectedID else { return }
                moved = PaperFile(path: path, isNote: isNote, documentID: expectedID)
            }
            pendingMoves.removeValue(forKey: source)
            moveResults.append(PaperMoveResult(source: source, status: outcome, file: moved, message: event.message))
            progress += 1
            status = tr("正在移动并核对 PDF · \(progress) / \(total)", "Moving and verifying PDFs · \(progress) / \(total)")
        case "upload-file":
            guard operation == .upload, let name = event.name, let value = event.status,
                  let outcome = PaperUploadResult.Status(rawValue: value) else { return }
            let file = event.path.map { PaperFile(path: $0, isNote: event.isNote == true, documentID: event.documentID) }
            guard outcome != .uploaded || file != nil else { return }
            uploadResults.append(PaperUploadResult(id: progress, name: name, status: outcome,
                file: file, message: event.message))
            progress += 1
            status = tr("正在上传并核对 PDF · \(progress) / \(total)", "Uploading and verifying PDFs · \(progress) / \(total)")
        case "device":
            if let address = event.address, !discoveredReaders.contains(where: { $0.address == address }) {
                discoveredReaders.append(DiscoveredReader(address: address, name: event.name ?? "Digital Paper"))
            }
        case "diagnostic":
            if let check = event.check, let ok = event.ok, let message = event.message {
                connectionChecks.append(PaperConnectionCheck(id: check, ok: ok, message: message))
            }
        case "network":
            networkDetails = PaperNetworkDetails(address: event.address ?? host, model: event.model,
                firmware: event.firmware, penBatteryLevel: event.penBatteryLevel, wifiEnabled: event.wifiEnabled,
                connectedNetwork: event.connectedNetwork, savedNetworks: event.networks)
            networkTrusted = event.trusted == true
        case "scan": nearbyNetworks = event.networks ?? []
        case "clock":
            clock = PaperClock(
                instant: event.dateTime.flatMap { ISO8601DateFormatter().date(from: $0) },
                timeZone: event.timeZone.flatMap(TimeZone.init(identifier:)),
                fromResponseHeader: event.source == "header",
                verified: event.verified == true,
                message: event.message
            )
        case "pin":
            if !stopping {
                status = tr("等待输入电子纸 PIN…", "Waiting for the Digital Paper PIN…")
                showPIN = true
            }
        case "file":
            progress += 1
            switch event.status {
            case "saved": saved += 1
            case "skipped": skipped += 1
            default:
                failed += 1
                let name = event.path?.split(separator: "/").last.map(String.init) ?? "PDF"
                problem = tr("\(name) 导出失败。\(event.message ?? "")", "Could not export \(name). \(event.message ?? "")")
            }
            status = tr("正在导出 · \(progress) / \(total)", "Exporting · \(progress) / \(total)")
        case "error":
            problem = event.message
            if operation == .upload && event.code == "deviceVerificationRequired" {
                uploadNeedsVerification = true
            }
            if operation == .convertNote && event.code == "deviceVerificationRequired" {
                conversionNeedsVerification = true
            }
            if operation == .screenshot && event.code == "deviceVerificationRequired" {
                problem = tr("请在「网络设置 → 电子纸 Wi‑Fi」验证设备身份后重试。", "Verify your device in Network Settings → Device Wi-Fi, then try again.")
            }
        case "done": completed = true
        default: break
        }
    }

    private func finish(_ action: Operation, address: String, result: Int32, diagnostic: String) {
        try? input?.close()
        input = nil
        process = nil
        showPIN = false
        operation = nil
        let succeeded = (result == 0 || ((action == .upload || action == .moveFiles) && result == 1)) && completed
            && (action != .list || (connectedAddress != nil && folderAddress == connectedAddress && !deviceFolders.isEmpty))
            && (action != .folders || (!deviceFolders.isEmpty && folderAddress != nil))
            && (action != .createFolder || createdFolder != nil)
            && (action != .deleteFolder || deletedFolder != nil)
            && (action != .deleteFile || deletedFile != nil)
            && (action != .renameFile || renamedFile != nil)
            && (action != .convertNote || convertedNote != nil)
            && (action != .moveFiles || pendingMoves.isEmpty)
            && (action != .upload || uploadResults.count == total)
        if !succeeded, !stopping, problem == nil {
            problem = diagnostic.isEmpty ? tr("设备操作中断，请检查连接后重试。", "The device operation was interrupted. Check the connection and try again.") : diagnostic
        }

        switch action {
        case .screenshot:
            finishScreenshot(succeeded: succeeded)
        case .list:
            if succeeded {
                files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                loadedAddress = address
                status = tr("已连接 · \(files.count) 份 PDF", "Connected · \(files.count) PDF\(files.count == 1 ? "" : "s")")
            } else {
                files = []
                deviceFolders = []
                folderAddress = nil
                status = stopping ? tr("已停止读取", "Reading stopped") : tr("连接失败", "Connection failed")
            }
        case .pair:
            status = succeeded ? tr("配对成功", "Paired successfully") : (stopping ? tr("已停止配对", "Pairing stopped") : tr("配对失败", "Pairing failed"))
            if succeeded { refresh() }
        case .export:
            let summary = tr("已保存 \(saved) 份 · 跳过 \(skipped) 份 · 失败 \(failed) 份", "Saved \(saved) · Skipped \(skipped) · Failed \(failed)")
            status = stopping ? tr("已停止 · \(summary)", "Stopped · \(summary)") : summary
        case .upload:
            let confirmed = uploadResults.compactMap(\.file)
            if !confirmed.isEmpty {
                let ids = Set(confirmed.map(\.id))
                files.removeAll { ids.contains($0.id) }
                files.append(contentsOf: confirmed)
                files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            }
            if uploadResults.isEmpty {
                status = tr("上传 PDF 未确认", "PDF upload could not be confirmed")
            } else {
                let skipped = uploadResults.filter { $0.status == .skipped }.count
                let failed = uploadResults.filter { $0.status == .failed }.count
                status = tr("已上传 \(confirmed.count) 份 · 跳过 \(skipped) 份 · 失败 \(failed) 份", "Uploaded \(confirmed.count) · Skipped \(skipped) · Failed \(failed)")
                if !succeeded && uploadResults.count < total {
                    status += tr(" · 未确认 \(total - uploadResults.count) 份", " · Unconfirmed \(total - uploadResults.count)")
                }
            }
        case .discover:
            status = stopping ? tr("已停止查找", "Discovery stopped") : (succeeded ? tr("找到 \(discoveredReaders.count) 台电子纸", "Found \(discoveredReaders.count) Digital Paper device\(discoveredReaders.count == 1 ? "" : "s")") : tr("查找设备失败", "Device discovery failed"))
        case .diagnose:
            if stopping {
                status = tr("已停止检测", "Connection check stopped")
            } else if succeeded && !connectionChecks.isEmpty && connectionChecks.allSatisfy(\.ok) {
                problem = nil
                status = tr("连接检测通过", "Connection check passed")
                loadNetwork()
            } else {
                status = tr("请检查连接检测结果", "Review the connection check results")
            }
        case .network:
            status = stopping ? tr("已停止读取", "Reading stopped") : (succeeded ? tr("已读取设备网络", "Device network settings loaded") : tr("读取网络设置失败", "Could not read network settings"))
        case .scan:
            status = stopping ? tr("已停止扫描", "Scan stopped") : (succeeded ? tr("找到 \(nearbyNetworks?.count ?? 0) 个 Wi‑Fi", "Wi-Fi networks found: \(nearbyNetworks?.count ?? 0)") : tr("Wi‑Fi 扫描失败", "Wi-Fi scan failed"))
        case .clock:
            if stopping { status = tr("已停止读取", "Reading stopped") }
            else if succeeded && clock?.instant != nil { status = tr("已读取电子纸时间", "Digital Paper time loaded") }
            else { status = tr("无法读取电子纸时间", "Could not read Digital Paper time") }
        case .setClock:
            if succeeded && clock?.verified == true { status = tr("已设置并核对电子纸时间", "Digital Paper time set and verified") }
            else if succeeded { status = tr("电子纸已接受设置，读回校验未通过", "Digital Paper accepted the settings, but verification failed") }
            else { status = tr("电子纸时间设置未确认", "Digital Paper time setting could not be confirmed") }
        case .trust:
            if succeeded {
                networkTrusted = true
                uploadNeedsVerification = false
                conversionNeedsVerification = false
            }
            status = stopping ? tr("已停止验证", "Verification stopped") : (succeeded ? tr("设备身份已验证", "Device identity verified") : tr("设备验证失败", "Device verification failed"))
        case .wifiProfile:
            loadedAddress = nil
            connectedAddress = nil
            UserDefaults.standard.removeObject(forKey: "lastConnectedAddress")
            files = []
            deviceFolders = []
            folderAddress = nil
            networkDetails = nil
            nearbyNetworks = nil
            status = succeeded ? tr("电子纸已接受 Wi‑Fi 配置。换网后请使用新 IP 连接。", "Digital Paper accepted the Wi-Fi settings. Connect using the new IP address after switching networks.") : tr("写入 Wi‑Fi 未确认", "Wi-Fi settings could not be confirmed")
        case .folders:
            if !succeeded {
                deviceFolders = []
                folderAddress = nil
            }
            status = stopping ? tr("已停止读取文件夹", "Folder listing stopped") : (succeeded ? tr("已读取 \(deviceFolders.count) 个文件夹", "Loaded \(deviceFolders.count) folder\(deviceFolders.count == 1 ? "" : "s")") : tr("读取文件夹失败", "Could not read folders"))
        case .createFolder:
            if succeeded, let path = createdFolder, !deviceFolders.contains(path) {
                deviceFolders.append(path)
                deviceFolders.sort { $0.localizedStandardCompare($1) == .orderedAscending }
            }
            if !succeeded { createdFolder = nil }
            status = succeeded ? tr("已创建设备文件夹", "Folder created on device") : tr("创建文件夹未确认", "Folder creation could not be confirmed")
        case .deleteFolder:
            if succeeded, let path = deletedFolder {
                files.removeAll { $0.path.hasPrefix(path + "/") }
                deviceFolders.removeAll { $0 == path || $0.hasPrefix(path + "/") }
                status = tr("已删除设备文件夹", "Folder deleted from device")
            } else {
                deletedFolder = nil
                status = tr("删除文件夹未确认", "Folder deletion could not be confirmed")
            }
        case .deleteFile:
            if succeeded, let path = deletedFile {
                files.removeAll { $0.path == path }
                status = tr("已删除设备文件", "File deleted from device")
            } else {
                status = tr("删除文件未确认", "File deletion could not be confirmed")
            }
        case .renameFile:
            if succeeded, let rename = renamedFile {
                files.removeAll { $0.path == rename.previousPath || $0.path == rename.file.path }
                files.append(rename.file)
                files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                status = tr("已重命名设备文件", "File renamed on device")
            } else {
                renamedFile = nil
                status = tr("重命名未确认", "Rename could not be confirmed")
            }
        case .convertNote:
            if succeeded, let note = convertedNote {
                files.removeAll { $0.path == note.path }
                files.append(note)
                files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                status = tr("已核对原生笔记类型", "Native note type verified")
            } else {
                convertedNote = nil
                status = tr("笔记转换未确认", "Note conversion could not be confirmed")
            }
        case .moveFiles:
            let confirmed = moveResults.compactMap(\.file)
            if !confirmed.isEmpty {
                let invalidated = Set(moveResults.filter { $0.status == .moved }.map(\.source) + confirmed.map(\.path))
                files.removeAll { invalidated.contains($0.path) }
                files.append(contentsOf: confirmed)
                files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            }
            let skipped = moveResults.count { $0.status == .skipped }
            let failed = moveResults.count { $0.status == .failed }
            status = tr("已移动 \(confirmed.count) 份 · 跳过 \(skipped) 份 · 失败 \(failed) 份", "Moved \(confirmed.count) · Skipped \(skipped) · Failed \(failed)")
            if !pendingMoves.isEmpty {
                status += tr(" · 未确认 \(pendingMoves.count) 份", " · Unconfirmed \(pendingMoves.count)")
                moveResults += pendingMoves.keys.sorted().map {
                    PaperMoveResult(source: $0, status: .unconfirmed, file: nil, message: tr("请刷新设备列表核对所在目录。", "Refresh the device list to check the file location."))
                }
                pendingMoves = [:]
            }
        }
    }

    private func finishScreenshot(succeeded: Bool) {
        let completion = screenshotCompletion
        let image = pendingScreenshot
        screenshotCompletion = nil
        pendingScreenshot = nil
        guard succeeded, !stopping else {
            status = stopping ? tr("已停止截图", "Screenshot capture stopped") : tr("截图失败", "Screenshot failed")
            completion?(false, problem ?? status)
            return
        }
        guard let image, let png = screenshotPNG(image) else {
            status = tr("截图失败", "Screenshot failed")
            problem = tr("电子纸返回的截图无法打开。", "Could not open the screenshot returned by Digital Paper.")
            completion?(false, problem ?? status)
            return
        }
        latestScreenshot = png
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setData(png, forType: .png) {
            status = tr("电子纸截图已复制", "Digital Paper screenshot copied")
            completion?(true, status)
        } else {
            status = tr("截图已取得，可通过「截图」菜单另存。", "Screenshot captured. Use the Screenshot menu to save it.")
            problem = tr("无法写入剪贴板。", "Could not write to the clipboard.")
            completion?(false, problem ?? status)
        }
    }

    private func screenshotPNG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              type == UTType.png.identifier || type == UTType.jpeg.identifier,
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        if type == UTType.png.identifier { return data }

        let png = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(encoder, image, nil)
        return CGImageDestinationFinalize(encoder) ? png as Data : nil
    }
}

private enum LibraryLocation: Equatable {
    case notes, all, folder(String)

    var path: String? {
        switch self {
        case .notes: "Document/Note"
        case .all: nil
        case .folder(let path): path
        }
    }

    func includes(_ file: PaperFile) -> Bool {
        switch self {
        case .notes: file.path.hasPrefix("Document/Note/")
        case .all: true
        case .folder(let path): file.folderPath == path
        }
    }
}

struct PaperDeskView: View {
    @Environment(\.colorScheme) private var appearance
    @ObservedObject var model: PaperDeskModel
    @State private var selection: Set<String> = []
    @State private var location: LibraryLocation = .notes
    @State private var query = ""
    @State private var overwrite = false
    @State private var showNetworkSettings = false
    @State private var showConnectionDetails = true
    @State private var showExportSettings = false
    @State private var showClockSettings = false
    @State private var showNewFolder = false
    @State private var showDeleteFolder = false
    @State private var fileToDelete: PaperFile?
    @State private var confirmingFileDeletion = false
    @State private var fileToRename: PaperFile?
    @State private var fileToConvert: PaperFile?
    @State private var filesToMove: FileMoveSelection?
    @State private var pdfsToUpload: LocalPDFSelection?

    private let accent = Color(red: 0.14, green: 0.49, blue: 0.44)
    private var sidebarColor: Color {
        appearance == .dark ? Color(white: 0.12) : Color(red: 0.94, green: 0.94, blue: 0.90)
    }
    private var background: Color { Color(nsColor: .windowBackgroundColor) }
    private var currentFolder: String {
        guard let path = location.path, model.deviceFolders.contains(path) else { return "Document" }
        return path
    }

    private var browserFolder: Binding<String> {
        Binding(get: {
            if case .folder(let path) = location { return path }
            return ""
        }, set: { location = .folder($0) })
    }

    private var visibleFiles: [PaperFile] {
        guard model.ready else { return [] }
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.files.filter {
            location.includes($0) && (filter.isEmpty || $0.path.localizedStandardContains(filter))
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            library
        }
        .frame(minWidth: 850, minHeight: 520)
        .tint(accent)
        .sheet(isPresented: Binding(
            get: { model.showPIN && model.operation == .pair },
            set: { model.showPIN = $0 }
        )) {
            PairingSheet { model.sendPIN($0) } onCancel: { model.cancel() }
        }
        .sheet(isPresented: $showNetworkSettings) { NetworkSettings(model: model) }
        .sheet(isPresented: $showClockSettings) { ClockSettings(model: model) }
        .sheet(isPresented: $showNewFolder) { NewFolderSheet(model: model, initialParent: currentFolder) }
        .sheet(isPresented: $showDeleteFolder) { DeleteFolderSheet(model: model) }
        .alert(tr("永久删除文件？", "Permanently delete file?"), isPresented: $confirmingFileDeletion, presenting: fileToDelete) { file in
            Button(tr("取消", "Cancel"), role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button(tr("永久删除", "Delete Permanently"), role: .destructive) { model.deleteFile(file) }
        } message: { file in
            Text(tr("\(file.path)\n\n此文件将从电子纸永久删除，无法撤销。", "\(file.path)\n\nThis file will be permanently deleted from Digital Paper. This action cannot be undone."))
        }
        .sheet(item: $fileToRename) { file in RenameFileSheet(model: model, file: file) }
        .sheet(item: $fileToConvert) { file in ConvertNoteSheet(model: model, file: file) }
        .sheet(item: $filesToMove) { request in MoveFilesSheet(model: model, request: request) }
        .sheet(item: $pdfsToUpload) { pdfs in
            UploadPDFSheet(model: model, pdfs: pdfs) { files in
                guard let first = files.first else { return }
                if !location.includes(first) { location = .folder(first.folderPath) }
                query = ""
            }
        }
        .onChange(of: model.host) {
            location = .notes
            selection = []
            showConnectionDetails = true
        }
        .onChange(of: model.operation) { previous, _ in
            guard !model.busy else { return }
            if previous == .list { showConnectionDetails = !model.ready }
            if model.foldersReady, case .folder(let path) = location, !model.deviceFolders.contains(path) {
                location = .all
            }
            if previous == .deleteFile {
                selection.formIntersection(model.files.map(\.id))
            }
            if previous == .renameFile, let rename = model.renamedFile,
               selection.remove(rename.previousPath) != nil,
               visibleFiles.contains(where: { $0.id == rename.file.id }) {
                selection.insert(rename.file.id)
            }
            if let path = model.deletedFolder {
                selection = selection.filter { !$0.hasPrefix(path + "/") }
            }
            if previous == .moveFiles {
                let visibleIDs = Set(visibleFiles.map(\.id))
                for move in model.moveResults {
                    if let file = move.file, selection.remove(move.source) != nil, visibleIDs.contains(file.id) {
                        selection.insert(file.id)
                    }
                }
            }
        }
    }

    private func choosePDFsToUpload() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = tr("选择", "Select")
        let selectPDFs: (NSApplication.ModalResponse) -> Void = { result in
            guard result == .OK, !panel.urls.isEmpty, model.ready, !model.busy else { return }
            let target = currentFolder
            model.loadFolders()
            pdfsToUpload = LocalPDFSelection(urls: panel.urls, initialFolder: target)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: selectPDFs)
        } else {
            panel.begin(completionHandler: selectPDFs)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "doc.text")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 43, height: 43)
                    .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Paper Desk").font(.system(size: 20, weight: .semibold))
                    Text("Sony Digital Paper").font(.caption).foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                DisclosureGroup(tr("设备连接", "Device Connection"), isExpanded: $showConnectionDetails) {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField(tr("IP 地址，留空可自动发现", "IP address (blank to auto-discover)"), text: $model.address)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(tr("设备 IP 地址", "Device IP Address"))
                            .onSubmit { model.refresh() }
                        Button(tr("首次配对", "Pair Device")) { model.pair() }
                            .disabled(model.host.isEmpty)
                    }
                    .padding(.top, 6)
                }
                Button {
                    selection = []
                    model.refresh()
                } label: {
                    Label(model.ready ? tr("刷新列表", "Refresh") : tr("连接电子纸", "Connect to Digital Paper"), systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .disabled(model.busy)

            if model.ready {
                Divider()
                HStack(spacing: 6) {
                    locationButton(tr("笔记", "Notes"), icon: "doc.text", target: .notes)
                    locationButton(tr("全部 PDF", "All PDFs"), icon: "doc.on.doc", target: .all)
                }
                .disabled(model.busy)
                Text(tr("设备文件夹", "Device Folders")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                DeviceFolderList(title: tr("设备文件夹", "Device Folders"), paths: model.deviceFolders, selection: browserFolder)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 72)
                    .disabled(model.busy)
            } else {
                Spacer(minLength: 0)
            }

            Divider()
            DisclosureGroup(tr("导出位置", "Export Location"), isExpanded: $showExportSettings) {
                VStack(alignment: .leading, spacing: 8) {
                    Label {
                        Text(model.destination.path(percentEncoded: false))
                            .lineLimit(2)
                            .truncationMode(.middle)
                    } icon: {
                        Image(systemName: "folder")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .help(model.destination.path)
                    HStack(spacing: 6) {
                        Button(tr("选择文件夹…", "Choose Folder…")) { model.chooseDestination() }
                        Button {
                            model.showDestination()
                        } label: {
                            Image(systemName: "arrow.up.right.square")
                        }
                        .help(tr("在访达打开", "Open in Finder"))
                        .accessibilityLabel(tr("在访达打开导出位置", "Open Export Location in Finder"))
                        .disabled(!FileManager.default.fileExists(atPath: model.destination.path))
                    }
                    Toggle(tr("覆盖本地同名 PDF", "Replace local PDFs with the same name"), isOn: $overwrite).font(.caption)
                }
                .padding(.top, 6)
            }
            .disabled(model.busy)

            HStack(spacing: 6) {
                Button { showClockSettings = true } label: {
                    Label(tr("系统时间…", "System Time…"), systemImage: "clock")
                }
                Button { showNetworkSettings = true } label: {
                    Label(tr("网络设置…", "Network Settings…"), systemImage: "wifi")
                }
            }
            .disabled(model.busy)
        }
        .controlSize(.regular)
        .padding(22)
        .frame(width: AppLanguage.code == "zh-Hans" ? 255 : 295)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(sidebarColor)
    }

    private func locationButton(_ title: String, icon: String, target: LibraryLocation) -> some View {
        Button {
            location = target
        } label: {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity)
        }
        .tint(location == target ? accent : .secondary)
        .accessibilityAddTraits(location == target ? .isSelected : [])
    }

    private var library: some View {
        let files = visibleFiles
        let selected = files.filter { selection.contains($0.id) }
        let selectedFile = selected.count == 1 ? selected.first : nil
        let exportFiles = selected.isEmpty ? files : selected
        let canMove = !model.busy && !selected.isEmpty && selected.allSatisfy { $0.documentID != nil }
        let archive = "Document/Archive"
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(location == .notes ? tr("笔记", "Notes") : location == .all ? tr("全部 PDF", "All PDFs") : tr("设备文件", "Device Files"))
                            .font(.system(size: 24, weight: .semibold))
                        if let path = location.path {
                            Text(path.replacingOccurrences(of: "/", with: " / "))
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                                .help(path)
                        }
                    }
                    Spacer()
                    TextField(tr("搜索文件", "Search Files"), text: $query)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 100, idealWidth: 145, maxWidth: 145)
                        .accessibilityLabel(tr("搜索文件", "Search Files"))
                }
                HStack(spacing: 10) {
                    Button(action: choosePDFsToUpload) {
                        Label(tr("上传 PDF…", "Upload PDFs…"), systemImage: "square.and.arrow.up")
                    }
                    .disabled(!model.ready || model.busy)
                    Button(tr("移到文件夹…", "Move to Folder…")) {
                        model.loadFolders()
                        filesToMove = FileMoveSelection(files: selected, initialFolder: "")
                    }
                    .disabled(!canMove)
                    if model.deviceFolders.contains(archive) {
                        Button(tr("归档…", "Archive…")) {
                            model.loadFolders()
                            filesToMove = FileMoveSelection(files: selected, initialFolder: archive)
                        }
                        .disabled(!canMove || selected.allSatisfy { $0.folderPath == archive })
                    }
                    Group {
                        if selectedFile?.isNote == false {
                            Button(tr("转为笔记…", "Convert to Note…")) { fileToConvert = selectedFile }
                        }
                        Button(tr("重命名…", "Rename…"), systemImage: "pencil") { fileToRename = selectedFile }
                            .labelStyle(.iconOnly)
                            .help(tr("重命名选中的文件…", "Rename the selected file…"))
                        Button(tr("删除文件…", "Delete File…"), systemImage: "trash") {
                            guard let selectedFile else { return }
                            fileToDelete = selectedFile
                            confirmingFileDeletion = true
                        }
                        .labelStyle(.iconOnly)
                        .help(tr("删除选中的文件…", "Delete the selected file…"))
                    }
                    .disabled(model.busy || selectedFile?.documentID == nil)
                }
            }
            .onChange(of: location) { selection = [] }
            .onChange(of: query) { selection = [] }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)

            if files.isEmpty {
                emptyLibrary
            } else {
                Table(files, selection: $selection) {
                    TableColumn(tr("文件名", "File Name")) { file in
                        Label(file.name, systemImage: file.isNote ? "doc.text" : "doc")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    TableColumn(tr("设备文件夹", "Device Folders")) { file in
                        Text(file.folder.isEmpty ? "Document" : file.folder)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 108, ideal: 150, max: 230)
                }
                .accessibilityLabel(tr("电子纸文件列表", "Digital Paper File List"))
                .disabled(model.busy)
            }

            if let problem = model.problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.09))
            }
            Divider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.status).font(.callout)
                    if model.operation == .export {
                        ProgressView(value: Double(model.progress), total: Double(model.total))
                            .frame(maxWidth: 190)
                    } else if !files.isEmpty {
                        Text(selected.isEmpty ? tr("\(files.count) 份 PDF", "\(files.count) PDF\(files.count == 1 ? "" : "s")") : tr("已选 \(selected.count) / \(files.count) 份", "\(selected.count) of \(files.count) selected"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.canCancel { Button(tr("停止", "Stop")) { model.cancel() } }
                Button {
                    model.loadFolders()
                    showNewFolder = true
                } label: {
                    Label(tr("新建文件夹…", "New Folder…"), systemImage: "folder.badge.plus")
                }
                .disabled(!model.ready || model.busy)
                Button {
                    model.loadFolders()
                    showDeleteFolder = true
                } label: {
                    Label(tr("删除文件夹…", "Delete Folder…"), systemImage: "trash")
                }
                .disabled(!model.ready || model.busy)
                Button {
                    model.export(exportFiles, overwrite: overwrite)
                } label: {
                    Label(exportFiles.isEmpty ? tr("导出 PDF", "Export PDFs") : tr("导出 \(exportFiles.count) 份 PDF", "Export \(exportFiles.count) PDF\(exportFiles.count == 1 ? "" : "s")"), systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(exportFiles.isEmpty || model.busy)
                .help(tr("有选中项时导出所选文件，否则导出当前列表。", "Export selected files, or all files in the current list when nothing is selected."))
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .background(background)
    }

    private var emptyLibrary: some View {
        VStack(spacing: 12) {
            if model.operation == .list {
                ProgressView()
                Text(tr("正在读取设备文件", "Reading device files")).font(.headline)
            } else {
                Image(systemName: model.ready ? "doc.text.magnifyingglass" : "doc.on.doc")
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(accent)
                Text(model.ready ? tr("没有匹配的 PDF", "No matching PDFs") : tr("连接电子纸后查看文件", "Connect to Digital Paper to view files"))
                    .font(.headline)
                if !model.ready {
                    Text(tr("将 Mac 和电子纸连接到同一个局域网。", "Connect your Mac and Digital Paper to the same local network."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct RenameFileSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: PaperDeskModel
    let file: PaperFile
    @State private var name = ""
    @State private var submitted = false
    @FocusState private var nameFocused: Bool

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("重命名文件", "Rename File")).font(.title2.bold())
            Text(file.path).font(.callout).foregroundStyle(.secondary)
            TextField(tr("新文件名", "New File Name"), text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .disabled(model.busy)
            Text(tr("可省略 .pdf 后缀", "The .pdf extension is optional")).font(.caption).foregroundStyle(.secondary)
            if model.operation == .renameFile {
                ProgressView(model.status).controlSize(.small)
            } else if submitted, let problem = model.problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(tr("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.busy)
                Button(tr("重命名", "Rename")) {
                    submitted = true
                    model.renameFile(file, to: trimmedName)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(model.busy || trimmedName.isEmpty || trimmedName == file.name)
            }
        }
        .padding(24)
        .frame(width: 440)
        .interactiveDismissDisabled(model.busy)
        .onAppear {
            name = file.name
            nameFocused = true
        }
        .onChange(of: model.operation) { previous, _ in
            if previous == .renameFile && model.renamedFile != nil { dismiss() }
        }
    }
}

private struct ConvertNoteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: PaperDeskModel
    let file: PaperFile
    @State private var submitted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("转为电子纸原生笔记", "Convert to a Digital Paper Note")).font(.title2.bold())
            Text(file.path).font(.callout).foregroundStyle(.secondary)
            if model.busy {
                ProgressView(model.status).controlSize(.small)
            } else if submitted, let problem = model.problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(tr("写入 PDF 的笔记属性，保留文件路径和全部页面。电子纸确认类型后，文件会出现在本机的「所有笔记」。", "Adds note metadata to the PDF and preserves its path and all pages. After Digital Paper verifies the type, the file appears in All Notes on the device."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(tr("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.busy)
                if submitted && model.conversionNeedsVerification {
                    Button(tr("验证设备…", "Verify Device…")) { model.verifyFileTransferDevice() }
                        .disabled(model.busy)
                } else {
                    Button(tr("转换", "Convert")) {
                        submitted = true
                        model.convertToNote(file)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy)
                }
            }
        }
        .padding(24)
        .frame(width: 440)
        .interactiveDismissDisabled(model.busy)
        .onChange(of: model.operation) { previous, _ in
            if previous == .convertNote && model.convertedNote != nil { dismiss() }
        }
        .sheet(isPresented: Binding(
            get: { model.showPIN && model.operation == .trust },
            set: { model.showPIN = $0 }
        )) {
            PairingSheet { model.sendPIN($0) } onCancel: { model.cancel() }
        }
    }
}

private struct UploadPDFSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: PaperDeskModel
    let pdfs: LocalPDFSelection
    let onUploaded: ([PaperFile]) -> Void
    @State private var destination: String

    init(model: PaperDeskModel, pdfs: LocalPDFSelection, onUploaded: @escaping ([PaperFile]) -> Void) {
        self.model = model
        self.pdfs = pdfs
        self.onUploaded = onUploaded
        _destination = State(initialValue: pdfs.initialFolder)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(tr("上传 PDF 到电子纸", "Upload PDFs to Digital Paper")).font(.title2.bold())
            if !model.busy && !model.uploadResults.isEmpty {
                Text(model.status).font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(model.uploadResults) { item in
                            if let file = item.file {
                                Label(file.path, systemImage: "checkmark.circle")
                            } else {
                                Label("\(item.name) · \(item.status == .skipped ? tr("已跳过", "Skipped") : tr("上传失败", "Upload failed"))",
                                    systemImage: item.status == .skipped ? "arrow.turn.down.right" : "exclamationmark.circle")
                            }
                            if let message = item.message {
                                Text(message).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .frame(maxHeight: 220)
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button(tr("完成", "Done")) {
                        onUploaded(model.uploadResults.compactMap(\.file))
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            } else {
                Text(tr("已选择 \(pdfs.urls.count) 份 PDF", "\(pdfs.urls.count) PDF\(pdfs.urls.count == 1 ? "" : "s") selected"))
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(pdfs.urls, id: \.self) { url in
                            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 72)
                if !model.deviceFolders.isEmpty {
                    DeviceFolderPicker(title: tr("目标文件夹", "Destination Folder"), paths: model.deviceFolders, selection: $destination)
                        .disabled(model.busy)
                }
                if model.operation == .upload {
                    ProgressView(value: Double(model.progress), total: Double(model.total)) {
                        Text(model.status).font(.callout)
                    }
                } else if model.busy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(model.status).font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button(tr("取消", "Cancel")) {
                        if model.busy { model.cancel() }
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.busy && !model.canCancel)
                    if !model.busy && model.uploadNeedsVerification {
                        Button(tr("验证设备…", "Verify Device…")) { model.verifyFileTransferDevice() }
                    } else if !model.busy && !model.foldersReady {
                        Button(tr("重新读取文件夹", "Reload Folders")) { model.loadFolders(force: true) }
                    }
                    Button(tr("上传", "Upload")) { model.uploadPDFs(pdfs.urls, to: destination) }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy || model.uploadNeedsVerification || !model.foldersReady
                            || !model.deviceFolders.contains(destination))
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled(model.busy)
        .sheet(isPresented: Binding(
            get: { model.showPIN && model.operation == .trust },
            set: { model.showPIN = $0 }
        )) {
            PairingSheet { model.sendPIN($0) } onCancel: { model.cancel() }
        }
    }
}

private struct NewFolderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: PaperDeskModel
    @State private var parent: String
    @State private var name = ""

    init(model: PaperDeskModel, initialParent: String) {
        self.model = model
        _parent = State(initialValue: initialParent)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(tr("新建电子纸文件夹", "New Digital Paper Folder")).font(.title2.bold())

            if !model.busy, let path = model.createdFolder {
                Label(path, systemImage: "checkmark.circle")
                    .textSelection(.enabled)
                HStack {
                    Spacer()
                    Button(tr("完成", "Done")) { dismiss() }.keyboardShortcut(.defaultAction)
                }
            } else {
                if !model.deviceFolders.isEmpty {
                    DeviceFolderPicker(title: tr("上级目录", "Parent Folder"), paths: model.deviceFolders, selection: $parent)
                        .disabled(model.busy)
                    TextField(tr("文件夹名称", "Folder Name"), text: $name)
                        .textFieldStyle(.roundedBorder)
                        .disabled(model.busy)
                }
                if model.busy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(model.status).font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button(tr("取消", "Cancel")) {
                        if model.busy { model.cancel() }
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.busy && !model.canCancel)
                    if !model.busy && (model.deviceFolders.isEmpty || model.problem != nil) {
                        Button(tr("重新读取", "Reload")) { model.loadFolders(force: true) }
                    }
                    if !model.deviceFolders.isEmpty {
                        Button(tr("创建", "Create")) { model.createFolder(name: name, parent: parent) }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.borderedProminent)
                            .disabled(model.busy || !model.foldersReady || !model.deviceFolders.contains(parent)
                                      || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled(model.busy)
        .onChange(of: model.deviceFolders) {
            if !model.deviceFolders.isEmpty && !model.deviceFolders.contains(parent) { parent = "Document" }
        }
    }
}

private struct DeleteFolderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: PaperDeskModel
    @State private var path = ""
    @State private var confirming = false

    private var folders: [String] { model.deviceFolders.filter { $0.hasPrefix("Document/") } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(tr("删除电子纸文件夹", "Delete Digital Paper Folder")).font(.title2.bold())

            if !model.busy, let deleted = model.deletedFolder {
                Label(tr("已删除 \(deleted)", "Deleted \(deleted)"), systemImage: "checkmark.circle")
                    .textSelection(.enabled)
                HStack {
                    Spacer()
                    Button(tr("完成", "Done")) { dismiss() }.keyboardShortcut(.defaultAction)
                }
            } else {
                if !folders.isEmpty {
                    DeviceFolderPicker(title: tr("文件夹", "Folder"), paths: model.deviceFolders, unavailable: "Document",
                        selection: $path)
                        .disabled(model.busy)
                } else if !model.busy && model.problem == nil {
                    Text(tr("电子纸上没有可删除的文件夹。", "There are no folders to delete on Digital Paper."))
                }
                if model.busy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(model.status).font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button(tr("取消", "Cancel")) {
                        if model.busy { model.cancel() }
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.busy && !model.canCancel)
                    if !model.busy && model.problem != nil {
                        Button(tr("重新读取", "Reload")) {
                            path = ""
                            model.loadFolders(force: true)
                        }
                    }
                    Button(tr("删除…", "Delete…"), role: .destructive) { confirming = true }
                        .disabled(model.busy || !model.foldersReady || !folders.contains(path))
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled(model.busy)
        .alert(tr("永久删除文件夹？", "Permanently delete folder?"), isPresented: $confirming, presenting: path) { target in
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("永久删除", "Delete Permanently"), role: .destructive) { model.deleteFolder(target) }
        } message: { target in
            Text(tr("\(target)\n\n目录中的笔记、PDF 和子文件夹也会被删除。此操作无法撤销。", "\(target)\n\nAll notes, PDFs, and subfolders inside this folder will also be deleted. This action cannot be undone."))
        }
    }
}

private struct MoveFilesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: PaperDeskModel
    let request: FileMoveSelection
    @State private var destination: String

    init(model: PaperDeskModel, request: FileMoveSelection) {
        self.model = model
        self.request = request
        _destination = State(initialValue: request.initialFolder)
    }

    private var sourceFolder: String? {
        let parents = Set(request.files.map(\.folderPath))
        return parents.count == 1 ? parents.first : nil
    }
    private var folders: [String] { model.deviceFolders.filter { $0 != sourceFolder } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(tr("移动电子纸文件", "Move Digital Paper Files")).font(.title2.bold())
            if !model.busy && !model.moveResults.isEmpty {
                Text(model.status).font(.headline)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(model.moveResults) { result in
                            VStack(alignment: .leading, spacing: 3) {
                                Label(result.status.title, systemImage: result.status.icon)
                                    .font(.callout.weight(.medium))
                                Text(result.file?.path ?? result.source)
                                if let message = result.message, result.status != .moved {
                                    Text(message).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .textSelection(.enabled)
                }
                .frame(maxHeight: 248)
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button(tr("完成", "Done")) { dismiss() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Text(tr("已选择 \(request.files.count) 份 PDF", "\(request.files.count) PDF\(request.files.count == 1 ? "" : "s") selected"))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(request.files) { file in
                            Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxHeight: 60)
                if !folders.isEmpty {
                    DeviceFolderPicker(title: tr("目标文件夹", "Destination Folder"), paths: model.deviceFolders, unavailable: sourceFolder,
                        selection: $destination)
                        .disabled(model.busy)
                    Text(tr("目标目录中的同名项目会跳过。", "Items with the same name in the destination will be skipped.")).font(.caption).foregroundStyle(.secondary)
                } else if !model.busy && model.problem == nil {
                    Text(tr("没有其他可用的文件夹。", "No other folders are available."))
                }
                if model.operation == .moveFiles {
                    ProgressView(value: Double(model.progress), total: Double(model.total)) {
                        Text(model.status).font(.callout)
                    }
                } else if model.busy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(model.status).font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button(tr("取消", "Cancel")) {
                        if model.busy { model.cancel() }
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.busy && !model.canCancel)
                    if !model.busy && model.problem != nil {
                        Button(tr("重新读取", "Reload")) {
                            destination = ""
                            model.loadFolders(force: true)
                        }
                    }
                    Button(tr("移动 \(request.files.count) 份", "Move \(request.files.count) File\(request.files.count == 1 ? "" : "s")")) { model.moveFiles(request.files, to: destination) }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy || !model.foldersReady || !folders.contains(destination))
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled(model.busy)
    }
}

private extension PaperMoveResult.Status {
    var title: String {
        switch self {
        case .moved: tr("已移动", "Moved")
        case .skipped: tr("已跳过", "Skipped")
        case .failed: tr("移动失败", "Move failed")
        case .unconfirmed: tr("未确认", "Unconfirmed")
        }
    }

    var icon: String {
        switch self {
        case .moved: "checkmark.circle"
        case .skipped: "arrow.turn.down.right"
        case .failed: "exclamationmark.circle"
        case .unconfirmed: "questionmark.circle"
        }
    }
}

private struct ClockSettings: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: PaperDeskModel
    @State private var selectedDate = Date()

    private var displayTimeZone: TimeZone { model.clock?.timeZone ?? .current }
    private var dateFormat: Date.FormatStyle {
        var format = Date.FormatStyle.dateTime.year().month().day().hour().minute().second()
        format.timeZone = displayTimeZone
        return format
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(tr("电子纸系统时间", "Digital Paper System Time")).font(.title2.bold())
            LabeledContent(tr("设备地址", "Device Address"), value: model.host.isEmpty ? tr("自动发现", "Auto-discover") : model.host)

            let clock = model.clock
            if let instant = clock?.instant {
                LabeledContent(clock?.fromResponseHeader == true ? tr("设备时间（响应读回）", "Device Time (from response)") : tr("设备时间", "Device Time")) {
                    Text(instant.formatted(dateFormat))
                        .monospacedDigit()
                }
            }
            LabeledContent(model.clock?.timeZone == nil ? tr("Mac 时区", "Mac Time Zone") : tr("设备时区", "Device Time Zone")) {
                Text(displayTimeZone.abbreviation(for: selectedDate) ?? displayTimeZone.identifier)
                    .help(displayTimeZone.identifier)
            }

            HStack {
                Button(tr("重新读取", "Reload")) { model.readClock() }
                Button(tr("同步 Mac 时间", "Sync with Mac")) { model.setClock() }
                    .buttonStyle(.borderedProminent)
            }
            .disabled(model.busy)

            Divider()
            HStack {
                DatePicker(tr("手动设置", "Set Manually"), selection: $selectedDate, displayedComponents: [.date, .hourAndMinute])
                    .environment(\.timeZone, displayTimeZone)
                Spacer()
                Button(tr("应用", "Apply")) {
                    var calendar = Calendar.current
                    calendar.timeZone = displayTimeZone
                    let minute = calendar.dateInterval(of: .minute, for: selectedDate)?.start
                    model.setClock(minute ?? selectedDate)
                }
                .accessibilityLabel(tr("应用手动设置", "Apply Manual Time"))
            }
            .disabled(model.busy)

            if let message = model.problem ?? clock?.message {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.status).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(tr("完成", "Done")) { dismiss() }.disabled(model.busy)
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled(model.busy)
        .task { model.readClock() }
    }
}

private struct PairingSheet: View {
    @State private var pin = ""
    let onSubmit: (String) -> Void
    let onCancel: () -> Void
    private var valid: Bool { !pin.isEmpty && pin.utf8.allSatisfy { (48...57).contains($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("为电子纸配对", "Pair Digital Paper")).font(.title2.bold())
            Text(tr("输入电子纸屏幕上当前显示的 PIN。", "Enter the PIN currently displayed on the Digital Paper screen."))
            SecureField(tr("配对 PIN", "Pairing PIN"), text: $pin)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(tr("取消", "Cancel"), action: onCancel).keyboardShortcut(.cancelAction)
                Button(tr("配对", "Pair")) { onSubmit(pin) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!valid)
            }
        }
        .padding(24)
        .frame(width: 360)
        .interactiveDismissDisabled()
    }
}

@MainActor
private final class PaperDeskAppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let model = PaperDeskModel()
    private var screenshotItem: NSStatusItem?
    private var feedback: Task<Void, Never>?
    private var hasFinishedLaunching = false
    private var pendingBackgroundScreenshot = false

#if PAPER_DESK_SPARKLE
    @Published private(set) var canCheckForUpdates = false
    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil
    )

    func checkForUpdates() {
        guard !model.busy, canCheckForUpdates else { return }
        updaterController.checkForUpdates(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard updaterController.updater.sessionInProgress, model.busy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = tr("正在操作电子纸", "Digital Paper Operation in Progress")
        alert.informativeText = tr(
            "请等待操作结束，再退出或安装更新。",
            "Wait for the operation to finish before quitting or installing an update."
        )
        alert.runModal()
        return .terminateCancel
    }
#endif

    func applicationWillFinishLaunching(_ notification: Notification) {
        installURLHandler()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
#if PAPER_DESK_SPARKLE
        updaterController.startUpdater()
        updaterController.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
#endif
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "camera", accessibilityDescription: nil)
            button.setAccessibilityLabel(tr("截取电子纸屏幕", "Capture Digital Paper Screen"))
            button.toolTip = tr("单击截取电子纸屏幕并复制到剪贴板", "Capture the Digital Paper screen and copy it to the clipboard")
            button.target = self
            button.action = #selector(captureScreenshot)
        }
        screenshotItem = item
        installURLHandler()
        hasFinishedLaunching = true
        if pendingBackgroundScreenshot {
            pendingBackgroundScreenshot = false
            for window in NSApp.windows where window.identifier?.rawValue == "main" {
                window.close()
            }
            captureScreenshot()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: Self.isScreenshotURL) {
            triggerBackgroundScreenshot()
        }
    }

    private func installURLHandler() {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent replyEvent: NSAppleEventDescriptor) {
        let urls = Self.extractURLs(from: event)
        if urls.contains(where: Self.isScreenshotURL) {
            triggerBackgroundScreenshot()
        }
    }

    private func triggerBackgroundScreenshot() {
        if hasFinishedLaunching {
            captureScreenshot()
        } else {
            pendingBackgroundScreenshot = true
        }
    }

    private static func extractURLs(from event: NSAppleEventDescriptor) -> [URL] {
        guard let descriptor = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { return [] }
        if descriptor.descriptorType == typeAEList {
            guard descriptor.numberOfItems > 0 else { return [] }
            return (1...descriptor.numberOfItems).compactMap { index in
                descriptor.atIndex(index)?.stringValue.flatMap(URL.init(string:))
            }
        }
        return descriptor.stringValue.flatMap(URL.init(string:)).map { [$0] } ?? []
    }

    private static func isScreenshotURL(_ url: URL) -> Bool {
        url.scheme?.caseInsensitiveCompare("paperdesk") == .orderedSame
            && url.host?.caseInsensitiveCompare("screenshot") == .orderedSame
    }

    @objc func captureScreenshot() {
        feedback?.cancel()
        screenshotItem?.button?.isEnabled = false
        screenshotItem?.button?.toolTip = tr("正在截取电子纸屏幕…", "Capturing Digital Paper screen…")
        model.takeScreenshot { [weak self] copied, message in
            guard let self else { return }
            screenshotItem?.button?.isEnabled = true
            screenshotItem?.button?.toolTip = message
            screenshotItem?.button?.image = NSImage(
                systemSymbolName: copied ? "checkmark.circle" : "exclamationmark.circle", accessibilityDescription: nil
            )
            if !copied {
                NSSound.beep()
            }
            feedback = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                self?.screenshotItem?.button?.image = NSImage(systemSymbolName: "camera", accessibilityDescription: nil)
            }
        }
    }
}

#if PAPER_DESK_SPARKLE
extension PaperDeskAppDelegate: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard model.busy else { return }
        throw NSError(
            domain: "local.paperdesk.update", code: 1,
            userInfo: [NSLocalizedDescriptionKey: tr(
                "请等待电子纸操作结束，再检查更新。",
                "Wait for the Digital Paper operation to finish before checking for updates."
            )]
        )
    }
}
#endif

private struct PaperDeskCommands: Commands {
    @ObservedObject var delegate: PaperDeskAppDelegate
    @ObservedObject var model: PaperDeskModel

    var body: some Commands {
#if PAPER_DESK_SPARKLE
        CommandGroup(after: .appInfo) {
            Button(tr("检查更新…", "Check for Updates…"), action: delegate.checkForUpdates)
                .disabled(model.busy || !delegate.canCheckForUpdates)
        }
#endif
        CommandMenu(tr("截图", "Screenshot")) {
            Button(tr("截取电子纸屏幕", "Capture Digital Paper Screen"), action: delegate.captureScreenshot)
                .disabled(model.busy)
            Button(tr("另存最近截图…", "Save Latest Screenshot…")) { model.saveLatestScreenshot() }
                .disabled(model.latestScreenshot == nil || model.busy)
        }
    }
}

@main
struct PaperDeskApp: App {
    @NSApplicationDelegateAdaptor(PaperDeskAppDelegate.self) private var delegate

    var body: some Scene {
        Window("Paper Desk", id: "main") { PaperDeskView(model: delegate.model) }
            .defaultSize(width: 1000, height: 620)
            .handlesExternalEvents(matching: [])
            .commands { PaperDeskCommands(delegate: delegate, model: delegate.model) }
    }
}
