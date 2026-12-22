import Foundation
import AVFoundation
import Combine
#if os(macOS)
import CoreAudio
import AudioToolbox
#endif

struct RoomAudioDevice: Identifiable { let id: String; let name: String }

final class RoomAudioSettings: ObservableObject {
    static let shared = RoomAudioSettings()
    @Published var inputs: [RoomAudioDevice] = []
    @Published var outputs: [RoomAudioDevice] = []
    @Published var microphoneEnabled = false
    @Published var testing = false
    @Published var error = ""
    @Published var inputLevel: Float = 0
    @Published var outputLevel: Float = 0
    @Published var receivesVoices = true {
        didSet {
            VoiceRoom.shared.setEnabled(receivesVoices); UserDefaults.standard.set(receivesVoices, forKey: "room.receiveVoices")
            #if os(macOS)
            // 【诊断·暂存·网页声音】记录接收语音总开关变更
            WebAudioTempDiag.shared.log("开关", "receivesVoices=\(receivesVoices)")
            #endif
            #if os(iOS)
            if Bundle.main.bundleURL.pathExtension != "appex" { BroadcastSettings.store.set(receivesVoices, forKey: "room.receiveVoices") }
            #endif
        }
    }
    private let lock = NSLock()
    private var uplink = false
    var sendsMicrophone: Bool { lock.lock(); defer { lock.unlock() }; return uplink }
    private var measuredInput: Float = 0, measuredOutput: Float = 0
    private var timer: Timer?
    let microphone = NativeAudioInput()
    private let captureQueue = DispatchQueue(label: "casting.room.microphone")
    private var capture: AVCaptureSession?
    private var senderMicrophones = Set<String>()
    func requestSenderMicrophone(_ id: String, enabled: Bool) {
        guard senderMicrophones.contains(id) != enabled else { return }
        if enabled { senderMicrophones.insert(id) } else { senderMicrophones.remove(id) }; updateCapture()
    }
    private var captureGeneration = UUID()
    private var captureDelegate: MicrophoneSamples?
    var inputID: String { UserDefaults.standard.string(forKey: "room.inputDevice") ?? "" }
    #if os(macOS)
    // 输出路由仅在当前运行会话内覆盖，每次启动默认跟随系统输出，避免跨次启动锁死在旧外接显示器
    private static let outputLock = NSLock()
    private static var sessionOutputUID = ""
    fileprivate static var currentOutputUID: String {
        outputLock.lock(); defer { outputLock.unlock() }; return sessionOutputUID
    }
    @Published private(set) var selectedOutputUID = ""
    private var macDefaultOutputListener: AudioObjectPropertyListenerBlock?
    private var macDevicesListener: AudioObjectPropertyListenerBlock?
    var outputID: String { Self.currentOutputUID }
    #else
    var outputID: String { UserDefaults.standard.string(forKey: "room.outputDevice") ?? "" }
    #endif
    private init() {
        #if os(macOS)
        UserDefaults.standard.removeObject(forKey: "room.outputDevice")
        #endif
        microphone.configure(page: false, microphone: true)
        if UserDefaults.standard.object(forKey: "room.receiveVoices") != nil { receivesVoices = UserDefaults.standard.bool(forKey: "room.receiveVoices") }
        VoiceRoom.shared.setEnabled(receivesVoices)
        #if os(macOS)
        _ = WebAudioTempDiag.shared
        installMacOutputRouteMonitors()
        #endif
    }
    func measure(_ level: Float, input: Bool) {
        lock.lock(); if input { measuredInput = max(measuredInput, level) } else { measuredOutput = max(measuredOutput, level) }; lock.unlock()
    }
    func beginMetering() {
        refreshDevices()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); let input = self.measuredInput, output = self.measuredOutput
            self.measuredInput = 0; self.measuredOutput = 0; self.lock.unlock()
            self.inputLevel = min(1, max(input, self.inputLevel * 0.7)); self.outputLevel = min(1, max(output, self.outputLevel * 0.7))
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }
    func refreshDevices() {
        #if os(macOS)
        inputs = Self.macInputs().map { RoomAudioDevice(id: $0.uniqueID, name: $0.localizedName) }
        outputs = Self.macOutputs()
        #else
        inputs = (AVAudioSession.sharedInstance().availableInputs ?? []).map { RoomAudioDevice(id: $0.uid, name: $0.portName) }
        outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map { RoomAudioDevice(id: $0.uid, name: $0.portName) }
        #endif
    }
    func selectInput(_ id: String) {
        UserDefaults.standard.set(id, forKey: "room.inputDevice")
        #if os(iOS)
        BroadcastSettings.store.set(id, forKey: "room.inputDevice")
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setPreferredInput(id.isEmpty ? nil : session.availableInputs?.first { $0.uid == id })
        } catch { self.error = "iPad麦克风路由由系统控制，当前设备选择未生效" }
        #endif
        NotificationCenter.default.post(name: .roomAudioDevicesChanged, object: nil)
        if microphoneEnabled || testing || !senderMicrophones.isEmpty { updateCapture() }
    }
    func selectOutput(_ id: String) {
        #if os(macOS)
        Self.setCurrentOutputUID(id)
        selectedOutputUID = id
        rebindOrRecoverHostEngine(reason: "selectOutput:\(id.isEmpty ? "<系统默认>" : id)")
        #else
        UserDefaults.standard.set(id, forKey: "room.outputDevice")
        if let hostEngine { do { try Self.applyOutput(hostEngine) } catch { self.error = "切换共用语音输出失败，请选择系统默认" } }
        #endif
        NotificationCenter.default.post(name: .roomAudioDevicesChanged, object: nil)
    }
    func setReceiverMicrophone(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: "receiver.microphoneIntent"); setMicrophone(value)
    }
    func restoreReceiverMicrophone() {
        if UserDefaults.standard.bool(forKey: "receiver.microphoneIntent") { setMicrophone(true) }
    }
    func setMicrophone(_ value: Bool) { lock.lock(); uplink = value; lock.unlock(); microphoneEnabled = value; updateCapture() }
    func setTesting(_ value: Bool) { testing = value; updateCapture() }
    private func isCurrentCapture(_ value: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return captureGeneration == value }
    private func captureFailed(_ message: String) {
        lock.lock(); uplink = false; lock.unlock(); microphoneEnabled = false; testing = false; senderMicrophones.removeAll(); error = message; updateCapture()
    }
    func updateCapture() {
        let generation = UUID(); lock.lock(); captureGeneration = generation; lock.unlock()
        let needed = microphoneEnabled || testing || !senderMicrophones.isEmpty
        guard needed else {
            captureQueue.async { [weak self] in self?.capture?.stopRunning(); self?.capture = nil; self?.captureDelegate = nil }
            inputLevel = 0; return
        }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { allowed in
                DispatchQueue.main.async { if allowed, self.isCurrentCapture(generation) { self.updateCapture() } else if self.isCurrentCapture(generation) { self.captureFailed("未获得麦克风权限") } }
            }; return
        }
        guard status == .authorized else { captureFailed("请在系统设置允许麦克风访问"); return }
        let inputID = self.inputID
        captureQueue.async { [weak self] in
            guard let self, self.isCurrentCapture(generation) else { return }
            self.capture?.stopRunning(); self.capture = nil
            do {
                #if os(iOS)
                let audio = AVAudioSession.sharedInstance()
                try audio.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
                try audio.setActive(true)
                try audio.setPreferredInput(inputID.isEmpty ? nil : audio.availableInputs?.first { $0.uid == inputID })
                let device = AVCaptureDevice.default(for: .audio)
                #else
                let device = inputID.isEmpty ? AVCaptureDevice.default(for: .audio) : Self.macInputs().first { $0.uniqueID == inputID }
                #endif
                guard let device else { throw NSError(domain: "RoomAudio", code: 1) }
                let session = AVCaptureSession()
                #if os(iOS)
                session.automaticallyConfiguresApplicationAudioSession = false
                #endif
                let input = try AVCaptureDeviceInput(device: device)
                let output = AVCaptureAudioDataOutput(), delegate = MicrophoneSamples(input: self.microphone)
                guard session.canAddInput(input), session.canAddOutput(output) else { throw NSError(domain: "RoomAudio", code: 2) }
                session.addInput(input); session.addOutput(output)
                output.setSampleBufferDelegate(delegate, queue: self.captureQueue)
                self.captureDelegate = delegate; self.capture = session; session.startRunning()
                guard session.isRunning else { throw NSError(domain: "RoomMicrophoneStart", code: 1) }
                DispatchQueue.main.async { self.error = ""; self.refreshDevices() }
            } catch { DispatchQueue.main.async { if self.isCurrentCapture(generation) { self.captureFailed("麦克风设备启动失败，请刷新设备或选择系统默认") } } }
        }
    }
    func prepareBroadcastPreferences() {
        #if os(iOS)
        BroadcastSettings.store.set(UserDefaults.standard.string(forKey: "room.nickname") ?? "", forKey: "room.nickname")
        BroadcastSettings.store.set(receivesVoices, forKey: "room.receiveVoices")
        BroadcastSettings.store.set(inputID, forKey: "room.inputDevice")
        #endif
    }
    #if os(iOS)
    private var appliedBroadcastInput: String?
    func applyBroadcastInput() {
        guard Bundle.main.bundleURL.pathExtension == "appex" else { return }
        let id = BroadcastSettings.store.string(forKey: "room.inputDevice") ?? ""
        guard id != appliedBroadcastInput else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            if !id.isEmpty, session.availableInputs?.contains(where: { $0.uid == id }) != true { return }
            try session.setPreferredInput(id.isEmpty ? nil : session.availableInputs?.first { $0.uid == id }); appliedBroadcastInput = id
        } catch { appliedBroadcastInput = id; BroadcastSettings.store.set("广播麦克风路由未能切换，请使用系统音频路由", forKey: "room.audioError") }
    }
    #endif
    private var hostPlaybackUsers = Set<String>()
    private var hostEngine: AVAudioEngine?
    private var hostNode: AVAudioSourceNode?
    #if os(macOS)
    // 【诊断·暂存·网页声音】共用语音输出引擎渲染计数与状态快照（仅轻量数值，无音频线程 I/O）
    private let diagHostLock = NSLock()
    private var diagHostMixCalls = 0
    private var diagHostMixNonZero = 0
    private var diagHostMixPeak: Float = 0
    private var diagLastHostError = ""
    private var diagEngineConfigObserver: NSObjectProtocol?

    func consumeHostDiagSnapshot() -> String {
        diagHostLock.lock()
        let calls = diagHostMixCalls, nonZero = diagHostMixNonZero, peak = diagHostMixPeak, lastErr = diagLastHostError
        diagHostMixCalls = 0; diagHostMixNonZero = 0; diagHostMixPeak = 0
        diagHostLock.unlock()
        let exists = hostEngine != nil
        let running = hostEngine?.isRunning ?? false
        let route = Self.diagHostOutputSummary(hostEngine)
        return "hostExists=\(exists) hostRunning=\(running) users=\(hostPlaybackUsers.count) hostMixΔ=\(calls) hostNonZeroΔ=\(nonZero) hostOutPeak=\(String(format: "%.4f", peak)) \(route)\(lastErr.isEmpty ? "" : " lastHostErr=\(lastErr)")"
    }

    fileprivate static func diagDefaultOutputDevice() -> (id: AudioDeviceID, uid: String, name: String) {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id: AudioDeviceID = 0, size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr, id != 0 else {
            return (0, "none", "none")
        }
        return (id, deviceUID(id), property(id, selector: kAudioObjectPropertyName))
    }

    fileprivate static func diagHostOutputSummary(_ engine: AVAudioEngine?) -> String {
        let prefUID = currentOutputUID
        let outputs = macOutputs()
        let prefMatch = prefUID.isEmpty ? "<系统默认>" : (outputs.first(where: { $0.id == prefUID })?.name ?? "<未在线>")
        let sysDef = diagDefaultOutputDevice()
        var unitID: AudioDeviceID = 0
        var unitSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var unitSummary = "none"
        var matchesSysDefault = false
        if let engine, let unit = engine.outputNode.audioUnit,
           AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &unitID, &unitSize) == noErr, unitID != 0 {
            let uUID = deviceUID(unitID)
            let uName = property(unitID, selector: kAudioObjectPropertyName)
            unitSummary = "\(unitID):\(uName)(\(uUID))"
            matchesSysDefault = (unitID == sysDef.id)
        }
        return "prefOut=\(prefUID.isEmpty ? "<空>" : prefUID)[\(prefMatch)] unitDev=\(unitSummary) sysDef=\(sysDef.id):\(sysDef.name)(\(sysDef.uid)) unitMatchesSysDef=\(matchesSysDefault)"
    }

    fileprivate static func diagAllOutputsSummary() -> String {
        let list = macOutputIDs().map { "\($0):\(property($0, selector: kAudioObjectPropertyName))(\(deviceUID($0)))" }
        return list.isEmpty ? "none" : list.joined(separator: " | ")
    }

    private static func setCurrentOutputUID(_ value: String) {
        outputLock.lock(); sessionOutputUID = value; outputLock.unlock()
    }

    private static func resetCurrentOutputToSystemDefault(reason: String) {
        outputLock.lock()
        let old = sessionOutputUID
        sessionOutputUID = ""
        outputLock.unlock()
        guard !old.isEmpty else { return }
        WebAudioTempDiag.shared.log("路由自愈", "输出设备自动回退系统默认 old=\(old) reason=\(reason)")
        DispatchQueue.main.async {
            if shared.selectedOutputUID != "" { shared.selectedOutputUID = "" }
        }
    }

    private func installMacOutputRouteMonitors() {
        var defAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                // 系统默认输出切换（如佩戴/摘下 AirPods）时自动跟随新默认输出
                if !Self.currentOutputUID.isEmpty {
                    Self.resetCurrentOutputToSystemDefault(reason: "systemDefaultChanged")
                }
                self.refreshDevices()
                self.rebindOrRecoverHostEngine(reason: "systemDefaultChanged")
                NotificationCenter.default.post(name: .roomAudioDevicesChanged, object: nil)
            }
        }
        macDefaultOutputListener = defBlock
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, .main, defBlock)

        var listAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let listBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshDevices()
                let chosen = Self.currentOutputUID
                if !chosen.isEmpty, !self.outputs.contains(where: { $0.id == chosen }) {
                    Self.resetCurrentOutputToSystemDefault(reason: "deviceDisconnected")
                }
                self.rebindOrRecoverHostEngine(reason: "hardwareDevicesChanged")
                NotificationCenter.default.post(name: .roomAudioDevicesChanged, object: nil)
            }
        }
        macDevicesListener = listBlock
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &listAddr, .main, listBlock)
    }

    private func rebindOrRecoverHostEngine(reason: String) {
        guard !hostPlaybackUsers.isEmpty else {
            WebAudioTempDiag.shared.log("路由切换", "reason=\(reason) hostEngine=nil(无在线语音成员)")
            return
        }
        if let engine = hostEngine {
            do {
                try Self.applyOutput(engine)
                if !engine.isRunning { try engine.start() }
                self.error = ""
                diagHostLock.lock(); diagLastHostError = ""; diagHostLock.unlock()
                WebAudioTempDiag.shared.log("路由切换", "reason=\(reason) OK running=\(engine.isRunning) \(Self.diagHostOutputSummary(engine))")
                return
            } catch {
                WebAudioTempDiag.shared.log("播放引擎异常", "reason=\(reason) 原引擎重绑失败将重建 err=\(error)")
                if let obs = diagEngineConfigObserver { NotificationCenter.default.removeObserver(obs); diagEngineConfigObserver = nil }
                engine.stop(); hostEngine = nil; hostNode = nil
            }
        }
        buildAndStartHostEngine(trigger: "rebuild:\(reason)")
    }
    #endif
    func startHostPlayback(_ peer: String) {
        hostPlaybackUsers.insert(peer)
        if let existing = hostEngine {
            #if os(macOS)
            if !existing.isRunning {
                rebindOrRecoverHostEngine(reason: "startHostPlaybackFoundStopped:\(peer.prefix(8))")
            } else {
                WebAudioTempDiag.shared.log("播放引擎", "startHostPlayback复用 peer=\(peer.prefix(8)) users=\(hostPlaybackUsers.count) running=\(existing.isRunning) \(Self.diagHostOutputSummary(existing))")
            }
            #endif
            return
        }
        buildAndStartHostEngine(trigger: "peer:\(peer.prefix(8))")
    }
    private func buildAndStartHostEngine(trigger: String) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1) else { return }
        #if os(iOS)
        do { try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP]); try AVAudioSession.sharedInstance().setActive(true) }
        catch { self.error = "共用语音播放路由不可用"; return }
        #endif
        let engine = AVAudioEngine()
        let node = AVAudioSourceNode(format: format) { _, _, frames, output in
            let samples = VoiceRoom.shared.mix(excluding: "room-owner-speaker", frames: Int(frames))
            var peak: Float = 0
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                guard let target = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for index in 0..<Int(frames) { let value = index < samples.count ? Float(samples[index]) / 32768 : 0; target[index] = value; peak = max(peak, abs(value)) }
            }
            RoomAudioSettings.shared.measure(peak, input: false)
            #if os(macOS)
            let owner = RoomAudioSettings.shared
            owner.diagHostLock.lock()
            owner.diagHostMixCalls += 1
            if peak > 0.0001 { owner.diagHostMixNonZero += 1 }
            owner.diagHostMixPeak = max(owner.diagHostMixPeak, peak)
            owner.diagHostLock.unlock()
            #endif
            return noErr
        }
        engine.attach(node); engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try Self.applyOutput(engine); try engine.start(); hostNode = node; hostEngine = engine; self.error = ""
            #if os(macOS)
            diagHostLock.lock(); diagLastHostError = ""; diagHostLock.unlock()
            if let old = diagEngineConfigObserver { NotificationCenter.default.removeObserver(old) }
            diagEngineConfigObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self, weak engine] _ in
                guard let self else { return }
                WebAudioTempDiag.shared.log("播放引擎异常", "收到AVAudioEngineConfigurationChange running=\(engine?.isRunning ?? false) \(Self.diagHostOutputSummary(engine))")
                if !self.hostPlaybackUsers.isEmpty, engine?.isRunning != true {
                    self.rebindOrRecoverHostEngine(reason: "AVAudioEngineConfigurationChange")
                }
            }
            WebAudioTempDiag.shared.log("播放引擎", "startHostPlayback新建成功 trigger=\(trigger) running=\(engine.isRunning) \(Self.diagHostOutputSummary(engine))")
            #endif
        }
        catch {
            self.error = "共用语音播放失败，请检查声音输出设备"
            #if os(macOS)
            diagHostLock.lock(); diagLastHostError = "\(error)"; diagHostLock.unlock()
            WebAudioTempDiag.shared.log("播放引擎异常", "startHostPlayback失败 trigger=\(trigger) err=\(error) \(Self.diagHostOutputSummary(engine))")
            #endif
        }
    }
    func stopHostPlayback(_ peer: String) {
        hostPlaybackUsers.remove(peer)
        if hostPlaybackUsers.isEmpty {
            #if os(macOS)
            if let obs = diagEngineConfigObserver { NotificationCenter.default.removeObserver(obs); diagEngineConfigObserver = nil }
            WebAudioTempDiag.shared.log("播放引擎", "stopHostPlayback关闭引擎 lastPeer=\(peer.prefix(8))")
            #endif
            hostEngine?.stop(); hostEngine = nil; hostNode = nil; VoiceRoom.shared.remove("room-owner-speaker")
        } else {
            #if os(macOS)
            WebAudioTempDiag.shared.log("播放引擎", "stopHostPlayback移除成员 peer=\(peer.prefix(8)) remainUsers=\(hostPlaybackUsers.count) running=\(hostEngine?.isRunning ?? false)")
            #endif
        }
    }
    private var testEngine: AVAudioEngine?
    private var testNode: AVAudioPlayerNode?
    func testSpeaker() {
        let engine = AVAudioEngine(), node = AVAudioPlayerNode()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 12000), let samples = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = 12000
        for n in 0..<12000 { samples[n] = sin(Float(n) * 2 * .pi * 440 / 48000) * 0.08 * min(1, Float(n) / 480) * min(1, Float(12000 - n) / 480) }
        engine.attach(node); engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try Self.applyOutput(engine); try engine.start(); testEngine = engine; testNode = node
            node.scheduleBuffer(buffer, completionHandler: nil); node.play(); measure(0.4, input: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self, weak engine] in if self?.testEngine === engine { self?.testNode?.stop(); self?.testEngine?.stop(); self?.testNode = nil; self?.testEngine = nil } }
        } catch { self.error = "声音设备测试失败，请选择系统默认输出" }
    }
    static func applyOutput(_ engine: AVAudioEngine) throws {
        #if os(macOS)
        let uid = currentOutputUID
        let defaultID = diagDefaultOutputDevice().id
        let defaultDevice: AudioDeviceID? = defaultID != 0 ? defaultID : nil
        let targetDevice: AudioDeviceID?
        if uid.isEmpty {
            targetDevice = defaultDevice
        } else if let matched = macOutputIDs().first(where: { deviceUID($0) == uid }) {
            targetDevice = matched
        } else {
            resetCurrentOutputToSystemDefault(reason: "applyOutputOffline:\(uid)")
            targetDevice = defaultDevice
        }
        guard let device = targetDevice, let unit = engine.outputNode.audioUnit else { throw NSError(domain: "RoomAudioOutput", code: 1) }
        var id = device
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout.size(ofValue: id)))
        if status != noErr, let fallback = defaultDevice, fallback != device {
            resetCurrentOutputToSystemDefault(reason: "applyOutputSetErr:\(status)")
            var fb = fallback
            let fbStatus = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &fb, UInt32(MemoryLayout.size(ofValue: fb)))
            guard fbStatus == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(fbStatus)) }
            return
        }
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        #endif
    }
    #if os(macOS)
    private static func macInputs() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
    }

    private static func property(_ device: AudioDeviceID, selector: AudioObjectPropertySelector) -> String {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return "" }
        return value.map { $0.takeRetainedValue() as String } ?? ""
    }
    private static func deviceUID(_ device: AudioDeviceID) -> String { property(device, selector: kAudioDevicePropertyDeviceUID) }
    private static func macOutputIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { return [] }
        return devices.filter { device in
            var stream = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var bytes: UInt32 = 0
            return AudioObjectGetPropertyDataSize(device, &stream, 0, nil, &bytes) == noErr && bytes > 0
        }
    }
    private static func macOutputs() -> [RoomAudioDevice] { macOutputIDs().map { RoomAudioDevice(id: deviceUID($0), name: property($0, selector: kAudioObjectPropertyName)) }.filter { !$0.id.isEmpty } }
    #endif
}

