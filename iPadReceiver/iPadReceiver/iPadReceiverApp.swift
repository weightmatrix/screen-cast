import SwiftUI
import UIKit

@main
struct iPadReceiverApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system.rawValue
    init() { StartupTiming.entered = ProcessInfo.processInfo.systemUptime }
    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(\.locale, AppLanguage.locale(language))
                .onAppear { updateIdleTimer(scenePhase) }
        }
        .onChange(of: scenePhase) { phase in updateIdleTimer(phase) }
    }

    private func updateIdleTimer(_ phase: ScenePhase) {
        UIApplication.shared.isIdleTimerDisabled = phase != .background
    }
}

struct RootView: View {
    @AppStorage("appMode") private var appMode = ""
    @State private var showSettings = false
    @State private var connectionPassword = ""
    @State private var broadcastActive = false
    @AppStorage("appearance.colorScheme") private var appearance: String?
    @AppStorage(AppSkin.key) private var skin = "victorian"
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system.rawValue
    var body: some View {
        Group {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--inspect-broadcast-resolution") {
                Text("分辨率诊断").task {
                    let store = BroadcastSettings.store
                    ConnectionDiag.shared.log("ResolutionInspect stored=\(store.string(forKey: "broadcastResolution") ?? "missing") active=\(BroadcastSettings.isActive) actual=\(store.string(forKey: "broadcastResolutionStatus") ?? "missing") screen=\(UIScreen.main.nativeBounds) nativeScale=\(UIScreen.main.nativeScale)")
                }
            } else {
                content
            }
            #else
            content
            #endif
        }
        .preferredColorScheme(AppSkin.victorian(skin) ? .light : AppAppearance.scheme(resolvedAppearance))
        .tint(AppSkin.victorian(skin) ? AppSkin.ink : (skin == AppSkin.floatingLight ? FloatingLight.accent : .blue))
        .toggleStyle(OrnamentalToggleStyle())
        .sheet(isPresented: $showSettings) {
            iPadSettingsView(
                receiver: appMode == "receive", sender: appMode == "cast",
                broadcastActive: broadcastActive,
                appearance: Binding(get: { resolvedAppearance }, set: { appearance = $0 }),
                connectionPassword: $connectionPassword
            )
            .environment(\.locale, AppLanguage.locale(language))
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in RoomSession.shared.pollBroadcast() }
        .onAppear { StartupTiming.rootVisible(); ConnectionNotifications.shared.prepare() }
        .task {
            await CastAccount.shared.restore()
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--verify-native-audio") { await NativeAudioVerification.run() }
            if ProcessInfo.processInfo.arguments.contains("--verify-native-routes") { await NativeRoutesVerification.run() }
            if ProcessInfo.processInfo.arguments.contains("--verify-broadcast-encoder") {
                await BroadcastVerification.run()
            }
            #endif
        }
    }

    private var resolvedAppearance: String {
        appearance ?? (skin == AppSkin.floatingLight ? "system" : "dark")
    }

    @ViewBuilder private var content: some View {
        switch appMode {
        case "cast":
            iPadSenderView(connectionPassword: $connectionPassword, active: $broadcastActive) {
                showSettings = true
            }
        case "receive":
            ContentView { showSettings = true }
        default:
            ModePicker(select: { appMode = $0 })
                .overlay(alignment: .topTrailing) {
                    iPadSettingsButton { showSettings = true }.padding(8)
                }
        }
    }
}

struct iPadSettingsButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "gearshape")
                .font(.system(size: 17, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .floatingLightButton(.plain, compact: true)
        .accessibilityLabel("设置")
        .accessibilityIdentifier("ipad-settings-button")
    }
}

