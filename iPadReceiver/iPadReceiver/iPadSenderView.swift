import SwiftUI
import Combine
import ReplayKit
import UIKit

struct iPadSenderView: View {
    @AppStorage(AppSkin.key) private var skin = "victorian"
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var compact: Bool { horizontalSizeClass == .compact }
    @AppStorage("appMode") private var appMode = "cast"
    @State private var code = ""
    @Binding var connectionPassword: String
    @Binding var active: Bool
    let openSettings: () -> Void
    @State private var showDiagnostics = false
    @State private var pendingSubmission: String?
    @State private var pending: [PendingConnection] = []
    @State private var peers: [PeerDiagnostic] = []
    @State private var localIPs = ""
    @State private var signalPort = 0
    @State private var internetPort = 0
    @State private var browserPort = 0
    @StateObject private var cameraTest = CastCamera()
    @State private var pageAudio = true
    @State private var micAudio = true
    @State private var bitrate = 8_000_000
    @State private var internetEnabled = true
    @State private var internetMatchingEnabled = true
    @State private var internetStatus = ""
    @State private var fps = 30
    @State private var prefersMotion = false
    @State private var resolution = 1600
    @State private var loadedConfiguration = false
    @State private var resolutionStatus = ""
    @State private var configurationReady = false
    @State private var status = "等待开始"
    @State private var saveGeneration = UUID()
    @State private var queuedConfiguration = ""
    @State private var refreshing = false
    @ObservedObject private var account = CastAccount.shared
    private static let settingsQueue = DispatchQueue(label: "casting.sender.settings", qos: .userInitiated)
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var workbenchTitle: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(AppPresentation.title).font(.system(size: 20, weight: .semibold))
            Group { if AppSkin.victorian(skin) { VictorianHeading(title: "投屏工作台") } else { Text("投屏工作台").font(.system(size: 32, weight: .semibold)) } }
            Text("将这台设备的画面分享给 Mac、iPhone 或 iPad")
                .foregroundStyle(.secondary)
        }
    }

    private var receiverModeButton: some View {
        Button { appMode = "receive" } label: {
            Label(LocalizedStringKey(AppPresentation.receiveWorkbench), systemImage: "arrow.down.left")
        }.floatingLightButton(.bordered).controlSize(.large)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 16) {
                        workbenchTitle
                        if compact { receiverModeButton }
                    }
                    Spacer(minLength: 0)
                    if !compact { receiverModeButton }
                    iPadSettingsButton(action: openSettings)
                }
                VStack(alignment: .leading, spacing: 24) {
                    Label(active ? "正在投屏" : "整屏投屏", systemImage: "rectangle.inset.filled.and.person.filled")
                        .font(.system(size: 23, weight: .semibold))
                    Text("邀请编号").foregroundStyle(.secondary)
                    Text(code.isEmpty ? "请在设置填写匹配码和昵称" : code)
                        .font(.system(size: 36, design: .monospaced)).textSelection(.enabled)
                    Text(account.savedNickname).foregroundStyle(.secondary).textSelection(.enabled)
                    Text("接收设备选择邀请编号连接。投屏包含屏幕上的所有可采集内容，请先关闭不想分享的信息。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            ForEach(CastQualityPreset.allCases, id: \.self) { preset in
                                Button(preset.title) {
                                    prefersMotion = preset.prefersMotion
                                    bitrate = preset.bitrate
                                    fps = preset.fps
                                    resolution = preset.broadcastDimension
                                    saveConfiguration()
                                }.floatingLightButton(.bordered)
                            }
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("码率").foregroundStyle(.secondary)
                                Spacer()
                                Text("\(bitrate / 1_000_000) Mbps")
                                    .font(.system(size: 20, weight: .medium, design: .monospaced))
                            }
                            Slider(value: Binding(get: { Double(bitrate) / 1_000_000 },
                                                  set: { bitrate = BroadcastSettings.clampedBitrate(Int($0 * 1_000_000)) }),
                                   in: 8...100, step: 2)
                                .accessibilityLabel("广播码率")
                        }.frame(maxWidth: 360)
                        Picker("帧率", selection: $fps) {
                            Text("30 fps").tag(30)
                            Text("60 fps").tag(60)
                        }.pickerStyle(.segmented).frame(maxWidth: 200)
                    }.disabled(active)
                    Picker("分辨率", selection: Binding(get: { resolution }, set: { value in
                        resolution = value
                        saveConfiguration()
                        PerformanceDisk.shared.write("resolution.selected requestedLimit=\(value) stored=\(BroadcastSettings.store.string(forKey: "broadcastResolution") ?? "missing")")
                    })) {
                        Text("流畅 · 1600").tag(1600)
                        Text("高清 · 1920").tag(1920)
                        Text("原生采集").tag(0)
                    }.pickerStyle(.segmented).disabled(active)
                    Text("按最长边限制，保持画面比例。原生使用系统提供的尺寸；更高分辨率会增加设备和网络负担。设置在下次广播生效。")
                        .foregroundStyle(.secondary)
                    if active, !resolutionStatus.isEmpty {
                        Text(resolutionStatus).font(.system(size: 18, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    SecureField("连接密码（6–64位）", text: $connectionPassword)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(active)
                    Text("邀请链接不含密码；请另行告知接收者连接密码").font(.caption).foregroundStyle(.secondary)
                    Toggle("允许广域网直连", isOn: $internetEnabled).toggleStyle(OrnamentalToggleStyle()).disabled(active)
                    if internetEnabled {
                        Toggle("允许公网邀请", isOn: $internetMatchingEnabled).toggleStyle(OrnamentalToggleStyle()).disabled(active)
                        Text(active ? internetStatus : "公网 IP 使用端口 9318；邀请编号仅交换连接信息，视频不经服务器。")
                            .foregroundStyle(.secondary)
                        if internetStatus.contains("邀请编号已占用") {
                            Text("请停止另一台投屏设备，或在设置更改匹配码后重新投屏。").foregroundStyle(.red)
                        }
                    }
                    AudioActionButton(title: pageAudio ? "声音已开启" : "声音已关闭", active: pageAudio, glyph: .speaker) { pageAudio.toggle() }
                    AudioActionButton(title: micAudio ? "话筒已开启" : "话筒已关闭", active: micAudio, glyph: .microphone) { micAudio.toggle() }
                    Text("话筒需先在系统广播面板打开麦克风；此处可随时静音或恢复。").foregroundStyle(.secondary)
                    HStack(spacing: 18) {
                        SystemBroadcastButton().frame(width: 64, height: 64)
                            .floatingLightSurface(in: Circle(), enabled: skin == AppSkin.floatingLight)
                            .allowsHitTesting((active || account.senderConfigured) && MatchingCode.isValid(code) && configurationReady).opacity((active || account.senderConfigured) && MatchingCode.isValid(code) && configurationReady ? 1 : 0.35)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(active ? "停止屏幕广播" : "开始屏幕广播").font(.system(size: 21, weight: .semibold))
                            Text("点击左侧系统录屏按钮").foregroundStyle(.secondary)
                        }
                    }
                    SenderAudioQuickControls(microphone: $micAudio, microphoneActive: active && micAudio)
                    Text(status).foregroundStyle(active ? .green : .secondary)
                }.padding(compact ? 16 : 28).frame(maxWidth: .infinity, alignment: .leading)
                    .appPanelStyle()
                VStack(alignment: .leading, spacing: 12) {
                    Text("网页接收地址").font(.headline)
                    if active, let webPort = UInt16(exactly: browserPort), webPort > 0 {
                        ForEach(localIPs.components(separatedBy: "、").filter(BrowserReceiverServer.isLocalAddress), id: \.self) { ip in
                            browserAddress("局域网", InternetSettings.localBrowserAddress(ip: ip, port: webPort, code: code))
                        }
                    } else { Text("开始系统广播后生成局域网地址。").foregroundStyle(.secondary) }
                    if active && internetEnabled && internetMatchingEnabled { browserAddress("公网", InternetSettings.browserAddress(code: code)) }
                    Text("浏览器打开地址后点击开始接收；公网须开启公网邀请，画面不经服务器。")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                    .appPanelStyle()
                RoomChatPanel().padding(24).appPanelStyle()
                RoomAudioControls(senderCamera: cameraTest, cameraPreviewOnly: true)
                ConnectionLegalNotice()
                PendingConnectionsView(requests: pending) { id, accepted in
                    guard pendingSubmission == nil else { return }
                    pendingSubmission = id
                    if !BroadcastSettings.store.set((accepted ? "accept:" : "reject:") + id, forKey: "broadcastApproval") {
                        pendingSubmission = nil; status = "审批命令无法共享，请检查应用签名"
                    }
                }.disabled(pendingSubmission != nil)
                VStack(alignment: .leading, spacing: 16) {
                    Button { showDiagnostics.toggle() } label: { Label("诊断", systemImage: "waveform.path.ecg") }
                        .floatingLightButton(.automatic)
                    if showDiagnostics {
                        Text("本机地址：\(localIPs.isEmpty ? "—" : localIPs)")
                        Text("局域网信令端口 \(active && signalPort > 0 ? String(signalPort) : "未监听") · 广域网 IP 信令端口 \(active && internetPort > 0 ? String(internetPort) : "未监听")")
                            .font(.system(size: 14, design: .monospaced))
                        CopyConnectionReport(peers: peers, status: status)
                        PeerDiagnosticsView(peers: peers, selectRoute: { id, route in
                            BroadcastSettings.store.set(id + ":" + route.rawValue, forKey: "broadcastRoute")
                        }) { id in BroadcastSettings.store.set(id, forKey: "broadcastKick") }
                            .disabled(!active)
                    }
                }
                ConnectionPrivacyNotice()
                Text("在系统弹窗中确认开始后，可以切换到其他应用继续投屏。系统不允许静默启动录屏；受保护的视频可能不会显示。声音可分别选择页面与话筒。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.font(.system(size: 18)).padding(compact ? 16 : 32).frame(maxWidth: 900)
                .frame(maxWidth: .infinity)
        }
        .background { if skin == AppSkin.floatingLight || AppSkin.victorian(skin) { AppPaperBackground().ignoresSafeArea() } else { Color(red: 0.035, green: 0.05, blue: 0.075).ignoresSafeArea() } }
        .tint(AppSkin.victorian(skin) ? AppSkin.ink : (skin == AppSkin.floatingLight ? FloatingLight.accent : Color(red: 0.34, green: 0.70, blue: 1)))
        .onReceive(timer) { _ in refreshStatus() }
        .task {
            BonjourDiscovery.shared.start()
            loadedConfiguration = false
            let initial = await Self.readSettings()
            guard !Task.isCancelled else { return }
            pageAudio = initial.pageAudio
            micAudio = initial.micAudio
            let storedResolution = initial.resolution
            PerformanceDisk.shared.write("resolution.loaded stored=\(storedResolution ?? "missing") screen=\(Int(UIScreen.main.nativeBounds.width))x\(Int(UIScreen.main.nativeBounds.height))")
            let savedCode = initial.code
            connectionPassword = initial.password
            code = account.senderConfigured ? account.savedMatchingCode : (active ? savedCode ?? "" : "")
            #if DEBUG
            let args = ProcessInfo.processInfo.arguments
            if let index = args.firstIndex(of: "--verify-sender-code"), index + 1 < args.count,
               MatchingCode.isValid(args[index + 1]) { code = args[index + 1] }
            #endif
            let storedBitrate = initial.bitrate
            bitrate = BroadcastSettings.clampedBitrate(storedBitrate)
            fps = initial.fps == 60 ? 60 : 30
            prefersMotion = initial.prefersMotion
            resolution = BroadcastSettings.resolutionLimit(Int(storedResolution ?? "1600") ?? 1600)
            internetEnabled = initial.internetEnabled
            internetMatchingEnabled = initial.internetMode != "ipOnly"
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--verify-internet-sender") {
                internetEnabled = true; internetMatchingEnabled = true
            }
            #endif
            loadedConfiguration = true
            saveConfiguration()
            refreshStatus()
        }
        .onChange(of: connectionPassword) { _ in saveConfiguration() }
        .onChange(of: pageAudio) { _ in saveConfiguration() }
        .onChange(of: micAudio) { _ in saveConfiguration() }
        .onChange(of: bitrate) { _ in saveConfiguration() }
        .onChange(of: fps) { _ in saveConfiguration() }
        .onChange(of: internetEnabled) { _ in saveConfiguration() }
        .onChange(of: internetMatchingEnabled) { _ in saveConfiguration() }
        .onChange(of: account.savedMatchingCode) { value in
            guard !active else { return }
            code = value
            saveConfiguration()
        }
        .onChange(of: active) { running in
            if !running { code = account.savedMatchingCode; saveConfiguration() }
        }
    }

    private func saveConfiguration() {
        guard loadedConfiguration else { return }
        RoomAudioSettings.shared.prepareBroadcastPreferences()
        guard MatchingCode.isValid(code), AdmissionCredentials.validPassword(connectionPassword), code != connectionPassword else {
            saveGeneration = UUID(); queuedConfiguration = ""
            configurationReady = false
            status = "请设置邀请编号和6至64位连接密码"
            return
        }
        let values: [(String, Any)] = [("broadcastPageAudio", pageAudio), ("broadcastMicAudio", micAudio),
            ("broadcastInternetMode", internetMatchingEnabled ? "both" : "ipOnly"),
            ("broadcastInternetEnabled", internetEnabled), ("broadcastPassword", connectionPassword),
            ("broadcastBitrate", bitrate), ("broadcastFPS", fps), ("broadcastPrefersMotion", prefersMotion), ("broadcastResolution", String(resolution)),
            ("broadcastScreenPixels", "\(Int(UIScreen.main.nativeBounds.width))x\(Int(UIScreen.main.nativeBounds.height))")]
        let fingerprint = values.map { "\($0.0)=\($0.0 == "broadcastPassword" ? AdmissionCredentials.verifier(password: connectionPassword, invitation: code) : String(describing: $0.1))" }.joined(separator: ";")
        guard fingerprint != queuedConfiguration else { return }
        queuedConfiguration = fingerprint
        let generation = UUID(); saveGeneration = generation
        configurationReady = false
        let updatedCode = code
        Self.settingsQueue.async {
            let store = BroadcastSettings.store
            if store.string(forKey: "broadcastCode") != updatedCode {
                store.set("", forKey: "broadcastInternetStatus")
            }
            let saved = values.map { store.set($0.1, forKey: $0.0) }.allSatisfy { $0 }
            DispatchQueue.main.async {
                guard saveGeneration == generation else { return }
                configurationReady = saved
                if !saved { queuedConfiguration = ""; status = "投屏配置无法共享，请检查应用签名" }
                else { refreshStatus() }
            }
        }
    }

    private func refreshStatus() {
        guard configurationReady, !refreshing else { return }
        refreshing = true
        Self.settingsQueue.async {
            let snapshot = SenderLiveStatus()
            DispatchQueue.main.async {
                refreshing = false
                active = snapshot.active; peers = snapshot.peers; pending = snapshot.active ? snapshot.pending : [];
                if let id = pendingSubmission, !pending.contains(where: { $0.id == id }) { pendingSubmission = nil }
                localIPs = snapshot.localIPs
                signalPort = snapshot.signalPort; internetPort = snapshot.internetPort; browserPort = snapshot.browserPort
                internetStatus = snapshot.internetStatus; resolutionStatus = snapshot.resolutionStatus
                status = !snapshot.active && snapshot.status == "正在投屏" ? "投屏已结束" : snapshot.status
            }
        }
    }

    private struct SenderInitialSettings {
        let password = BroadcastSettings.store.string(forKey: "broadcastPassword") ?? ""
        let pageAudio = BroadcastSettings.store.bool(forKey: "broadcastPageAudio", default: true)
        let micAudio = BroadcastSettings.store.bool(forKey: "broadcastMicAudio", default: true)
        let code = BroadcastSettings.store.string(forKey: "broadcastCode")
        let bitrate = BroadcastSettings.store.integer(forKey: "broadcastBitrate")
        let fps = BroadcastSettings.store.integer(forKey: "broadcastFPS")
        let prefersMotion = BroadcastSettings.store.bool(forKey: "broadcastPrefersMotion")
        let resolution = BroadcastSettings.store.string(forKey: "broadcastResolution")
        let internetEnabled = BroadcastSettings.store.bool(forKey: "broadcastInternetEnabled", default: true)
        let internetMode = BroadcastSettings.store.string(forKey: "broadcastInternetMode")
    }
    private static func readSettings() async -> SenderInitialSettings {
        await withCheckedContinuation { continuation in
            settingsQueue.async { continuation.resume(returning: SenderInitialSettings()) }
        }
    }
    private func browserAddress(_ title: String, _ value: String) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
            }
            Spacer()
            Button("复制") { UIPasteboard.general.string = value }.floatingLightButton(.automatic).accessibilityLabel("复制\(title)网页接收地址")
            ReceiverQRCodeButton(route: title, address: value)
        }
    }

    private struct SenderLiveStatus {
        let active: Bool
        let peers: [PeerDiagnostic]
        let pending: [PendingConnection]
        let localIPs: String
        let signalPort: Int
        let internetPort: Int
        let browserPort: Int
        let internetStatus: String
        let resolutionStatus: String
        let status: String
        init() {
            active = BroadcastSettings.isActive
            let store = BroadcastSettings.store
            peers = active ? (store.string(forKey: "broadcastPeers").flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode([PeerDiagnostic].self, from: $0) } ?? []) : []
            pending = (store.string(forKey: "broadcastPending").flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode([PendingConnection].self, from: $0) }) ?? []
            localIPs = store.string(forKey: "broadcastLocalIPs") ?? ""
            signalPort = store.integer(forKey: "broadcastSignalPort")
            internetPort = store.integer(forKey: "broadcastInternetPort")
            browserPort = store.integer(forKey: "broadcastBrowserPort")
            internetStatus = store.string(forKey: "broadcastInternetStatus") ?? "等待广域网匹配"
            resolutionStatus = store.string(forKey: "broadcastResolutionStatus") ?? ""
            status = store.string(forKey: "broadcastStatus") ?? "等待开始"
        }
    }
}

private struct SystemBroadcastButton: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        picker.preferredExtension = (Bundle.main.bundleIdentifier ?? "") + ".broadcast"
        picker.showsMicrophoneButton = true
        picker.tintColor = .systemBlue
        picker.accessibilityLabel = "开始或停止屏幕投屏"
        return picker
    }
    func updateUIView(_ view: RPSystemBroadcastPickerView, context: Context) {}
}
