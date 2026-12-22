import SwiftUI
import AppKit

@main
struct MacCasterApp: App {
    @NSApplicationDelegateAdaptor(RecordingAppDelegate.self) private var appDelegate
    @StateObject private var streamer = ScreenStreamer()
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system.rawValue
    @AppStorage("appearance.colorScheme") private var appearance = "system"
    @AppStorage("appMode") private var activeMode = "cast"
    @AppStorage(AppSkin.key) private var appSkin = "victorian"

    init() {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--verify-route-switch") {
            Task { @MainActor in await NativeVideoPeer.verifyRouteSwitch() }
        }
        if let index = arguments.firstIndex(of:"--verify-relay-fallback"), index + 1 < arguments.count {
            let url = URL(fileURLWithPath:arguments[index+1])
            Task { @MainActor in await NativeVideoPeer.verifyRelayFallback(configurationURL:url) }
        }
        if arguments.contains("--verify-native-scenario"), let index = arguments.firstIndex(of: "--scenario-control"), index + 1 < arguments.count {
            let url = URL(fileURLWithPath: arguments[index + 1])
            Task { @MainActor in await NativeBenchmark.run(controlURL: url) }
        }
        if arguments.contains("--verify-native-audio") { Task { @MainActor in await NativeAudioVerification.run() } }
        if arguments.contains("--verify-native-routes") {
            Task { @MainActor in await NativeRoutesVerification.run() }
        }
        // 【诊断·暂存·网页声音】后台自跑真实 BrowserReceiverServer + 硬件播放引擎供浏览器联调采数
        if arguments.contains("--diag-web-audio") {
            Task { @MainActor in await Self.runWebAudioDiagnosticHarness() }
        }
        #endif
    }

    #if DEBUG
    @MainActor private static func runWebAudioDiagnosticHarness() async {
        _ = WebAudioTempDiag.shared
        let approvalDelayMs = Int(ProcessInfo.processInfo.environment["TOUPING_DIAG_APPROVAL_MS"] ?? "0") ?? 0
        let savedOutputUID = UserDefaults.standard.string(forKey: "room.outputDevice")
        if let overrideOut = ProcessInfo.processInfo.environment["TOUPING_DIAG_OUTPUT_UID"] {
            RoomAudioSettings.shared.selectOutput(overrideOut)
        }
        defer {
            if ProcessInfo.processInfo.environment["TOUPING_DIAG_OUTPUT_UID"] != nil {
                if let savedOutputUID { UserDefaults.standard.set(savedOutputUID, forKey: "room.outputDevice") }
                else { UserDefaults.standard.removeObject(forKey: "room.outputDevice") }
            }
        }
        let source = NativeScreenSource()
        source.configure(fps: 15, dimension: 640)
        source.audio.configure(page: true, microphone: false)
        let lanIPs = CastingServer.localIPs
        WebAudioTempDiag.shared.log("自采启动", "port=20319 approvalDelayMs=\(approvalDelayMs) lanIPs=\(lanIPs)")
        let server = BrowserReceiverServer(port: 20319, code: { "61328407" }, addresses: { lanIPs }) {
            NativeVideoPeer(source: source, internet: false, bitrate: 4_000_000, fps: 15)
        }
        server.password = { "Fixture-only-71" }
        server.requestApproval = { id, app, ip, nick, reply in
            WebAudioTempDiag.shared.log("自采审批", "收到申请 id=\(id.prefix(8)) nick=\(nick) ip=\(ip) app=\(app) delayMs=\(approvalDelayMs)")
            if approvalDelayMs > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(approvalDelayMs)) { reply(true) }
            } else {
                reply(true)
            }
        }
        server.reserveSlot = { SenderConnectionBudget.reserve($0, internet: false) }
        server.releaseSlot = { SenderConnectionBudget.release($0) }
        server.onReady = { ready in NSLog("DiagWebAudioHarness READY=%d lanIPs=%@", ready ? 1 : 0, lanIPs.joined(separator: ",")) }
        server.start()
        defer { server.stop() }
        var pixel: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel)
        guard let pixel else { return }
        CIContext().render(CIImage(color: CIColor(red: 0.15, green: 0.35, blue: 0.25)).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 360)), to: pixel)
        let durationSec = Double(ProcessInfo.processInfo.environment["TOUPING_DIAG_DURATION_SEC"] ?? "35") ?? 35
        let start = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - start < durationSec {
            source.append(pixel)
            try? await Task.sleep(nanoseconds: 66_666_667)
        }
        exit(0)
    }
    #endif

    var body: some Scene {
        WindowGroup("投屏") {
            RootView()
                .onAppear { CastingAppearanceIcon.shared.start() }
                .background(NativeWindowCapabilities().frame(width: 0, height: 0))
                .environment(\.locale, AppLanguage.locale(language))
                .focusEffectDisabled()
                .preferredColorScheme(AppSkin.victorian(appSkin) ? .light : AppAppearance.scheme(appearance))
                .environmentObject(streamer)
                .overlay { if activeMode == "receive" { RoomChatOverlay() } }
                .task {
                    await CastAccount.shared.restore()
                    _ = BaiduDrive.shared
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("--verify-native-motion") { await NativeRoutesVerification.motion() }
                    if ProcessInfo.processInfo.arguments.contains("--verify-native-receive") { await NativeRoutesVerification.receive() }
                    if ProcessInfo.processInfo.arguments.contains("--verify-native-capture") || ProcessInfo.processInfo.arguments.contains("--verify-native-publish") { await streamer.verifyNativeCapture() }
                    if ProcessInfo.processInfo.arguments.contains("--verify-display-pacing") {
                        await MacStreamImageView.verifyPacing()
                    }
                    if ProcessInfo.processInfo.arguments.contains("--verify-internet-publish") || ProcessInfo.processInfo.arguments.contains("--verify-internet-casting") || ProcessInfo.processInfo.arguments.contains("--verify-internet-ip") || ProcessInfo.processInfo.arguments.contains("--verify-casting") || ProcessInfo.processInfo.arguments.contains("--verify-live-quality") {
                        await streamer.verifyCasting()
                    }
                    #endif
                }
        }
        .defaultSize(width: 820, height: 600)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .help) {
                Link("隐私政策", destination: AppPresentation.privacyURL)
                Link("技术支持", destination: AppPresentation.supportURL)
            }
        }
        Settings {
            AppearanceSettingsView()
                .background(NativeWindowCapabilities().frame(width: 0, height: 0))
                .environmentObject(streamer)
                .environment(\.locale, AppLanguage.locale(language))
                .focusEffectDisabled()
                .preferredColorScheme(AppSkin.victorian(appSkin) ? .light : AppAppearance.scheme(appearance))
        }
    }
}

