import SwiftUI
import UIKit
import AVFoundation
import CryptoKit
import Darwin

// The receiver is the Nilo app on the user's local network. It accepts one
// replay file at a time and marks the pair ready only after both are received.
struct NiloReplayTransferView: View {
    let entries: [FileEntry]

    @Environment(\.dismiss) private var dismiss
    @AppStorage("nilo.pairedReceiver") private var pairedReceiver = ""
    @State private var showingScanner = false
    @State private var sending = false
    @State private var message = "Selecione um arquivo .bin e um .json da mesma partida."

    private var endpoint: NiloReplayEndpoint? {
        NiloReplayEndpoint(qrValue: pairedReceiver)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Arquivos selecionados") {
                    ForEach(entries) { entry in
                        Text(entry.name).font(.footnote).textSelection(.enabled)
                    }
                }
                Section("Conexão com o Android") {
                    Text(endpoint == nil ? "Nilo ainda não pareado." : "QR salvo. A conexão será verificada no envio.")
                    Button(endpoint == nil ? "Ler QR do Nilo" : "Ler outro QR") {
                        showingScanner = true
                    }
                    .disabled(sending)
                    Text("No Android, ative o recebimento e leia o QR uma vez. Os dois celulares precisam estar na mesma rede Wi-Fi.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("A conexão local não é criptografada. Use uma rede de confiança.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button {
                        startSending()
                    } label: {
                        HStack {
                            if sending { ProgressView() }
                            Text(sending ? "Enviando…" : "Enviar par para o Nilo")
                        }
                    }
                    .disabled(sending || endpoint == nil)
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Enviar ao Nilo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fechar") { dismiss() }.disabled(sending)
                }
            }
            .interactiveDismissDisabled(sending)
            .sheet(isPresented: $showingScanner) {
                NavigationStack {
                    ZStack(alignment: .bottom) {
                        NiloQRScanner { value in
                            showingScanner = false
                            if NiloReplayEndpoint(qrValue: value) != nil {
                                pairedReceiver = value
                                message = "Conectado. Toque em Enviar par para o Nilo."
                            } else {
                                message = "Esse QR não é do recebimento local do Nilo. Tente novamente."
                            }
                        }
                        Text("Aponte a câmera para o QR mostrado no Android.")
                            .font(.callout.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .padding(12)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .padding()
                    }
                    .navigationTitle("Ler QR do Nilo")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancelar") { showingScanner = false }
                        }
                    }
                }
            }
        }
    }

    private func startSending() {
        guard !sending, let endpoint else { return }
        let files: [NiloReplayFile]
        do {
            files = try NiloReplayFile.validatedPair(entries)
        } catch {
            message = error.localizedDescription
            return
        }
        sending = true
        message = "Enviando os arquivos para o Android…"
        Task {
            do {
                let resolved = await endpoint.resolvingReceiver()
                if let updated = resolved.persistentValue { pairedReceiver = updated }
                let result = try await NiloReplaySender.send(files, to: resolved)
                message = result
            } catch is URLError {
                message = "Não consegui encontrar o Nilo. Confira se os dois celulares estão na mesma rede e se o recebimento está ativo."
            } catch {
                message = error.localizedDescription
            }
            sending = false
        }
    }
}

private struct NiloReplayError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

private struct NiloReplayFile {
    let name: String
    let url: URL
    let limit: Int

    static func validatedPair(_ entries: [FileEntry]) throws -> [NiloReplayFile] {
        guard entries.count == 2, entries.allSatisfy({ !$0.isDirectory }) else {
            throw NiloReplayError(text: "Selecione somente os dois arquivos do mesmo replay.")
        }
        guard let bin = entries.first(where: { $0.name.lowercased().hasSuffix("_rep.bin") }),
              let json = entries.first(where: { $0.name.lowercased().hasSuffix("_rep.json") }),
              bin.name.dropLast(4) == json.name.dropLast(5) else {
            throw NiloReplayError(text: "Escolha um .bin e um .json com o mesmo nome de partida.")
        }
        let pattern = "^[A-Za-z0-9._-]{1,200}_rep\\.(bin|json)$"
        guard [bin.name, json.name].allSatisfy({
            $0.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }) else {
            throw NiloReplayError(text: "Os nomes dos arquivos não são aceitos pelo Nilo.")
        }
        // Send JSON first so that an invalid replay is rejected before the BIN.
        return [
            NiloReplayFile(name: json.name, url: URL(fileURLWithPath: json.path), limit: 16 * 1024 * 1024),
            NiloReplayFile(name: bin.name, url: URL(fileURLWithPath: bin.path), limit: 128 * 1024 * 1024)
        ]
    }
}

