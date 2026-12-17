import Foundation
import Combine
#if os(macOS)
import CoreGraphics
import AppKit
#endif
import Network

final class CastingServer: ObservableObject {
    private struct OutboundMessage {
        let type: UInt8
        let payload: Data
        let queuedAt = ProcessInfo.processInfo.systemUptime
    }

    struct LocalIPInfo {
        let ip: String
        let priority: Int
    }

    let port: UInt16
    @Published private(set) var isRunning = false
    @Published private(set) var lastError: String?
    @Published private(set) var diagnostics: [PeerDiagnostic] = []
    @Published private(set) var internetListeningPort: UInt16?
    @Published private(set) var browserListeningPort: UInt16?
    @Published private(set) var pendingConnections: [PendingConnection] = []
    private var pendingActions: [String: (Bool) -> Void] = [:]
    private var pendingTimeouts: [String: DispatchWorkItem] = [:]
    private var requestAudits: [ObjectIdentifier: DirectConnectionAudit] = [:]
    private var connectionSlots: [ObjectIdentifier: String] = [:]

    static var automaticallyAllowsConnections: Bool {
        #if os(iOS)
        return BroadcastSettings.store.bool(forKey: "connections.autoAllow")
        #else
        return UserDefaults.standard.bool(forKey: "connections.autoAllow")
        #endif
    }

    private var autoAllowObserver: NSObjectProtocol?
    func approvePendingAutomatically() {
        guard Self.automaticallyAllowsConnections else { return }
        for request in pendingConnections { respondToRequest(request.id, accept: true) }
    }
    private var browserServer: BrowserReceiverServer?

    private func requestApproval(id: String, route: String, ip: String, application: String, nickname: String = "访客", action: @escaping (Bool) -> Void) {
        guard pendingActions[id] == nil else { return }
        if Self.automaticallyAllowsConnections { action(true); return }
        guard pendingActions.count < 64 else { action(false); return }
        pendingActions[id] = action
        pendingConnections.append(PendingConnection(id: id, route: route, ip: ip, application: application, nickname: nickname))
        let work = DispatchWorkItem { [weak self] in self?.respondToRequest(id, accept: false) }
        pendingTimeouts[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 300, execute: work)
    }
    func respondToRequest(_ id: String, accept: Bool) {
        pendingTimeouts.removeValue(forKey: id)?.cancel()
        pendingConnections.removeAll { $0.id == id }
        pendingActions.removeValue(forKey: id)?(accept)
    }
    private func forgetRequest(_ id: String) {
        pendingTimeouts.removeValue(forKey: id)?.cancel(); pendingActions.removeValue(forKey: id)
        pendingConnections.removeAll { $0.id == id }
    }
    var connectionPassword = "" {
        didSet {
            guard oldValue != connectionPassword else { return }
            for request in pendingConnections { respondToRequest(request.id, accept: false) }
            for connection in connections { drop(connection) }
            browserServer?.stop(); browserServer?.start()
            if internetEnabled { stopInternet(); startInternet() }
        }
    }
    var listeningPort: UInt16? { isRunning ? listener?.port?.rawValue : nil }
    private var senderNickname: String?
    private var diagnosticValues: [String: PeerDiagnostic] = [:]
    private func watch(_ video: NativeVideoPeer, route: String) {
        video.quality(bitrate: nativeBitrate, fps: nativeFPS, prefersMotion: nativePrefersMotion)
        #if os(macOS)
        let id = video.diagnosticID
        video.onViewerCameraFrame = { [weak self] image in self?.displayViewerCamera(image, id: id) }
        #endif
        video.senderNickname = senderNickname
        diagnosticValues[video.diagnosticID] = PeerDiagnostic(id: video.diagnosticID, device: "接收设备", route: "正在测试直连", localEndpoint: "—", remoteEndpoint: "—", rttMS: nil, source: route)
        video.onDiagnostic = { [weak self, weak video] value in
            guard let self, let video,
                self.nativePeers.values.contains(where: { $0 === video }) ||
                self.nativeHost?.videos.contains(where: { $0 === video }) == true ||
                self.browserServer?.videos.contains(where: { $0 === video }) == true else { return }
            var snapshot = value
            snapshot.source = value.source ?? route
            self.diagnosticValues[value.id] = snapshot
            self.publishDiagnostics()
        }
    }
    private func publishDiagnostics() {
        let active = Set(nativePeers.values.map(\.diagnosticID) + (nativeHost?.videos.map(\.diagnosticID) ?? []) + (browserServer?.videos.map(\.diagnosticID) ?? []))
        #if os(macOS)
        for id in viewerCameras.keys.filter({ !active.contains($0) }) {
            viewerCameras.removeValue(forKey: id)
            viewerCameraExpiry.removeValue(forKey: id)
        }
        #endif
        diagnosticValues = diagnosticValues.filter { active.contains($0.key) }
        diagnostics = diagnosticValues.values.sorted { $0.id < $1.id }
    }
    func selectRoute(_ route: CastRouteChoice, for id: String) {
        let videos = Array(nativePeers.values) + (nativeHost?.videos ?? [])
        videos.first { $0.diagnosticID == id }?.selectRoute(route)
    }