private final class MicrophoneSamples: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let input: NativeAudioInput
    init(input: NativeAudioInput) { self.input = input }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) { input.append(sampleBuffer, microphone: true) }
}
extension Notification.Name { static let roomAudioDevicesChanged = Notification.Name("touping.roomAudioDevicesChanged") }

#if os(macOS)
// 【诊断·暂存·网页声音】写入 诊断.md（启动清旧记录，单文件 64 KiB 上限，仅只读观测不改业务逻辑）
final class WebAudioTempDiag: @unchecked Sendable {
    static let shared = WebAudioTempDiag()
    private let queue = DispatchQueue(label: "touping.diag.webaudio", qos: .utility)
    private let fileURL: URL
    private let headerText: String
    private let maxBytes = 64 * 1024
    private let keepBytes = 32 * 1024
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        return f
    }()
    private var defaultOutListener: AudioObjectPropertyListenerBlock?
    private var devicesListener: AudioObjectPropertyListenerBlock?

    var path: String { fileURL.path }

    private init() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let bundleName = Bundle.main.bundleIdentifier ?? "Han.lizhiben-touping"
        let dir = base.appendingPathComponent(bundleName, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("诊断.md")

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        let ud = UserDefaults.standard
        let prefOut = RoomAudioSettings.currentOutputUID
        let prefIn = ud.string(forKey: "room.inputDevice") ?? ""
        let recvVoices = ud.object(forKey: "room.receiveVoices") as? Bool ?? true
        let pageAudio = ud.object(forKey: "sender.pageAudio") as? Bool ?? true
        let sendMic = ud.object(forKey: "sender.microphone") as? Bool ?? true
        let sysDef = RoomAudioSettings.diagDefaultOutputDevice()
        let allOut = RoomAudioSettings.diagAllOutputsSummary()
        let startTS = formatter.string(from: Date())

        headerText = """
        # 【诊断·暂存·网页声音】Mac 音频全链路诊断记录
        - 启动时间：\(startTS)
        - 版本：\(version)（\(build)）
        - 偏好设置：room.outputDevice=\(prefOut.isEmpty ? "<系统默认>" : prefOut) | room.inputDevice=\(prefIn.isEmpty ? "<系统默认>" : prefIn) | receivesVoices=\(recvVoices) | sender.pageAudio=\(pageAudio) | sender.microphone=\(sendMic)
        - 启动时系统默认输出：\(sysDef.id):\(sysDef.name)(\(sysDef.uid))
        - 启动时在线输出设备：\(allOut)

        ---

        """
        try? Data(headerText.utf8).write(to: fileURL, options: .atomic)
        installCoreAudioObservers()
    }

    private func installCoreAudioObservers() {
        var defAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let sysDef = RoomAudioSettings.diagDefaultOutputDevice()
            self.log("系统音频事件", "系统默认输出设备变更 -> \(sysDef.id):\(sysDef.name)(\(sysDef.uid))")
        }
        defaultOutListener = defBlock
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, queue, defBlock)

        var listAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let listBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let allOut = RoomAudioSettings.diagAllOutputsSummary()
            let sysDef = RoomAudioSettings.diagDefaultOutputDevice()
            self.log("系统音频事件", "音频硬件列表插拔变更 sysDef=\(sysDef.id):\(sysDef.name)(\(sysDef.uid)) outputs=[\(allOut)]")
        }
        devicesListener = listBlock
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &listAddr, queue, listBlock)
    }

    func log(_ category: String, _ detail: String) {
        queue.async { [weak self] in
            guard let self else { return }
            let ts = self.formatter.string(from: Date())
            let line = "- `\(ts)` 【诊断·暂存·网页声音】[\(category)] \(detail)\n"
            guard let data = line.data(using: .utf8) else { return }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: self.fileURL.path),
               let size = attrs[.size] as? Int, size + data.count > self.maxBytes,
               let existing = try? Data(contentsOf: self.fileURL), existing.count > self.keepBytes {
                let tail = existing.suffix(self.keepBytes)
                let body = tail.firstIndex(of: 0x0A).map { Data(tail[tail.index(after: $0)...]) } ?? Data(tail)
                var rebuilt = Data(self.headerText.utf8)
                rebuilt.append(Data("- `[截断提示]` 旧记录已按 64 KiB 上限滚动裁剪\n".utf8))
                rebuilt.append(body)
                rebuilt.append(data)
                try? rebuilt.write(to: self.fileURL, options: .atomic)
                return
            }
            if let fh = try? FileHandle(forWritingTo: self.fileURL) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                var initData = Data(self.headerText.utf8)
                initData.append(data)
                try? initData.write(to: self.fileURL, options: .atomic)
            }
        }
    }
}
#endif