private struct NiloReplayEndpoint {
    let uploadURL: URL
    let statusBaseURL: URL
    let code: String
    let deviceID: String?
    let host: String
    let port: Int

    init?(qrValue: String) {
        let value = qrValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 5 && parts[0] == "nilo-v2" {
            guard parts[1].range(of: "^[a-f0-9]{16}$", options: .regularExpression) != nil,
                  parts[2].range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
                  Self.isPrivateIPv4(parts[3]), let p = Int(parts[4]), (1...65535).contains(p),
                  String(p) == parts[4],
                  let upload = URL(string: "http://\(parts[3]):\(p)/compartilhar/\(parts[2])"),
                  let status = URL(string: "http://\(parts[3]):\(p)/") else { return nil }
            self.uploadURL = upload
            self.statusBaseURL = status
            self.code = parts[2]
            self.deviceID = parts[1]
            self.host = parts[3]
            self.port = p
            return
        }
        guard let c = URLComponents(string: value), c.scheme?.lowercased() == "http",
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              let host = c.host, let port = c.port, (1...65535).contains(port),
              Self.isPrivateIPv4(host),
              c.path.range(of: "^/compartilhar/[0-9]{8}$", options: .regularExpression) != nil,
              c.percentEncodedPath == c.path,
              let uploadURL = c.url,
              let statusBaseURL = URL(string: "http://\(host):\(port)/") else { return nil }
        self.uploadURL = uploadURL
        self.statusBaseURL = statusBaseURL
        self.code = String(c.path.suffix(8))
        self.deviceID = nil
        self.host = host
        self.port = port
    }

    var persistentValue: String? {
        guard let deviceID else { return nil }
        return "nilo-v2|\(deviceID)|\(code)|\(host)|\(port)"
    }

    func resolvingReceiver() async -> NiloReplayEndpoint {
        guard let deviceID,
              let address = try? await NiloNetworkDiscovery.find(serviceName: "Nilo-" + deviceID),
              let result = NiloReplayEndpoint(qrValue: "nilo-v2|\(deviceID)|\(code)|\(address.host)|\(address.port)")
        else { return self }
        return result
    }

    fileprivate static func isPrivateIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let octet = Int(part), (0...255).contains(octet),
                  String(octet) == String(part) else { return false }
            octets.append(octet)
        }
        return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
            || (octets[0] == 169 && octets[1] == 254)
    }
}

// Bonjour locates the same Android again when its Wi-Fi address or port changes.
private final class NiloNetworkDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let expectedName: String
    private let browser = NetServiceBrowser()
    private var service: NetService?
    private var timeout: DispatchWorkItem?
    private var continuation: CheckedContinuation<(host: String, port: Int), Error>?

    private init(name: String, continuation: CheckedContinuation<(host: String, port: Int), Error>) {
        self.expectedName = name
        self.continuation = continuation
    }
    static func find(serviceName: String) async throws -> (host: String, port: Int) {
        try await withCheckedThrowingContinuation { continuation in
            let discovery = NiloNetworkDiscovery(name: serviceName, continuation: continuation)
            DispatchQueue.main.async { discovery.start() }
        }
    }
    private func start() {
        browser.delegate = self
        let timeout = DispatchWorkItem { [self] in
            finish(.failure(NiloReplayError(text: "Nilo não encontrado na rede.")))
        }
        self.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
        browser.searchForServices(ofType: "_nilo-replay._tcp.", inDomain: "local.")
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard service.name == expectedName, self.service == nil else { return }
        self.service = service
        service.delegate = self
        service.resolve(withTimeout: 5)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        finish(.failure(NiloReplayError(text: "Não consegui procurar o Nilo na rede.")))
    }
    func netServiceDidResolveAddress(_ sender: NetService) {
        guard (1...65535).contains(sender.port), let addresses = sender.addresses else { return }
        for data in addresses {
            guard data.count >= MemoryLayout<sockaddr_in>.size else { continue }
            var address = sockaddr_in()
            _ = withUnsafeMutableBytes(of: &address) { target in
                data.prefix(MemoryLayout<sockaddr_in>.size).copyBytes(to: target)
            }
            guard Int32(address.sin_family) == AF_INET else { continue }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &address.sin_addr, &buffer, socklen_t(buffer.count)) != nil else { continue }
            let host = String(cString: buffer)
            if NiloReplayEndpoint.isPrivateIPv4(host) {
                finish(.success((host: host, port: sender.port)))
                return
            }
        }
    }
    private func finish(_ result: Result<(host: String, port: Int), Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        service?.stop()
        browser.stop()
        continuation.resume(with: result)
    }
}