private struct AppearanceSettingsView: View {
    @EnvironmentObject private var streamer: ScreenStreamer
    @StateObject private var settingsCamera = CastCamera()
    @AppStorage("appMode") private var activeMode = "cast"
    @State private var passwordDraft = ""
    @State private var passwordError = false
    @AppStorage("appearance.skin") private var skin = "victorian"
    @AppStorage("appearance.colorScheme") private var appearance = "system"

    var body: some View {
        Form {
            Section("皮肤") {
                AppSkinPicker()
                if AppSkin.victorian(skin) { VictorianHeading(title: "投屏自由") }

            }
            Section("录课存储") { RecordingFolderSettings() }
            Section("百度网盘录课") { BaiduDriveSettings() }
            AppColorSchemeSettings(appearance: $appearance)
            Section("语言") {
                AppLanguagePicker()
            }
            RoomPreferences()
            Section("连接密码") {
                HStack(spacing: 8) {
                    if AdmissionCredentials.validPassword(streamer.connectionPassword) {
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                        Text("已设置连接密码（共 \(streamer.connectionPassword.count) 位）")
                            .fontWeight(.medium)
                    } else {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text("未设置连接密码（必填，否则无法开始投屏）")
                            .foregroundStyle(.orange)
                            .fontWeight(.medium)
                    }
                }
                SecureField(AdmissionCredentials.validPassword(streamer.connectionPassword) ? "输入新连接密码以修改（6–64位）" : "连接密码（6–64位，必填）", text: $passwordDraft)
                Button(AdmissionCredentials.validPassword(streamer.connectionPassword) ? "更新连接密码" : "设置连接密码") {
                    passwordError = !streamer.updateConnectionPassword(passwordDraft)
                    if !passwordError { passwordDraft = "" }
                }.disabled(!AdmissionCredentials.validPassword(passwordDraft) || passwordDraft == CastAccount.shared.savedMatchingCode)
                Text(passwordError ? "密码保存失败，请重试" :
                        (passwordDraft == CastAccount.shared.savedMatchingCode && !passwordDraft.isEmpty) ? "连接密码不能与匹配码相同" :
                        AdmissionCredentials.validPassword(streamer.connectionPassword) ? "修改密码会断开当前连接；接收者还须填写申请文字" : "请先设置密码，接收者还须填写申请文字")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("声音、摄像设备与测试") {
                RoomAudioControls(receiver: activeMode == "receive", senderCamera: settingsCamera, cameraPreviewOnly: true)
            }
        }
        .formStyle(.grouped)
        .toggleStyle(OrnamentalToggleStyle())
        .floatingLightButtons()
        .scrollContentBackground(skin == AppSkin.floatingLight || AppSkin.victorian(skin) ? .hidden : .visible)
        .background(AppPaperBackground())
        .preferredColorScheme(AppSkin.victorian(skin) ? .light : nil)
        .font(.system(size: 16))
        .controlSize(.large)
        .padding(.horizontal, 16)
        .background(AppPaperBackground())
        .overlay { if AppSkin.victorian(skin) { VictorianFrame() } }
        .frame(width: 680, height: 760)
        .navigationTitle("设置")
    }
}

struct AppGlassButtonStyle: ButtonStyle {
    var prominent = false
    var selected = false
    var compact = false
    @AppStorage(AppSkin.key) private var skin = "victorian"
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let label = configuration.label
            .font(.system(size: 16, weight: .medium))
            .padding(.horizontal, 18)
            .frame(minWidth: 24, minHeight: 46)
            .contentShape(RoundedRectangle(cornerRadius: 14))
            .background { StateOrnament(active: selected) }
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
        if skin == AppSkin.floatingLight {
            FloatingLight.Control(prominent: prominent, selected: selected, compact: compact, danger: configuration.role == .destructive)
                .makeBody(configuration: configuration)
        } else if AppSkin.victorian(skin) {
            label.foregroundStyle(selected ? Color(red: 0.17, green: 0.40, blue: 0.25) : Color.primary)
                .background(LinearGradient(colors: prominent ? [AppSkin.ivory, AppSkin.brass.opacity(0.16)] : [AppSkin.paper, AppSkin.ivory.opacity(0.5)], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 3))
                .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(selected ? Color(red: 0.20, green: 0.48, blue: 0.30) : AppSkin.brass, lineWidth: 0.8))
                .overlay(RoundedRectangle(cornerRadius: 2).inset(by: 3).strokeBorder(AppSkin.brass.opacity(0.35), lineWidth: 0.5))
        } else if #available(macOS 26.0, *) {
            if prominent || selected {
                label.glassEffect(.regular.tint((selected ? Color.green : Color.accentColor).opacity(0.18)).interactive(), in: RoundedRectangle(cornerRadius: 14))
            } else {
                label.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 14))
            }
        } else {
            label.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? Color.green.opacity(0.5) : Color.primary.opacity(configuration.isPressed ? 0.2 : 0.08)))
        }
    }
}

