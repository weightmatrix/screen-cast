import SwiftUI
import AVFoundation
#if os(iOS)
import AVKit
#endif

extension View {
    @ViewBuilder func onCompatibleChange<Value: Equatable>(of value: Value, perform action: @escaping (Value) -> Void) -> some View {
        #if os(macOS)
        onChange(of: value) { _, newValue in action(newValue) }
        #else
        if #available(iOS 17, *) {
            onChange(of: value) { _, newValue in action(newValue) }
        } else {
            onChange(of: value, perform: action)
        }
        #endif
    }
}

enum ChatCorner: String, CaseIterable, Identifiable {
    case bottomLeft, bottomRight, topLeft, topRight
    var id: String { rawValue }
    var title: String { switch self { case .bottomLeft: "左下角"; case .bottomRight: "右下角"; case .topLeft: "左上角"; case .topRight: "右上角" } }
    var alignment: Alignment { switch self { case .bottomLeft: .bottomLeading; case .bottomRight: .bottomTrailing; case .topLeft: .topLeading; case .topRight: .topTrailing } }
}

struct RoomPreferences: View {
    @AppStorage("connections.autoAllow") private var autoAllow = false
    @AppStorage("room.nickname") private var nickname = ""
    @AppStorage("room.chatCorner") private var corner = ChatCorner.bottomLeft.rawValue
    @AppStorage("room.chatOpacity") private var opacity = 0.9
    var body: some View {
        CastAccountSettings()
        Section("接入设置") {
            Toggle("允许自动连接", isOn: $autoAllow)
                .onAppear { syncAutoAllow() }
                .onCompatibleChange(of: autoAllow) { _ in syncAutoAllow() }
            Text("开启后，密码验证通过的接收者自动获准接入，无需逐个允许。现有连接数量限制仍然有效。")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("共用聊天室") {
            TextField("昵称（留空自动分配，最多32字）", text: $nickname)
                .onCompatibleChange(of: nickname) { value in
                    if value.count > 32 { nickname = String(value.prefix(32)) }; RoomSession.shared.refreshNickname()
                }
            Picker("聊天位置", selection: $corner) {
                ForEach(ChatCorner.allCases) { value in Text(LocalizedStringKey(value.title)).tag(value.rawValue) }
            }
            HStack { Text("透明度"); Slider(value: $opacity, in: 0.35...1) }
            Text("昵称由使用者自行填写，不代表真实身份。聊天仅保留当前会话最近200条，不上传服务器。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private func syncAutoAllow() {
        #if os(iOS)
        BroadcastSettings.store.set(autoAllow, forKey: "connections.autoAllow")
        #endif
        NotificationCenter.default.post(name: Notification.Name("touping.autoAllowChanged"), object: nil)
    }
}

enum AudioGlyphKind { case microphone, speaker, camera, devices }

/// Monochrome engraved outlines, using the same palette as the ornamental controls.
struct AudioGlyph: Shape {
    let kind: AudioGlyphKind
    var off = false
    func path(in rect: CGRect) -> Path {
        var path = Path()
        switch kind {
        case .microphone:
            path.addRoundedRect(in: CGRect(x: 9, y: 2, width: 6, height: 12), cornerSize: CGSize(width: 3, height: 3))
            path.move(to: CGPoint(x: 5, y: 10)); path.addCurve(to: CGPoint(x: 19, y: 10), control1: CGPoint(x: 4, y: 22), control2: CGPoint(x: 20, y: 22))
            path.move(to: CGPoint(x: 12, y: 18)); path.addLine(to: CGPoint(x: 12, y: 22))
            path.move(to: CGPoint(x: 8, y: 22)); path.addLine(to: CGPoint(x: 16, y: 22))
        case .speaker:
            path.move(to: CGPoint(x: 3, y: 9)); path.addLines([CGPoint(x: 7, y: 9), CGPoint(x: 12, y: 4), CGPoint(x: 12, y: 20), CGPoint(x: 7, y: 15), CGPoint(x: 3, y: 15)]); path.closeSubpath()
            for x: CGFloat in [16, 20] {
                path.move(to: CGPoint(x: x, y: x == 16 ? 8 : 5))
                path.addQuadCurve(to: CGPoint(x: x, y: x == 16 ? 16 : 19), control: CGPoint(x: x + 5, y: 12))
            }
        case .camera:
            path.addRoundedRect(in: CGRect(x: 3, y: 6, width: 13, height: 12), cornerSize: CGSize(width: 2, height: 2))
            path.move(to: CGPoint(x: 16, y: 10))
            path.addLines([CGPoint(x: 21, y: 7), CGPoint(x: 21, y: 17), CGPoint(x: 16, y: 14)])
        case .devices:
            path.addRoundedRect(in: CGRect(x: 3, y: 4, width: 18, height: 14), cornerSize: CGSize(width: 2, height: 2))
            path.move(to: CGPoint(x: 8, y: 21)); path.addLine(to: CGPoint(x: 16, y: 21))
            path.move(to: CGPoint(x: 12, y: 18)); path.addLine(to: CGPoint(x: 12, y: 21))
            for x: CGFloat in [8, 12, 16] { path.addEllipse(in: CGRect(x: x - 0.6, y: 10.4, width: 1.2, height: 1.2)) }
        }
        if off && kind != .devices { path.move(to: CGPoint(x: 3, y: 3)); path.addLine(to: CGPoint(x: 21, y: 21)) }
        return path.applying(CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24).concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }
}

struct AudioLevelIcon: View {
    let kind: AudioGlyphKind
    let level: Float
    var size: CGFloat = 25

    var body: some View {
        let fill = CGFloat(min(1, max(0, level) * 4))
        let stroke = StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
        AudioGlyph(kind: kind).stroke(style: stroke).foregroundStyle(.secondary)
            .overlay {
                AudioGlyph(kind: kind).stroke(.green, style: stroke)
                    .mask(alignment: .bottom) { Rectangle().frame(height: size * fill) }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct RoomAudioControls: View {
    @ObservedObject private var audio = RoomAudioSettings.shared
    @ObservedObject private var room = RoomSession.shared
    @State private var input = UserDefaults.standard.string(forKey: "room.inputDevice") ?? ""
    @State private var output = RoomAudioSettings.shared.outputID
    var receiver = false
    var senderMicrophone: Binding<Bool>? = nil
    var senderCamera: CastCamera? = nil
    var cameraPreviewOnly = false
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                Text("话筒").font(.headline)
                HStack(spacing: 8) {
                    AudioLevelIcon(kind: .microphone, level: audio.inputLevel).frame(width: 34, height: 34)
                    if let senderMicrophone {
                        AudioActionButton(title: senderMicrophone.wrappedValue ? "话筒已开启" : "话筒已关闭", active: senderMicrophone.wrappedValue) { senderMicrophone.wrappedValue.toggle() }
                    } else if receiver {
                        AudioActionButton(title: audio.microphoneEnabled ? "话筒已开启" : "话筒已关闭", active: audio.microphoneEnabled) { audio.setReceiverMicrophone(!audio.microphoneEnabled) }.disabled(!room.receiverCanSpeak)
                    }
                    AudioActionButton(title: audio.testing ? "停止测试" : "测试话筒", active: audio.testing) { audio.setTesting(!audio.testing) }
                }
                Picker("话筒设备", selection: $input) {
                    Text("系统默认").tag(""); ForEach(audio.inputs) { Text(verbatim: $0.name).tag($0.id) }
                }
                if !receiver && senderMicrophone == nil { Text("投屏话筒请在对应投屏源的设置中开启。").font(.caption).foregroundStyle(.secondary) }
                if receiver && !room.receiverCanSpeak { Text("连接就绪后可开启话筒；测试和设备选择无需连接。").font(.caption).foregroundStyle(.secondary) }
            }.padding(16).overlay(RoundedRectangle(cornerRadius: 5).stroke(.secondary.opacity(0.25)))
            VStack(alignment: .leading, spacing: 12) {
                Text("喇叭").font(.headline)
                HStack(spacing: 8) {
                    AudioLevelIcon(kind: .speaker, level: audio.outputLevel).frame(width: 34, height: 34)
                    AudioActionButton(title: audio.receivesVoices ? "声音已开启" : "声音已关闭", active: audio.receivesVoices) { audio.receivesVoices.toggle() }
                    AudioActionButton(title: "测试喇叭", active: false) { audio.testSpeaker() }
                }
                #if os(macOS)
                Picker("声音输出设备", selection: $output) {
                    Text("系统默认").tag(""); ForEach(audio.outputs) { Text(verbatim: $0.name).tag($0.id) }
                }
                #else
                HStack { Text("声音输出由系统选择").font(.caption); SystemAudioRoutePicker().frame(width: 30, height: 30) }
                #endif
                Text("这里控制共用语音的播放；投屏原声由接收页喇叭控制。").font(.caption).foregroundStyle(.secondary)
            }.padding(16).overlay(RoundedRectangle(cornerRadius: 5).stroke(.secondary.opacity(0.25)))
            if let senderCamera { CastCameraControls(camera: senderCamera, previewOnly: cameraPreviewOnly) }
            Button("刷新设备") { audio.refreshDevices() }
            Text("绿色音量图标表示当前音量。多人语音建议使用耳机，避免扬声器回声。").font(.caption).foregroundStyle(.secondary)
            if !audio.error.isEmpty { Text(audio.error).font(.caption).foregroundStyle(.red) }
        }.onAppear { audio.beginMetering(); output = audio.outputID }.onDisappear { audio.setTesting(false) }
            .onCompatibleChange(of: input) { audio.selectInput($0) }
            .onCompatibleChange(of: output) { if audio.outputID != $0 { audio.selectOutput($0) } }
            #if os(macOS)
            .onCompatibleChange(of: audio.selectedOutputUID) { if output != $0 { output = $0 } }
            #endif
    }
}

struct CastCameraControls: View {
    @ObservedObject var camera: CastCamera
    let previewOnly: Bool
    var canShare = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("摄像").font(.headline)
            HStack {
                AudioLevelIcon(kind: .camera, level: 0).frame(width: 34, height: 34)
                if !previewOnly {
                    AudioActionButton(title: camera.sharing ? "摄像已开启" : "摄像已关闭", active: camera.sharing) {
                        camera.setSharing(!camera.sharing)
                    }.disabled(!canShare && !camera.sharing)
                }
                AudioActionButton(title: camera.testing ? "停止测试" : "测试摄像", active: camera.testing) {
                    camera.setTesting(!camera.testing)
                }
            }
            Picker("摄像设备", selection: $camera.deviceID) {
                Text("系统默认").tag("")
                ForEach(camera.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }.onCompatibleChange(of: camera.deviceID) { _ in camera.refresh() }
            if camera.testing { CastCameraPreview(session: camera.session).frame(height: 144) }
            if previewOnly {
                Text("测试画面只在本机显示。").font(.caption).foregroundStyle(.secondary)
            } else if !canShare {
                Text("连接支持摄像的投送端后，可开启摄像分享。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !camera.message.isEmpty { Text(camera.message).font(.caption).foregroundStyle(.red) }
        }.padding(16).overlay(RoundedRectangle(cornerRadius: 5).stroke(.secondary.opacity(0.25)))
            .onDisappear { if camera.testing { camera.setTesting(false) } }
    }
}

#if os(macOS)
struct CastCameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspect
        view.wantsLayer = true
        view.layer = preview
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
#else
struct CastCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.videoGravity = .resizeAspect
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}
}
#endif

struct RoomChatPanel: View {
    @ObservedObject private var room = RoomSession.shared
    @State private var draft = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("共用聊天室").font(.headline); Spacer(); Text(verbatim: room.nickname).font(.caption).foregroundStyle(.secondary) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(room.messages) { message in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: message.author).font(.caption.bold()).foregroundStyle(.secondary)
                                Text(verbatim: message.text).font(.body).textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading).id(message.id)
                        }
                    }
                }.frame(height: 145)
                .onCompatibleChange(of: room.messages.last?.id) { _ in if let id = room.messages.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
            }
            HStack {
                TextField("输入文字，所有人可见", text: $draft).textFieldStyle(.roundedBorder).onSubmit { send() }
                Button("发送") { send() }.floatingLightButton(.bordered, prominent: true).disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !room.error.isEmpty { Text(room.error).font(.caption).foregroundStyle(.red) }
        }
    }
    private func send() { if room.send(draft) { draft = "" } }
}