    func disconnectPeer(_ id: String) {
        browserServer?.disconnect(id)
        if let connection = connections.first(where: { nativePeers[ObjectIdentifier($0)]?.diagnosticID == id }) {
            drop(connection)
        } else { nativeHost?.disconnect(id) }
    }

    var onNativeFPS: ((Double) -> Void)?
    var onClientCountChanged: ((Int) -> Void)?
    var onRemoteResolutionChanged: (() -> Void)?
    var onNeedsKeyFrame: (() -> Void)?
    var onTouchEvent: (([String: Any], ObjectIdentifier) -> Void)?
    var onTouchDisconnect: ((ObjectIdentifier) -> Void)?
    // Reject input even from older receivers that still expose touch controls.
    let touchEnabled = false
    var accessCode: String {
        didSet {
            if oldValue != accessCode {
                listener?.service = NWListener.Service(name: LocalBonjour.name(code: accessCode, port: port), type: LocalBonjour.type)
                if internetEnabled { stopInternet(); startInternet() }
            }
        }
    }
    private var internetEnabled = false
    private var internetMatchingEnabled = true
    func setInternetMatchingEnabled(_ enabled: Bool) {
        guard enabled != internetMatchingEnabled else { return }
        internetMatchingEnabled = enabled
        if !enabled {
            internetRetry?.cancel(); internetRetry = nil
            stopNativeMatching(); notifyClientCountChanged()
        }
        startInternet()
    }
    private var internetListener: NWListener?
    #if os(macOS)
    let camera = CastCamera()
    @Published private(set) var viewerCameras: [String: CGImage] = [:]
    private var viewerCameraExpiry: [String: TimeInterval] = [:]
    private var viewerCameraCleanup: DispatchWorkItem?

    private func displayViewerCamera(_ image: CGImage, id: String) {
        viewerCameras[id] = image
        viewerCameraExpiry[id] = ProcessInfo.processInfo.systemUptime + 3
        scheduleViewerCameraCleanup()
    }