private final class NiloNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum NiloReplaySender {
    static func send(_ files: [NiloReplayFile], to endpoint: NiloReplayEndpoint) async throws -> String {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config, delegate: NiloNoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        for file in files {
            let bytes = try await Task.detached(priority: .userInitiated) {
                let values = try file.url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true, let size = values.fileSize,
                      size > 0, size <= file.limit else {
                    throw NiloReplayError(text: "Um arquivo está vazio ou ultrapassa o limite do Nilo.")
                }
                let data = try Data(contentsOf: file.url, options: [.mappedIfSafe])
                guard !data.isEmpty, data.count <= file.limit else {
                    throw NiloReplayError(text: "O tamanho do arquivo mudou durante o envio.")
                }
                return data
            }.value

            var request = URLRequest(url: endpoint.uploadURL)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(file.name, forHTTPHeaderField: "X-Nilo-Name")
            let (responseData, response) = try await session.upload(for: request, from: bytes)
            guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
                if let response = response as? HTTPURLResponse, response.statusCode == 403 {
                    throw NiloReplayError(text: "O QR expirou. Ative o recebimento e leia o novo QR do Nilo.")
                }
                let detail = String(data: Data(responseData.prefix(300)), encoding: .utf8) ?? ""
                throw NiloReplayError(text: detail.isEmpty ? "O Android não aceitou o arquivo. Confira o Nilo." : detail)
            }
        }

        // Nilo uses the first 16 bytes of SHA-256 of the shared filename stem
        // as its status identifier for separately shared files.
        let stem = String(files[0].name.dropLast(5))
        let digest = SHA256.hash(data: Data(stem.utf8))
        let identifier = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        let statusURL = endpoint.statusBaseURL.appendingPathComponent("status").appendingPathComponent(identifier)
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            var request = URLRequest(url: statusURL)
            request.setValue(endpoint.code, forHTTPHeaderField: "X-Nilo-Code")
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
                return "Arquivos recebidos. Confira no Nilo se a cópia terminou."
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let state = json?["estado"] as? String ?? ""
            switch state {
            case "copiado": return "Replay copiado e conferido no Android!"
            case "erro": return "O Android recebeu os arquivos, mas a cópia falhou. Confira o Nilo."
            default: break
            }
        }
        return "Arquivos recebidos. A cópia ainda não foi confirmada; confira o Nilo."
    }
}

private struct NiloQRScanner: UIViewControllerRepresentable {
    let onScan: (String) -> Void

    func makeUIViewController(context: Context) -> NiloQRScannerController {
        let controller = NiloQRScannerController()
        controller.onScan = onScan
        return controller
    }

    func updateUIViewController(_ controller: NiloQRScannerController, context: Context) {
        controller.onScan = onScan
    }
}

private final class NiloQRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScan: ((String) -> Void)?
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "nilo.qr.camera")
    private var preview: AVCaptureVideoPreviewLayer?
    private var configured = false
    private var scanned = false
    private var closed = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: configure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
                DispatchQueue.main.async {
                    guard let self, !self.closed else { return }
                    if allowed { self.configure() } else { self.showUnavailable() }
                }
            }
        default: showUnavailable()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        closed = true
        let session = self.session
        sessionQueue.async { if session.isRunning { session.stopRunning() } }
    }

    private func configure() {
        guard !configured else { return }
        configured = true
        guard let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera),
              session.canAddInput(input) else { showUnavailable(); return }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { showUnavailable(); return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        guard output.availableMetadataObjectTypes.contains(.qr) else { showUnavailable(); return }
        output.metadataObjectTypes = [.qr]
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        preview = layer
        let session = self.session
        sessionQueue.async { if !session.isRunning { session.startRunning() } }
    }

    private func showUnavailable() {
        let label = UILabel()
        label.text = "Não foi possível acessar a câmera. Confira a permissão em Ajustes."
        label.textColor = .white
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24)
        ])
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !scanned,
              let code = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = code.stringValue else { return }
        scanned = true
        onScan?(value)
    }
}