struct RoomChatOverlay: View {
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if open {
                RoomChatPanel().padding(14).frame(width: 290)
                    .background(.regularMaterial.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
            }
            Button { open.toggle() } label: {
                Image(systemName: open ? "xmark" : "text.bubble").font(.system(size: 15, weight: .medium))
                    .frame(width: 30, height: 30).contentShape(Circle())
            }.floatingLightButton(.plain, compact: true).foregroundStyle(.secondary)
                .accessibilityLabel(open ? "收起聊天" : "聊天")
        }.padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
}

/// Four corner tendrils curl inward; left-hand paths are drawn before right-hand paths.
struct StateFlourish: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for (right, bottom) in [(false, false), (false, true), (true, false), (true, true)] {
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: rect.minX + (right ? 100 - x : x) * rect.width / 100,
                        y: rect.minY + (bottom ? 40 - y : y) * rect.height / 40)
            }
            path.move(to: pt(1, 2))
            path.addCurve(to: pt(48, 19), control1: pt(9, 0), control2: pt(19, 31))
            path.addCurve(to: pt(33, 12), control1: pt(59, 8), control2: pt(34, 2))
            path.addCurve(to: pt(43, 14), control1: pt(30, 22), control2: pt(48, 22))
            path.move(to: pt(4, 5))
            path.addCurve(to: pt(23, 8), control1: pt(15, -1), control2: pt(27, 0))
            path.addCurve(to: pt(15, 7), control1: pt(19, 16), control2: pt(10, 13))
            path.addCurve(to: pt(21, 7), control1: pt(13, 1), control2: pt(23, 2))
            path.move(to: pt(10, 11))
            path.addCurve(to: pt(9, 23), control1: pt(0, 9), control2: pt(1, 25))
            path.addCurve(to: pt(13, 16), control1: pt(17, 28), control2: pt(19, 15))
            path.addQuadCurve(to: pt(10, 21), control: pt(6, 16))
            path.move(to: pt(25, 17))
            path.addQuadCurve(to: pt(31, 25), control: pt(20, 27))
            path.addQuadCurve(to: pt(25, 17), control: pt(36, 19))
            path.move(to: pt(15, 11))
            path.addCurve(to: pt(28, 5), control1: pt(15, 0), control2: pt(32, 0))
            path.addCurve(to: pt(22, 6), control1: pt(29, 12), control2: pt(18, 12))
            path.addQuadCurve(to: pt(26, 5), control: pt(21, 1))
            path.move(to: pt(31, 19))
            path.addCurve(to: pt(40, 30), control1: pt(45, 15), control2: pt(49, 29))
            path.addCurve(to: pt(36, 25), control1: pt(31, 31), control2: pt(30, 20))
            path.addQuadCurve(to: pt(39, 27), control: pt(43, 22))
            path.move(to: pt(8, 23))
            path.addCurve(to: pt(20, 32), control1: pt(7, 33), control2: pt(25, 39))
            path.addQuadCurve(to: pt(17, 28), control: pt(13, 36))
            for (base, tip, bend) in [(pt(18, 8), pt(23, 1), pt(15, 1)), (pt(26, 17), pt(33, 13), pt(28, 11)), (pt(36, 20), pt(44, 24), pt(43, 17))] {
                path.move(to: base); path.addQuadCurve(to: tip, control: bend)
                path.addQuadCurve(to: base, control: CGPoint(x: (base.x + tip.x) / 2, y: (base.y + tip.y) / 2))
            }
        }
        return path
    }
}