private struct iPadSettingsView: View {
    let receiver: Bool
    let sender: Bool
    let broadcastActive: Bool
    @Binding var appearance: String
    @Binding var connectionPassword: String
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AppSkin.key) private var skin = "victorian"
    @StateObject private var settingsCamera = CastCamera()
    @ObservedObject private var account = CastAccount.shared
    @State private var passwordDraft = ""

    var body: some View {
        NavigationView {
            Form {
                Section("皮肤") {
                    AppSkinPicker()
                    if AppSkin.victorian(skin) { VictorianHeading(title: "投屏自由") }
                }
                AppColorSchemeSettings(appearance: $appearance)
                Section("语言") { AppLanguagePicker() }
                RoomPreferences()
                if sender {
                    Section("连接密码") {
                        HStack(spacing: 8) {
                            if AdmissionCredentials.validPassword(connectionPassword) {
                                Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                                Text("已设置连接密码（共 \(connectionPassword.count) 位）")
                                    .fontWeight(.medium)
                            } else {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                Text("未设置连接密码（必填，否则无法开始投屏）")
                                    .fontWeight(.medium)
                                    .foregroundStyle(.orange)
                            }
                        }
                        SecureField(AdmissionCredentials.validPassword(connectionPassword) ? "输入新连接密码以修改（6–64位）" : "连接密码（6–64位，必填）", text: $passwordDraft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button(AdmissionCredentials.validPassword(connectionPassword) ? "更新连接密码" : "设置连接密码") {
                            connectionPassword = passwordDraft
                            passwordDraft = ""
                        }
                        .disabled(broadcastActive || !AdmissionCredentials.validPassword(passwordDraft)
                                  || passwordDraft == account.savedMatchingCode)
                        Text(broadcastActive ? "停止广播后可修改连接密码" :
                                (passwordDraft == account.savedMatchingCode && !passwordDraft.isEmpty) ? "连接密码不能与匹配码相同" :
                                (AdmissionCredentials.validPassword(connectionPassword) ? "已设置密码；接收者连接时需填写此密码" : "请先设置密码，否则无法开始投屏"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("声音、摄像设备与测试") {
                    RoomAudioControls(receiver: receiver, senderCamera: settingsCamera, cameraPreviewOnly: true)
                }
            }
            .toggleStyle(OrnamentalToggleStyle())
            .floatingLightButtons()
            .appSettingsPaper()
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .floatingLightButton(.automatic, prominent: true)
                }
            }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(AppSkin.victorian(skin) ? .light : AppAppearance.scheme(appearance))
    }
}

private enum StartupTiming {
    static var entered = ProcessInfo.processInfo.systemUptime
    private static var reported = false
    static func rootVisible() {
        guard !reported else { return }; reported = true
        let milliseconds = (ProcessInfo.processInfo.systemUptime - entered) * 1000
        NSLog("[Startup] nativeEntryToRootMS=%.1f system=%@", milliseconds, UIDevice.current.systemVersion)
    }
}

struct ModePicker: View {
    @AppStorage(AppSkin.key) private var skin = "victorian"
    let select: (String) -> Void

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                AppPaperBackground().ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 28) {
                        Image(systemName: "display.2")
                            .font(.system(size: 64))
                            .foregroundStyle(.blue)
                        if AppSkin.victorian(skin) { VictorianHeading(title: AppPresentation.title) } else { Text(AppPresentation.title).font(.largeTitle.bold()) }

                        VStack(spacing: 16) {
                            Button {
                                select("receive")
                            } label: {
                                HStack {
                                    Image(systemName: "arrow.down.circle.fill")
                                        .font(.title2)
                                    Text("接收")
                                        .font(.title3.bold())
                                }
                                .frame(width: 220, height: 64)
                            }
                            .floatingLightButton(.borderedProminent, prominent: true)
                            .tint(.blue)

                            Button {
                                select("cast")
                            } label: {
                                HStack {
                                    Image(systemName: "arrow.up.circle.fill")
                                        .font(.title2)
                                    Text("投屏")
                                        .font(.title3.bold())
                                }
                                .frame(width: 220, height: 64)
                            }
                            .floatingLightButton(.bordered)
                            .tint(.blue)
                        }

                        Text("整屏投屏，或接收另一台设备的画面")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: geometry.size.height)
                }
            }
        }
    }
}