struct RootView: View {
    @AppStorage("appMode") private var appMode = "cast"
    @AppStorage("appearance.skin") private var skin = "victorian"
    @EnvironmentObject private var streamer: ScreenStreamer
    @State private var showAddSheet = false
    @State private var sessionsBeforeAdding = Set<UUID>()

    var body: some View {
        VStack(spacing: 0) {
            if AppSkin.victorian(skin) { VictorianHeading(title: "李知本·投屏自由").padding(.horizontal, 40).padding(.top, 14) }
            modeBar
            Group {
            if appMode == "receive" { MacReceiverView() }
            else { ContentView(onAdd: beginAdding) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if AppSkin.victorian(skin) { AppSkin.paper.ignoresSafeArea() }
            else { AppPaperBackground().ignoresSafeArea() }
        }
        .toggleStyle(OrnamentalToggleStyle())
        .font(.system(size: 16))
        .buttonStyle(AppGlassButtonStyle())
        .controlSize(.large)
        .tint(AppSkin.victorian(skin) ? AppSkin.ink : (skin == AppSkin.floatingLight ? FloatingLight.accent : CastStyle.accent))
        .preferredColorScheme(AppSkin.victorian(skin) ? .light : nil)
        .onAppear { ConnectionNotifications.shared.prepare() }
        .sheet(isPresented: $showAddSheet, onDismiss: {
            if streamer.sessions.contains(where: { !sessionsBeforeAdding.contains($0.id) }) { appMode = "cast" }
        }) {
            AddStreamSheet(streamer: streamer, isPresented: $showAddSheet)
                .focusEffectDisabled()
        }
    }

    private var modeBar: some View {
            HStack(spacing: 18) {
                HStack(spacing: 12) {
                    Button { appMode = "cast" } label: {
                        Label("投屏", systemImage: "arrow.up.right.video")
                    }
                        .buttonStyle(AppGlassButtonStyle(selected: appMode == "cast"))
                        .accessibilityAddTraits(appMode == "cast" ? .isSelected : [])
                    Button { appMode = "receive" } label: {
                        Label("接收", systemImage: "arrow.down.left.video")
                    }
                        .buttonStyle(AppGlassButtonStyle(selected: appMode == "receive"))
                        .accessibilityAddTraits(appMode == "receive" ? .isSelected : [])
                }
                .labelStyle(.titleAndIcon)
                .padding(skin == AppSkin.floatingLight ? 5 : 0)
                .floatingLightSurface(in: Capsule(), enabled: skin == AppSkin.floatingLight)
                .frame(maxWidth: .infinity)
            }
            .overlay(alignment: .trailing) {
                Button(action: beginAdding) { Label("添加投屏", systemImage: "plus") }
                    .labelStyle(.iconOnly).buttonStyle(AppGlassButtonStyle(compact: true)).help("添加投屏").padding(.trailing, 24)
            }
            .padding(.horizontal, 24).padding(.vertical, 10)
    }

    private func beginAdding() {
        sessionsBeforeAdding = Set(streamer.sessions.map(\.id))
        streamer.loadShareableContent()
        showAddSheet = true
    }
}

struct MacModePicker: View {
    let select: (String) -> Void

    var body: some View {
        VStack(spacing: 28) {
            Image(systemName: "display.2")
                .font(.system(size: 56))
                .foregroundStyle(.blue)
            Text("投屏").font(.largeTitle.bold())

            HStack(spacing: 24) {
                Button {
                    select("cast")
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.up.circle.fill").font(.title)
                        Text("投屏").font(.title3.bold())
                    }
                    .frame(width: 140, height: 90)
                }
                .buttonStyle(AppGlassButtonStyle(prominent: true))
                .tint(.blue)

                Button {
                    select("receive")
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill").font(.title)
                        Text("接收").font(.title3.bold())
                    }
                    .frame(width: 140, height: 90)
                }
                .buttonStyle(AppGlassButtonStyle(prominent: true))
                .tint(.green)
            }
        }
        .padding(40)
        .frame(width: 420, height: 320)
    }
}

// Keep the native green window control available even when content supplies minimum dimensions.
private struct NativeWindowCapabilities: NSViewRepresentable {
    @AppStorage(AppSkin.key) private var skin = "victorian"
    final class Probe: NSView {
        var paper = NSColor.windowBackgroundColor
        func configure() {
            guard let window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.backgroundColor = paper
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configure()
            guard let window else { return }
            window.styleMask.insert(.resizable)
            window.collectionBehavior.remove(.fullScreenAuxiliary)
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.standardWindowButton(.zoomButton)?.isEnabled = true
        }
    }
    func makeNSView(context: Context) -> Probe { let view = Probe(); view.paper = AppSkin.victorian(skin) ? NSColor(AppSkin.paper) : .windowBackgroundColor; return view }
    func updateNSView(_ view: Probe, context: Context) { view.paper = AppSkin.victorian(skin) ? NSColor(AppSkin.paper) : .windowBackgroundColor; view.configure() }
}