    private func scheduleViewerCameraCleanup() {
        guard viewerCameraCleanup == nil, !viewerCameraExpiry.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.viewerCameraCleanup = nil
            let now = ProcessInfo.processInfo.systemUptime
            let expired = self.viewerCameraExpiry.filter { $0.value <= now }.map(\.key)
            for id in expired {
                self.viewerCameraExpiry.removeValue(forKey: id)
                self.viewerCameras.removeValue(forKey: id)
            }
            self.scheduleViewerCameraCleanup()
        }
        viewerCameraCleanup = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }
    #endif
    let nativeSource: NativeScreenSource
    private var nativePeers: [ObjectIdentifier: NativeVideoPeer] = [:]
    private var internetConnections: Set<ObjectIdentifier> = []
    private var nativeBitrate = 100_000_000
    private var nativeFPS = 60
    private var nativePrefersMotion = false
    private var nativeHost: NativeVideoHost?
    func configureNative(bitrate: Int, fps: Int, dimension: Int = 0, prefersMotion: Bool = false) {
        nativeBitrate = bitrate; nativeFPS = fps; nativePrefersMotion = prefersMotion
        nativeSource.configure(fps: fps, dimension: dimension)
        nativePeers.values.forEach { $0.quality(bitrate: bitrate, fps: fps, prefersMotion: prefersMotion) }
        nativeHost?.videos.forEach { $0.quality(bitrate: bitrate, fps: fps, prefersMotion: prefersMotion) }
        browserServer?.videos.forEach { $0.quality(bitrate: bitrate, fps: fps, prefersMotion: prefersMotion) }
    }
    private var internetRetry: DispatchWorkItem?
    private var internetFailures = 0
    var onInternetStatus: ((String) -> Void)?
    var internetPort: UInt16? { port <= 64535 ? port + 1000 : nil }

    func setInternetEnabled(_ enabled: Bool) {
        guard enabled != internetEnabled else { return }
        internetEnabled = enabled
        if enabled { startInternet() } else { stopInternet(); onInternetStatus?("广域网已关闭") }
    }

    private func stopNativeMatching() {
        internetRetry?.cancel(); internetRetry = nil
        nativeHost?.stop(); nativeHost = nil
    }

    private func stopInternet() {
        for connection in connections where internetConnections.contains(ObjectIdentifier(connection)) { drop(connection) }
        stopNativeMatching(); notifyClientCountChanged()
        internetListener?.cancel(); internetListener = nil; internetListeningPort = nil
    }

    private func startInternet() {
        guard internetEnabled, isRunning else { return }
        guard MatchingCode.isValid(accessCode) else { onInternetStatus?("请先在设置保存有效匹配码"); return }
        guard AdmissionCredentials.validPassword(connectionPassword) else { onInternetStatus?("请先在设置保存连接密码"); return }
        guard connectionPassword != accessCode else { onInternetStatus?("连接密码不能与匹配码相同"); return }
        if internetListener == nil, let internetPort {
            do {
                let listener = try NWListener(using: InternetSettings.tlsParameters(code: connectionPassword), on: NWEndpoint.Port(rawValue: internetPort)!)
                internetListener = listener
                listener.newConnectionHandler = { [weak self] conn in
                    self?.internetConnections.insert(ObjectIdentifier(conn)); self?.accept(conn)
                }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self, let listener, self.internetListener === listener else { return }
                    switch state {
                    case .ready: self.internetListeningPort = listener.port?.rawValue
                    case .failed:
                        listener.cancel(); self.internetListener = nil; self.internetListeningPort = nil
                        self.onInternetStatus?("公网 IP 监听失败；可尝试广域网匹配码")
                        self.scheduleInternetRetry()
                    case .cancelled:
                        self.internetListener = nil; self.internetListeningPort = nil
                    default: break
                    }
                }
                listener.start(queue: .main)
            } catch {
                onInternetStatus?("公网 IP 监听失败；可尝试广域网匹配码")
                scheduleInternetRetry()
            }
        }
        guard internetMatchingEnabled else {
            onInternetStatus?("广域网 IP 直连 · 不使用配对服务器")
            return
        }
        guard nativeHost == nil else { return }
        let host = NativeVideoHost(code: accessCode, password: connectionPassword) { [weak self] in
            guard let self else { return NativeVideoPeer(internet: true) }
            let video = NativeVideoPeer(source: self.nativeSource, internet: true, bitrate: self.nativeBitrate, fps: self.nativeFPS)
            #if os(macOS)
            video.attachCamera(self.camera)
            #endif
            self.watch(video, route: "公网入口（待识别）")
            video.onSendingFPS = { [weak self] in self?.onNativeFPS?($0) }
            return video
        }
        nativeHost = host
        host.onRequest = { [weak self, weak host] id, text, ip, nickname in
            guard let self, let host else { return }
            self.requestApproval(id: id, route: "公网邀请", ip: ip, application: text, nickname: nickname) { [weak host] accepted in
                let admitted = accepted && SenderConnectionBudget.reserve(id, internet: true)
                host?.respond(id, accept: admitted)
            }
        }
        host.onEnded = { [weak self] id in
            SenderConnectionBudget.release(id); self?.forgetRequest(id); self?.notifyClientCountChanged()
        }
        host.onChanged = { [weak self] in self?.notifyClientCountChanged() }
        host.onRegistered = { [weak self] in self?.onInternetStatus?("公网邀请已就绪 · 等待密码验证与申请") }
        host.onError = { [weak self] in self?.onInternetStatus?($0) }
        onInternetStatus?("正在登记公网邀请…")
        host.start()
    }

    private let perf = StreamPerformance("transport.send")
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var clientResolutions: [ObjectIdentifier: (Int, Int)] = [:]
    private var authenticationNonces: [ObjectIdentifier: String] = [:]
    private var controlBuffers: [ObjectIdentifier: [UInt8]] = [:]
    private var authenticatedConnections: Set<ObjectIdentifier> = []
    private var outboundQueues: [ObjectIdentifier: [OutboundMessage]] = [:]
    private var sendsInFlight: Set<ObjectIdentifier> = []
    private var awaitingKeyFrame: Set<ObjectIdentifier> = []
    private var authTimeouts: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var lastConfig: Data?
    private var bindRetryWorkItem: DispatchWorkItem?
    private var lastKeyFrameRequest = Date.distantPast

    var maxRemoteResolution: (width: Int, height: Int)? {
        let vals = clientResolutions.values
        guard !vals.isEmpty else { return nil }
        let maxW = vals.map(\.0).max()!
        let maxH = vals.map(\.1).max()!
        return (maxW, maxH)
    }

    static var localIPs: [String] {
        localIPInfos.map(\.ip)
    }

    static var localIPInfos: [LocalIPInfo] {
        var results: [LocalIPInfo] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return results }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let iface = current.pointee
            let family = iface.ifa_addr.pointee.sa_family
            if family == UInt8(AF_INET), (iface.ifa_flags & UInt32(IFF_UP)) != 0, (iface.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(iface.ifa_addr, socklen_t(iface.ifa_addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let name = String(cString: host)
                    if !name.hasPrefix("127.") {
                        let interfaceName = iface.ifa_name.map { String(cString: $0) } ?? ""
                        let priority = Self.priority(interfaceName: interfaceName, ip: name)
                        results.append(LocalIPInfo(ip: name, priority: priority))
                    }
                }
            }
            pointer = iface.ifa_next
        }
        freeifaddrs(ifaddr)
        return results.sorted { $0.priority > $1.priority }
    }

    private static func priority(interfaceName: String, ip: String) -> Int {
        if ip.hasPrefix("169.254.") {
            return 5
        }
        if interfaceName.hasPrefix("en") {
            return 60
        }
        if interfaceName.hasPrefix("bridge") {
            return 50
        }
        if interfaceName.hasPrefix("awdl") {
            return 10
        }
        return 20
    }

    init(port: UInt16, accessCode: String, nativeSource: NativeScreenSource = NativeScreenSource()) {
        self.nativeSource = nativeSource
        self.port = port
        self.accessCode = accessCode
        autoAllowObserver = NotificationCenter.default.addObserver(forName: Notification.Name("touping.autoAllowChanged"), object: nil, queue: .main) { [weak self] _ in self?.approvePendingAutomatically() }
    }

    deinit {
        if let autoAllowObserver { NotificationCenter.default.removeObserver(autoAllowObserver) }
        stopLifecycleMonitoring()
    }

    private func scheduleInternetRetry() {
        guard active, internetEnabled, internetListener == nil else { return }
        internetRetry?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active, self.internetEnabled else { return }
            self.internetRetry = nil
            self.startInternet()
        }
        internetRetry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private var active = false
    private var pathMonitor: NWPathMonitor?
    private var lastPathSignature: String?
    #if os(macOS)
    private var wakeObserver: NSObjectProtocol?
    #endif
    private var startGeneration = UUID()
    func start() {
        guard CastAccount.hasSession else { lastError = "投屏必须登录，请在设置中登录"; return }
        active = true
        bindRetryWorkItem?.cancel()
        bindRetryWorkItem = nil
        startLifecycleMonitoring()
        guard listener == nil else { return }
        let generation = UUID(); startGeneration = generation
        let code = accessCode
        Task { @MainActor [weak self] in
            let nickname = await CastAccount.verifiedSenderNickname(code: code)
            guard let self, self.startGeneration == generation else { return }
            guard let nickname else { self.lastError = "无法验证投屏资料，请联网并在设置确认已保存匹配码和昵称"; return }
            self.senderNickname = nickname
            self.bindListener(retry: 0)
        }
    }

    private func bindListener(retry: Int) {
        guard listener == nil else { return }
        lastError = nil
        DiagLog.log("Connection", "listener start port \(port)")
        do {
            let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
            l.service = NWListener.Service(name: LocalBonjour.name(code: accessCode, port: port), type: LocalBonjour.type)
            l.stateUpdateHandler = { [weak self, weak l] state in
                DispatchQueue.main.async {
                    guard let self, let l else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.startBrowser()
                        self.startInternet()
                        DiagLog.log("Connection", "listener ready port \(self.port)")
                    case .failed(let e):
                        guard self.listener === l else { return }
                        self.lastError = e.localizedDescription
                        self.isRunning = false
                        l.cancel()
                        self.listener = nil
                        DiagLog.log("Connection", "listener failed port \(self.port): \(e.localizedDescription)")
                        self.scheduleBindRetry(after: 0.5, retry: retry + 1)
                    default: break
                    }
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                DiagLog.log("Connection", "accepted conn port \(self?.port ?? 0)")
                self?.accept(conn)
            }
            l.start(queue: .main)
            listener = l
        } catch {
            lastError = error.localizedDescription
            DiagLog.log("Connection", "listener create failed port \(port): \(error.localizedDescription)")
            scheduleBindRetry(after: 0.5, retry: retry + 1)
        }
    }

    private func scheduleBindRetry(after delay: TimeInterval, retry: Int) {
        guard active, listener == nil else { return }
        bindRetryWorkItem?.cancel()
        let backoff = min(10.0, delay * pow(2.0, Double(min(max(retry - 1, 0), 4))))
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.active else { return }
            self.bindRetryWorkItem = nil
            self.bindListener(retry: retry)
        }
        bindRetryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + backoff, execute: item)
    }

    private func startLifecycleMonitoring() {
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let signature = "\(path.status):\(path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.name).sorted().joined(separator: ","))"
                DispatchQueue.main.async {
                    guard let self, self.active else { return }
                    let changed = self.lastPathSignature != nil && self.lastPathSignature != signature
                    self.lastPathSignature = signature
                    if changed, path.status == .satisfied {
                        self.recoverAfterEnvironmentChange(reason: "network-path-changed")
                    }
                }
            }
            pathMonitor = monitor
            monitor.start(queue: DispatchQueue(label: "casting.server.path", qos: .utility))
        }
        #if os(macOS)
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.active else { return }
                self.recoverAfterEnvironmentChange(reason: "system-wake")
            }
        }
        #endif
    }

    private func stopLifecycleMonitoring() {
        pathMonitor?.cancel(); pathMonitor = nil; lastPathSignature = nil
        #if os(macOS)
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        #endif
    }

    private func recoverAfterEnvironmentChange(reason: String) {
        DiagLog.log("Lifecycle", "[日志] recover port=\(port) reason=\(reason) running=\(isRunning) hasListener=\(listener != nil)")
        if listener == nil {
            bindRetryWorkItem?.cancel(); bindRetryWorkItem = nil
            bindListener(retry: 0)
        } else {
            // Re-publish Bonjour service record so mDNSResponder refreshes after sleep or Wi-Fi switch.
            listener?.service = NWListener.Service(name: LocalBonjour.name(code: accessCode, port: port), type: LocalBonjour.type)
        }
        #if os(macOS)
        DiscoveryBroadcaster.shared.resetSocket()
        #endif
        browserServer?.ensureRunning()
        if internetEnabled {
            startInternet()
            nativeHost?.ensureAlive()
        }
    }

    func stop() {
        active = false
        stopLifecycleMonitoring()
        #if os(macOS)
        viewerCameraCleanup?.cancel(); viewerCameraCleanup = nil
        viewerCameraExpiry.removeAll(); viewerCameras.removeAll()
        let camera = camera
        Task { @MainActor in camera.stop() }
        #endif
        startGeneration = UUID()
        browserServer?.stop(); browserServer = nil; browserListeningPort = nil
        stopInternet()
        DiagLog.log("Connection", "server stop port \(port) connections=\(connections.count)")
        bindRetryWorkItem?.cancel()
        bindRetryWorkItem = nil
        for request in pendingConnections { respondToRequest(request.id, accept: false) }
        requestAudits.values.forEach { $0.record("ended") }; requestAudits.removeAll()
        connectionSlots.values.forEach { SenderConnectionBudget.release($0) }; connectionSlots.removeAll()
        nativePeers.values.forEach { $0.stop() }; nativePeers.removeAll(); internetConnections.removeAll()
        connections.forEach { $0.cancel() }
        connections.removeAll()
        authenticationNonces.removeAll()
        controlBuffers.removeAll()
        authenticatedConnections.removeAll()
        outboundQueues.removeAll()
        sendsInFlight.removeAll()
        awaitingKeyFrame.removeAll()
        authTimeouts.values.forEach { $0.cancel() }
        authTimeouts.removeAll()
        clientResolutions.removeAll()
        listener?.cancel()
        listener = nil
        isRunning = false
        publishDiagnostics()
        DispatchQueue.main.async { [weak self] in self?.onClientCountChanged?(0) }
    }

    private func accept(_ conn: NWConnection) {
        if !internetConnections.contains(ObjectIdentifier(conn)) {
            guard case .hostPort(let host, _) = conn.endpoint, BrowserReceiverServer.isLocalAddress(host.debugDescription) else { conn.cancel(); return }
        }
        guard connections.count < 80 else { internetConnections.remove(ObjectIdentifier(conn)); conn.cancel(); return }
        DiagLog.log("Connection", "conn accepted \(conn.endpoint.debugDescription)")
        let challenge = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        authenticationNonces[ObjectIdentifier(conn)] = challenge
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let conn else { return }
            switch state {
            case .ready:
                if let data = NativeVideo.packet(["nonce":challenge, "invite":self?.accessCode ?? ""]) {
                    var packet = Data(); packet.append(uint32: data.count); packet.append(UInt8(21)); packet.append(data)
                    conn.send(content: packet, completion: .idempotent)
                }
            case .failed, .cancelled:
                DiagLog.log("Connection", "conn dropped \(conn.endpoint.debugDescription) state=\(state)")
                self?.drop(conn)
            default:
                break
            }
        }
        conn.start(queue: .main)
        connections.append(conn)
        let key = ObjectIdentifier(conn)
        let timeout = DispatchWorkItem { [weak self, weak conn] in
            guard let self, let conn, !self.authenticatedConnections.contains(key) else { return }
            DiagLog.log("Connection", "authentication timeout \(conn.endpoint.debugDescription)")
            conn.cancel()
        }
        authTimeouts[key] = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
        readResolution(from: conn)
    }

    private func drop(_ conn: NWConnection) {
        guard connections.contains(where: { $0 === conn }) else { return }
        conn.cancel()
        DiagLog.log("Connection", "drop conn \(conn.endpoint.debugDescription)")
        connections.removeAll { $0 === conn }
        let key = ObjectIdentifier(conn)
        requestAudits.removeValue(forKey: key)?.record("ended")
        if let id = connectionSlots.removeValue(forKey: key) {
            SenderConnectionBudget.release(id)
            pendingTimeouts.removeValue(forKey: id)?.cancel(); pendingActions.removeValue(forKey: id)
            pendingConnections.removeAll { $0.id == id }
        }
        nativePeers.removeValue(forKey: key)?.stop()
        internetConnections.remove(key)
        onTouchDisconnect?(key)
        authenticationNonces.removeValue(forKey: key)
        controlBuffers[key] = nil
        clientResolutions[key] = nil
        authenticatedConnections.remove(key)
        outboundQueues[key] = nil
        sendsInFlight.remove(key)
        awaitingKeyFrame.remove(key)
        authTimeouts.removeValue(forKey: key)?.cancel()
        notifyClientCountChanged()
    }

    private func readResolution(from conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn else { return }
            guard self.connections.contains(where: { $0 === conn }) else { return }
            let key = ObjectIdentifier(conn)
            if let data, !data.isEmpty {
                guard (self.controlBuffers[key]?.count ?? 0) + data.count <= 65541 else { self.drop(conn); return }
                self.controlBuffers[key, default: []].append(contentsOf: data)
                self.parseControlMessages(for: conn)
            }
            if error != nil || isComplete {
                self.drop(conn)
            } else {
                self.readResolution(from: conn)
            }
        }
    }

    private func parseControlMessages(for conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        guard var buffer = controlBuffers[key] else { return }
        if let id = connectionSlots[key], pendingActions[id] != nil { return }
        while buffer.count >= 5 {
            let length = Int(buffer.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian
            })
            guard length >= 0, length <= 64 * 1024 else {
                conn.cancel()
                return
            }
            guard buffer.count >= 5 + length else { break }
            let type = buffer[4]
            if type == 5 {
                let payload = Data(buffer[5..<(5 + length)])
                guard !authenticatedConnections.contains(key), connectionPassword != accessCode, AdmissionCredentials.validPassword(connectionPassword),
                      let nonce = authenticationNonces.removeValue(forKey: key),
                      let object = try? JSONSerialization.jsonObject(with: payload) as? [String: String],
                      Set(object.keys).subtracting(["nickname"]) == Set(["proof", "application"]), let proof = object["proof"],
                      AdmissionCredentials.equalProof(proof, AdmissionCredentials.proof(verifier: AdmissionCredentials.verifier(password: connectionPassword, invitation: accessCode), nonce: nonce)),
                      let text = object["application"], let application = AdmissionCredentials.application(text) else {
                    reject(conn, message: "连接密码错误或申请文字无效"); return
                }
                var waiting = Data(); waiting.append(uint32: 1); waiting.append(UInt8(22)); waiting.append(UInt8(1))
                conn.send(content: waiting, completion: .idempotent)
                let id = UUID().uuidString
                connectionSlots[key] = id
                requestAudits[key] = DirectConnectionAudit(sessionID: id.replacingOccurrences(of: "-", with: "").lowercased(), sending: true, route: internetConnections.contains(key) ? "internet_ip" : "local_ip")
                authTimeouts.removeValue(forKey: key)?.cancel()
                buffer.removeFirst(5 + length); controlBuffers[key] = buffer
                let ip: String
                if case .hostPort(let host, _) = conn.endpoint { ip = host.debugDescription } else { ip = "未知" }
                requestApproval(id: id, route: internetConnections.contains(key) ? "公网地址" : "局域网", ip: ip, application: application, nickname: RoomSession.name(object["nickname"] ?? "", fallback: "访客")) { [weak self, weak conn] accepted in
                    guard let self, let conn else { return }
                    if accepted {
                        let report = self.requestAudits[key]
                        self.authenticate(conn)
                        report?.record(self.authenticatedConnections.contains(key) ? "approved" : "rejected")
                        self.parseControlMessages(for: conn)
                    } else { self.requestAudits[key]?.record("rejected"); self.reject(conn, message: "投送者拒绝申请或申请已超时") }
                }
                return
            } else if authenticatedConnections.contains(key), type == 20 {
                let data = Data(buffer[5..<(5 + length)])
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { conn.cancel(); return }
                if object["type"] as? String == "hello" {
                    guard nativePeers[key] == nil else { conn.cancel(); return }
                    let suppliedAuditID = object["audit_session"] as? String
                    let auditID = suppliedAuditID.flatMap { $0.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil ? $0 : nil }
                    let video = NativeVideoPeer(source: nativeSource, internet: internetConnections.contains(key), bitrate: nativeBitrate, fps: nativeFPS,
                                                auditDirect: true, auditSessionID: auditID)
                    #if os(macOS)
                    if object["camera"] as? Bool == true { video.attachCamera(camera) }
                    #endif
                    nativePeers[key] = video
                    watch(video, route: internetConnections.contains(key) ? "app公网直连" : "app局域网接入")
                    video.onSendingFPS = { [weak self] fps in self?.onNativeFPS?(fps) }
                    video.sendSignal = { [weak conn] object in if let conn { NativeVideo.send(object, over: conn) } }
                    video.onError = { [weak self, weak conn] _ in if let conn { self?.drop(conn) } }
                    video.offer()
                } else { nativePeers[key]?.receive(object) }
            } else if authenticatedConnections.contains(key), type == 2, length == 8 {
                let w = Int(buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 5, as: UInt32.self).bigEndian })
                let h = Int(buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 9, as: UInt32.self).bigEndian })
                if w > 0, h > 0, w <= 16_384, h <= 16_384 {
                    clientResolutions[key] = (w, h)
                    DiagLog.log("Connection", "remote resolution \(w)x\(h) conn=\(conn.endpoint.debugDescription)")
                    self.onRemoteResolutionChanged?()
                } else {
                    DiagLog.log("Connection", "invalid remote resolution \(w)x\(h) conn=\(conn.endpoint.debugDescription)")
                    conn.cancel()
                    return
                }
            } else if authenticatedConnections.contains(key), type == 10, length == 1 {
                self.requestKeyFrame()
            } else if authenticatedConnections.contains(key), touchEnabled, type == 9, length <= 2048 {
                let payload = Data(buffer[5..<(5 + length)])
                if let event = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                    onTouchEvent?(event, key)
                }
            } else if authenticatedConnections.contains(key), type == 4, length > 0 {
                let textData = Data(buffer[5..<(5 + length)])
                if let text = String(data: textData, encoding: .utf8) {
                    DiagLog.log("iPad", text)
                }
            }
            buffer.removeFirst(5 + length)
        }
        controlBuffers[key] = buffer
    }

    private func reject(_ connection: NWConnection, message: String) {
        let payload = Data(message.utf8)
        var packet = Data(); packet.append(uint32: payload.count); packet.append(UInt8(7)); packet.append(payload)
        connection.send(content: packet, completion: .contentProcessed { [weak self, weak connection] _ in
            if let connection { self?.drop(connection) }
        })
    }

    private func authenticate(_ conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        guard !authenticatedConnections.contains(key) else { return }
        let id = connectionSlots[key] ?? UUID().uuidString
        guard SenderConnectionBudget.reserve(id, internet: internetConnections.contains(key)) else { drop(conn); return }
        connectionSlots[key] = id
        authenticatedConnections.insert(key)
        authTimeouts.removeValue(forKey: key)?.cancel()
        awaitingKeyFrame.insert(key)
        DiagLog.log("Connection", "authentication accepted \(conn.endpoint.debugDescription)")
        notifyClientCountChanged()
        enqueue(type: 8, payload: Data([touchEnabled ? 1 : 0]), isKeyFrame: false, to: conn)
        // Authentication is control only; native video starts after the versioned hello.
    }

    private func notifyClientCountChanged() {
        publishDiagnostics()
        onClientCountChanged?(authenticatedConnections.count + (nativeHost?.connectedCount ?? 0) + (browserServer?.connectedCount ?? 0))
    }

    private func startBrowser() {
        guard browserServer == nil, port <= 63535 else { return }
        let browser = BrowserReceiverServer(port: port + 2000, code: { [weak self] in self?.accessCode ?? "" }, addresses: { Self.localIPs }) { [weak self] in
            guard let self else { return NativeVideoPeer(internet: false) }
            let video = NativeVideoPeer(source: self.nativeSource, internet: false, bitrate: self.nativeBitrate, fps: self.nativeFPS, auditDirect: true)
            #if os(macOS)
            video.attachCamera(self.camera)
            #endif
            self.watch(video, route: "局域网网页")
            video.onSendingFPS = { [weak self] fps in self?.onNativeFPS?(fps) }
            return video
        }
        browser.password = { [weak self] in self?.connectionPassword ?? "" }
        browser.requestApproval = { [weak self] id, text, ip, nickname, reply in
            guard let self else { reply(false); return }
            self.requestApproval(id: id, route: "局域网页", ip: ip, application: text, nickname: nickname, action: reply)
        }
        browser.onRequestEnded = { [weak self] in self?.forgetRequest($0) }
        browser.reserveSlot = { SenderConnectionBudget.reserve($0, internet: false) }
        browser.releaseSlot = { SenderConnectionBudget.release($0) }
        browserServer = browser
        let browserPort = browser.port
        browser.onReady = { [weak self] ready in self?.browserListeningPort = ready ? browserPort : nil }
        browser.onChanged = { [weak self] in self?.notifyClientCountChanged() }
        browser.start()
    }

    func sendConfig(_ serializedFD: Data) {
        var payload = Data()
        payload.append(UInt8(3))
        payload.append(uint32: serializedFD.count)
        payload.append(serializedFD)
        DispatchQueue.main.async {
            // Repeated keyframes have the same format. Re-announcing it clears valid queued video.
            guard self.lastConfig != payload else { return }
            DiagLog.log("Connection", "sendConfig fd=\(serializedFD.count) port=\(self.port)")
            self.lastConfig = payload
            self.broadcast(type: 0, payload: payload)
        }
    }

    func sendDiagnostics(_ line: String) {
        broadcast(type: 11, payload: Data(line.prefix(2048).utf8))
    }

    func sendFrame(_ data: Data, isKeyFrame: Bool) {
        let enqueuedAt = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async {
            self.perf.record("sendMainQueueWait", milliseconds: (ProcessInfo.processInfo.systemUptime - enqueuedAt) * 1000)
            self.perf.interval("enqueueInterval")
            self.broadcast(type: 1, payload: data, isKeyFrame: isKeyFrame)
        }
    }

    private func broadcast(type: UInt8, payload: Data, isKeyFrame: Bool = false) {
        for conn in connections where authenticatedConnections.contains(ObjectIdentifier(conn)) {
            enqueue(type: type, payload: payload, isKeyFrame: isKeyFrame, to: conn)
        }
    }

    private func enqueue(type: UInt8, payload: Data, isKeyFrame: Bool, to conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        guard authenticatedConnections.contains(key) else { return }

        if type == 1, awaitingKeyFrame.contains(key), !isKeyFrame {
            return
        }

        let isInternetPipe = internetConnections.contains(key)
        let frameLimit = isInternetPipe ? 2 : 3
        let ageLimit = isInternetPipe ? 0.06 : 0.1
        var queue = outboundQueues[key] ?? []
        if type == 0 {
            queue.removeAll { $0.type == 0 || $0.type == 1 }
            awaitingKeyFrame.insert(key)
        } else if type == 1, isKeyFrame {
            queue.removeAll { $0.type == 1 }
            awaitingKeyFrame.remove(key)
        } else if type == 1, queue.filter({ $0.type == 1 }).count >= frameLimit ||
                    (type == 1 && queue.contains { $0.type == 1 && ProcessInfo.processInfo.systemUptime - $0.queuedAt > ageLimit }) {
            queue.removeAll { $0.type == 1 }
            awaitingKeyFrame.insert(key)
            outboundQueues[key] = queue
            DiagLog.log("Connection", "backpressure requests keyframe \(conn.endpoint.debugDescription)")
            perf.record("backpressure")
            requestKeyFrame()
            return
        }

        queue.append(OutboundMessage(type: type, payload: payload))
        outboundQueues[key] = queue
        pumpSend(to: conn)
    }

    private func requestKeyFrame() {
        guard Date().timeIntervalSince(lastKeyFrameRequest) >= 0.5 else { return }
        lastKeyFrameRequest = Date()
        onNeedsKeyFrame?()
    }

    private func pumpSend(to conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        guard !sendsInFlight.contains(key),
              var queue = outboundQueues[key],
              !queue.isEmpty else { return }
        let message = queue.removeFirst()
        outboundQueues[key] = queue
        sendsInFlight.insert(key)
        var msg = Data()
        msg.append(uint32: message.payload.count)
        msg.append(message.type)
        msg.append(message.payload)
        let sendStart = ProcessInfo.processInfo.systemUptime
        if message.type == 1 { perf.record("queueWait", milliseconds: (sendStart - message.queuedAt) * 1000) }
        conn.send(content: msg, completion: .contentProcessed { [weak self, weak conn] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if message.type == 1 { self.perf.record(error == nil ? "sent" : "sendError", milliseconds: (ProcessInfo.processInfo.systemUptime - sendStart) * 1000, bytes: message.payload.count) }
                self.sendsInFlight.remove(key)
                if error != nil, let conn {
                    self.drop(conn)
                } else if let conn {
                    self.pumpSend(to: conn)
                }
            }
        })
    }
}