struct StateOrnament: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        StateFlourish().trim(from: 0, to: active ? 1 : 0)
            .stroke(Color(red: 0.20, green: 0.48, blue: 0.30), style: StrokeStyle(lineWidth: 0.9, lineCap: .round, lineJoin: .round))
            .padding(3).opacity(0.36)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.65), value: active)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct AudioActionButton: View {
    let title: String
    let active: Bool
    var symbol: String? = nil
    var glyph: AudioGlyphKind? = nil
    var level: Float = 0
    let action: () -> Void
    @AppStorage(AppSkin.key) private var skin = "victorian"

    var body: some View {
        Button(action: action) {
            let label = HStack(spacing: 6) {
                if let glyph { AudioLevelIcon(kind: glyph, level: level, size: 17) }
                if let symbol { Image(systemName: symbol) }
                if !title.isEmpty { Text(LocalizedStringKey(title)) }
            }
            if skin == AppSkin.floatingLight { label }
            else {
                label.font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .foregroundStyle(active ? Color(red: 0.17, green: 0.40, blue: 0.25) : Color.primary)
                    .background { StateOrnament(active: active) }
                    .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(active ? Color(red: 0.20, green: 0.48, blue: 0.30).opacity(0.65) : Color.secondary.opacity(0.25)))
            }
        }.floatingLightButton(.plain, selected: active).accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct OrnamentalToggleStyle: ToggleStyle {
    @AppStorage(AppSkin.key) private var skin = "victorian"

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            if skin == AppSkin.floatingLight {
                HStack(spacing: 8) {
                    Image(systemName: configuration.isOn ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(configuration.isOn ? FloatingLight.accent : .secondary)
                        .accessibilityHidden(true)
                    configuration.label
                }
            } else {
                configuration.label.font(.system(size: 14)).padding(.horizontal, 12).padding(.vertical, 8)
                    .foregroundStyle(configuration.isOn ? Color(red: 0.17, green: 0.40, blue: 0.25) : Color.primary)
                    .background { StateOrnament(active: configuration.isOn) }
                    .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(configuration.isOn ? Color(red: 0.20, green: 0.48, blue: 0.30).opacity(0.65) : Color.secondary.opacity(0.25)))
            }
        }.floatingLightButton(.plain, selected: configuration.isOn).accessibilityValue(configuration.isOn ? "已开启" : "已关闭")
            .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

#if os(iOS)
struct SystemAudioRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView { AVRoutePickerView() }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
#endif

struct CastAccountSettings: View {
    @ObservedObject private var account = CastAccount.shared
    @State private var phone = ""
    @State private var password = ""
    @State private var role = ""
    @State private var otp = ""
    var body: some View {
        Section("投屏账号 · 与排课共用") {
            if account.loggedIn {
                Text("用户等级：" + account.membership)
                TextField("投屏昵称", text: $account.nickname)
                TextField("匹配码（6至36位数字）", text: $account.matchingCode)
                Text("开播前请保存昵称和匹配码。更改将在下次投屏生效。").font(.caption).foregroundStyle(.secondary)
                Button("保存用户信息") { Task { await account.update() } }.disabled(account.busy)
                Button("退出登录") { account.logout() }.disabled(account.busy)
            } else {
                TextField("手机号", text: $phone)
                SecureField("排课账号密码", text: $password)
                if !account.roles.isEmpty {
                    Picker("账号身份", selection: $role) {
                        Text("请选择").tag("")
                        ForEach(account.roles, id: \.self) { Text($0).tag($0) }
                    }
                }
                SecureField("管理账号动态口令（如需）", text: $otp)
                Button("登录") { Task { await account.login(phone:phone, password:password, role:role, otp:otp); if account.loggedIn { password = ""; otp = "" } } }.disabled(account.busy)
                Link("注册或管理排课账号", destination: URL(string:"https://zhibenwang.com/app/")!)
            }
            if !account.message.isEmpty { Text(account.message).font(.caption).foregroundStyle(.secondary) }
        }.task { await account.restore() }
    }
}
