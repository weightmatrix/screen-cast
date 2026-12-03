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
    @StateObject private var settingsCamera = CastCamera()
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
        }.preferredColorScheme(AppSkin.victorian(skin) ? .light : (skin == AppSkin.floatingLight ? nil : .dark))
        .tint(AppSkin.victorian(skin) ? AppSkin.ink : (skin == AppSkin.floatingLight ? FloatingLight.accent : .blue))
        .toggleStyle(OrnamentalToggleStyle())
        .overlay(alignment: .topTrailing) {
            Button { showSettings = true } label: {
                Image(systemName: "gearshape").font(.system(size: 17)).frame(width: 32, height: 32)
            }
            .accessibilityLabel("设置")
            .floatingLightButton(.plain, compact: true).foregroundStyle(.secondary).padding(8)
        }
        .sheet(isPresented: $showSettings) {
            NavigationView {
                Form { Section("皮肤") { AppSkinPicker(); if AppSkin.victorian(skin) { VictorianHeading(title: "投屏自由") } }; Section("语言") { AppLanguagePicker() }; RoomPreferences(); Section("声音、摄像设备与测试") { RoomAudioControls(receiver: appMode == "receive", senderCamera: settingsCamera, cameraPreviewOnly: true) } }
                    .floatingLightButtons()
                    .appSettingsPaper()
                    .navigationTitle("设置")
                    .toolbar { ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showSettings = false }
                            .floatingLightButton(.automatic, prominent: true)
                    } }
            }.navigationViewStyle(.stack)
                .environment(\.locale, AppLanguage.locale(language))
        }
        .overlay { if appMode == "receive" { RoomChatOverlay() } }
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

    @ViewBuilder private var content: some View {
            switch appMode {
            case "cast": iPadSenderView()
            case "receive": ContentView()
            default: ModePicker(select: { appMode = $0 })
            }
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
