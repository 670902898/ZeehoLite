import Darwin
import Foundation
import Network
import CryptoKit
import UIKit

/// Public native facade for the new CarWithin virtual accessory and media receiver.
/// All protocol state is serialized on a private queue; UI callbacks run on main.
final class CarPlaySessionController {
    enum Phase: String { case idle = "Idle", starting = "Starting", connected = "Connected", streaming = "Streaming", stopping = "Stopping", failed = "Failed" }
    static let shared = CarPlaySessionController()
    let previewView = H264Surface(frame: .zero)
    var onState: ((Phase, String) -> Void)?
    var onLog: ((String) -> Void)?
    var onPreviewState: ((Bool) -> Void)?
    var onInstrumentVideo: ((Data, VideoCodec, Bool) -> Void)?
    var onDashboardState: ((Bool, String) -> Void)?
    private let queue = DispatchQueue(label: "io.github.Tam.zeehocoui.carplay")
    private let keepAlive = BackgroundKeepAlive()
    private var touchSlots = TouchSlots(count: CarPlayInfo.touchContacts)
    private var dashboardCastEnabled = true
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var probe: SameDeviceProbe?
    private let generationLock = NSLock()
    private var generation = UUID()
    private var sessions: [UUID: Session] = [:]
    private func currentGeneration() -> UUID {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation
    }
    private func isCurrent(_ run: UUID) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation == run
    }
    private func advanceGeneration() -> UUID {
        generationLock.lock()
        defer { generationLock.unlock() }
        generation = UUID()
        return generation
    }
    private var config: ReceiverConfiguration?
    private var identity: AccessoryIdentity?
    private var airPlayCredentials: AirPlayCredentials?
    private var previewReady = false
    private(set) var currentPhase: Phase = .idle
    private(set) var currentStatusDetail: String = "还没开始"
    var isRunning: Bool {
        currentPhase == .starting || currentPhase == .connected || currentPhase == .streaming
    }
    private init() {
        previewView.onLog = { [weak self] in self?.log($0) }
        previewView.onDisplayState = { [weak self] ready in
            guard let self else { return }
            let run = self.currentGeneration()
            self.queue.async { [weak self] in
                guard let self, self.isCurrent(run), !self.sessions.isEmpty else { return }
                self.previewReady = ready
                if ready { self.setPhase(.streaming, "CarPlay 预览已就绪", generation: run) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isCurrent(run) else { return }
                    self.onPreviewState?(ready)
                    if ready { self.probe?.didReceiveVideo() }
                }
            }
        }
        previewView.onTouches = { [weak self] points in
            self?.sendLocalTouches(points)
        }
        previewView.onKeyframeNeeded = { [weak self] reason in
            guard let self else { return }
            self.log(reason)
            self.queue.async { [weak self] in
                guard let self, !self.sessions.isEmpty else { return }
                let requested = self.sessions.values.contains { $0.media?.requestKeyFrame() == true }
                self.log(requested ? "已请求 CarPlay 发送关键帧" : "关键帧请求等待事件通道")
            }
        }
    }

    @discardableResult
    func start(options: [String: String]) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        previewView.reset()
        onPreviewState?(false)
        queue.sync { stopOnQueue(emitIdle: false) }
        // Consume any staged identity before address validation so a failed start cannot leave private key files behind.
        guard let identity = (try? AccessoryIdentityStore.load()) ?? (try? AccessoryIdentityStore.loadFromBundle()) ?? (try? AccessoryIdentityStore.importFromDocuments()) else { keepAlive.stop(); fail("MFi 配件证书缺失，请检查打包资源"); return false }
        // 允许在未连 Wi-Fi 时回退 127.0.0.1 启动本机 CarPlay 预览与触控，不再强拦 Wi-Fi IP
        let address = options["address"] ?? ReceiverConfiguration.wifiIPv4Address() ?? "127.0.0.1"
        let codec: VideoCodec = options["codec"] == "h265" ? .h265 : .h264
        let ssid = options["ssid"] ?? ""
        let password = options["password"] ?? ((try? WiFiCredentials.password(for: ssid)) ?? "")
        let castToDashboard = options["castToDashboard"] != "false"
        dashboardCastEnabled = castToDashboard
        let width = Int(options["width"] ?? "1024") ?? 1024
        let height = Int(options["height"] ?? "600") ?? 600
        let widthPhysicalMM = Int(options["widthPhysicalMM"] ?? "250") ?? 250
        let dashWidth = Int(options["dashboardWidth"] ?? "1024") ?? 1024
        let dashHeight = Int(options["dashboardHeight"] ?? "600") ?? 600
        let cfgName = options["name"] ?? "Zeeho CarPlay"
        let cfgPort = UInt16(options["port"] ?? "7000") ?? 7000
        let cfgFps = max(30, Int(options["fps"] ?? "30") ?? 30)
        let cfgChannel = UInt8(options["channel"] ?? "36") ?? 36
        let cfgDeviceID = options["deviceID"] ?? ReceiverConfiguration.persistentDeviceID()
        let config = ReceiverConfiguration(
            name: cfgName,
            address: address,
            ssid: ssid,
            password: password,
            port: cfgPort,
            width: width,
            height: height,
            maxFPS: cfgFps,
            videoCodec: codec,
            wifiChannel: cfgChannel,
            audioEnabled: options["audio"] != "false",
            browserAudio: false,
            externalMapEnabled: false,
            usesLocalIOS16Compatibility: ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 17,
            widthPhysicalMM: widthPhysicalMM,
            rightHandDrive: false,
            viewArea: .full,
            deviceID: cfgDeviceID
        )
        // 启动 CarPlay 前始终释放离屏导航推流，避免后台音频会话与 PXC 端口竞争
        if NativeScreenCastDelegate.shared.isNavigationCastRunning() {
            _ = NativeScreenCastDelegate.shared.stopNavigationCast()
        }
        keepAlive.onLog = { [weak self] in self?.log($0) }
        _ = keepAlive.start()
        if castToDashboard {
            let targetIP = options["targetIP"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            ZeehoCarPlayInstrumentBridge.shared.start(
                width: dashWidth,
                height: dashHeight,
                targetIPOverride: (targetIP?.isEmpty == false) ? targetIP : nil,
                onLog: { [weak self] msg in self?.log(msg) },
                onConnectionState: { [weak self] linked, detail in
                    DispatchQueue.main.async {
                        self?.onDashboardState?(linked, detail)
                    }
                },
                onKeyframeRequested: { [weak self] in
                    self?.requestKeyFrame()
                },
                onControl: { [weak self] control in
                    self?.press(control)
                }
            )
            if codec == .h265 {
                log("提示：极核仪表硬件解码仅支持 H.264，建议将编码切回 H.264 以便仪表同步显示")
            }
        } else {
            ZeehoCarPlayInstrumentBridge.shared.stop()
            onDashboardState?(false, "仅本机预览（未开启极核仪表投屏）")
        }
        log("准备启动 CarPlay：IP=\(address)，SSID=\(ssid.isEmpty ? "空" : ssid)，仪表投屏=\(castToDashboard ? "开" : "仅本机预览")，FPS=\(cfgFps)")
        queue.async { [weak self] in self?.begin(configuration: config, identity: identity) }
        return true
    }

    private func begin(configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        self.config = configuration
        self.identity = identity
        let run = advanceGeneration()
        do { airPlayCredentials = try AirPlayCredentials() }
        catch { fail("AirPlay 身份创建失败：\(error.localizedDescription)", generation: run); return }
        setPhase(.starting, "正在启动本机 CarPlay 配件（\(configuration.maxFPS) FPS）", generation: run)
        let probe = SameDeviceProbe()
        probe.onLog = { [weak self] in self?.log($0) }
        probe.onStage = { [weak self] message in
            self?.queue.async { [weak self] in
                guard let self, self.isCurrent(run) else { return }
                self.setPhase(.connected, message, generation: run)
            }
        }
        probe.onSelfProbe = { [weak self] done in
            self?.probeLoopback(generation: run, completion: done)
        }
        probe.onFinished = { [weak self] message in self?.fail(message, generation: run) }
        self.probe = probe
        startListener(configuration: configuration, identity: identity, generation: run) { [weak self, weak probe] livePort in
            guard let self, let probe, self.isCurrent(run) else { return }
            var live = configuration
            live.port = livePort
            DispatchQueue.main.async { [weak self, weak probe] in
                guard let self, let probe, self.isCurrent(run) else { return }
                probe.start(configuration: live, identity: identity, expectsLocalControl: true)
            }
            self.queue.asyncAfter(deadline: .now() + 90) { [weak self] in
                guard let self, self.isCurrent(run), !self.previewReady else { return }
                self.fail("CarPlay 90 秒内视频预览未就绪", generation: run)
            }
        }
    }

    @discardableResult
    func stop() -> Bool {
        let stoppedGeneration = advanceGeneration()
        DispatchQueue.main.async { [weak self] in self?.keepAlive.stop() }
        if Thread.isMainThread {
            onState?(.stopping, "正在停止 CarPlay")
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(stoppedGeneration) else { return }
                self.onState?(.stopping, "正在停止 CarPlay")
            }
        }
        queue.async { [weak self] in
            guard let self, self.isCurrent(stoppedGeneration) else { return }
            _ = self.stopOnQueue(generation: stoppedGeneration)
        }
        return true
    }

    func openPreview() -> UIView { previewView }

    /// 创建独立的未压缩帧 CarPlay 预览/触控视图（卡片和全屏各自创建，互不抢夺层级，彻底杜绝进退全屏卡死）
    func makeIndependentPreviewView() -> UIView {
        let view = CarPlayPixelPreviewView(frame: .zero)
        view.onTouches = { [weak self] points in
            self?.sendLocalTouches(points)
        }
        return view
    }

    @discardableResult
    func action(_ action: String) -> Bool {
        switch action {
        case "stop": return stop()
        case "keyframe": requestKeyFrame(); return true
        default:
            if let control = CarPlayControl(rawValue: action) {
                press(control)
                return true
            }
            return false
        }
    }

    /// 发送 CarPlay HID 控制键（车把物理按键与界面快捷按钮均走此通道）
    func press(_ control: CarPlayControl) {
        queue.async { [weak self] in
            guard let self, let media = self.sessions.values.first(where: { $0.media?.hasEventChannel == true })?.media else {
                self?.log("CarPlay 事件通道未就绪，暂无法执行「\(control.title)」")
                return
            }
            let knobUp = CarPlayInfo.knobReport()
            switch control {
            case .home:
                media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(home: true), release: knobUp)
            case .back:
                media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(back: true), release: knobUp)
            case .select:
                media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(select: true), release: knobUp)
            case .knobPrevious:
                media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: -1), release: knobUp)
            case .knobNext:
                media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: 1), release: knobUp)
            case .previous:
                media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
            case .playPause:
                media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
            case .next:
                media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
            case .siri:
                media.requestSiri()
            case .hookSwitch:
                media.pressHID(CarPlayInfo.HID.telephony, Data([CarPlayInfo.TelephonyKey.hookSwitch.rawValue]), release: Data([0]))
            }
        }
    }

    /// 将 H264Surface 本机多点触控/滑动坐标映射为 CarPlay HID 触控报告（0…width, 0…height）
    private func sendLocalTouches(_ points: [TouchPoint]) {
        queue.async { [weak self] in
            guard let self else { return }
            let width = max(1, self.config?.width ?? 1024)
            let height = max(1, self.config?.height ?? 600)
            let slots = self.touchSlots.update(source: "local", points: points)
            guard !slots.isEmpty,
                  let media = self.sessions.values.first(where: { $0.media?.hasEventChannel == true })?.media else { return }
            let contacts: [CarPlayInfo.TouchContact] = slots.map { item in
                let px = UInt16(min(max(Int((item.x * Double(width)).rounded()), 0), width))
                let py = UInt16(min(max(Int((item.y * Double(height)).rounded()), 0), height))
                return CarPlayInfo.TouchContact(slot: item.slot, x: px, y: py, down: item.down)
            }
            media.touch(contacts)
        }
    }

    func updateHandlebarKeyMap(_ keyMap: ZeehoHandlebarKeyMap) {
        keyMap.save()
        ZeehoCarPlayInstrumentBridge.shared.updateKeyMap(keyMap)
    }

    private func requestKeyFrame() { queue.async { [weak self] in self?.sessions.values.forEach { _ = $0.media?.requestKeyFrame() } } }

    private static func normalizeIPv4Peer(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pct = s.firstIndex(of: "%") {
            s = String(s[..<pct])
        }
        if s.hasPrefix("::ffff:") || s.hasPrefix("::FFFF:") {
            s = String(s.dropFirst(7))
        }
        if s == "::1" || s.isEmpty {
            return "127.0.0.1"
        }
        var addr = in_addr()
        if inet_pton(AF_INET, s, &addr) == 1 {
            return s
        }
        return ReceiverConfiguration.wifiIPv4Address() ?? "127.0.0.1"
    }

    /// 监听器自连自检：从本进程主动拨号 127.0.0.1:端口，迅速判断是本机 RTSP 监听异常还是 iOS 未拨号
    private func probeLoopback(generation run: UUID, completion: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self, self.isCurrent(run), let port = self.listener?.port else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let conn = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
            var settled = false
            let settle: (Bool) -> Void = { ok in
                guard !settled else { return }
                settled = true
                conn.cancel()
                DispatchQueue.main.async { completion(ok) }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: settle(true)
                case .failed, .cancelled: settle(false)
                default: break
                }
            }
            conn.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 2.0) { settle(false) }
        }
    }

    private func startListener(configuration: ReceiverConfiguration, identity: AccessoryIdentity, generation: UUID, usesAutomaticPort: Bool = false, onReady: @escaping (UInt16) -> Void) {
        do {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcp)
            params.allowLocalEndpointReuse = true
            let port: NWEndpoint.Port = usesAutomaticPort ? .any : (NWEndpoint.Port(rawValue: configuration.port) ?? .any)
            let listener = try NWListener(using: params, on: port)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.isCurrent(generation), self.listener === listener else { return }
                if case .ready = state, let livePort = listener.port?.rawValue {
                    self.log("RTSP 接收端口已就绪：\(livePort)")
                    onReady(livePort)
                }
                if case .failed(let error) = state {
                    if !usesAutomaticPort, case .posix(.EADDRINUSE) = error {
                        self.log("端口 \(configuration.port) 已被占用，正在申请可用端口")
                        listener.cancel(); self.listener = nil
                        self.startListener(configuration: configuration, identity: identity, generation: generation, usesAutomaticPort: true, onReady: onReady)
                    } else { self.fail(error.localizedDescription, generation: generation) }
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.isCurrent(generation), self.listener === listener, self.connections.count < 8 else { connection.cancel(); return }
                let id = UUID()
                self.connections[id] = connection
                let session = Session(credentials: self.airPlayCredentials)
                self.sessions[id] = session
                if case let .hostPort(host, _) = connection.endpoint {
                    let normalized = Self.normalizeIPv4Peer("\(host)")
                    session.peerAddress = normalized
                    self.log("收到 CarPlay RTSP 连接：\(host)（归一化 IPv4=\(normalized)）")
                }
                connection.stateUpdateHandler = { [weak self, weak connection] state in
                    guard let self, let connection, self.isCurrent(generation), self.connections[id] === connection, self.sessions[id] === session else { return }
                    switch state {
                    case .ready:
                        self.setPhase(.connected, "CarPlay 控制连接已建立", generation: generation)
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.isCurrent(generation) else { return }
                            self.probe?.didConnectControl()
                        }
                        self.receive(connection, id: id, session: session, configuration: configuration, identity: identity, generation: generation)
                    case .failed(let error):
                        self.log("CarPlay 控制连接错误：\(error.localizedDescription)")
                        session.media?.stop()
                        self.connections.removeValue(forKey: id)
                        self.sessions.removeValue(forKey: id)
                    case .cancelled:
                        session.media?.stop()
                        self.connections.removeValue(forKey: id)
                        self.sessions.removeValue(forKey: id)
                    default: break
                    }
                }
                connection.start(queue: self.queue)
            }
            listener.start(queue: queue)
        } catch { fail(error.localizedDescription, generation: generation) }
    }

    private final class Session {
        var parser = RTSPParser()
        var setup: PairSetup?
        var verify: PairVerify?
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        var authenticated = false
        var peerAddress = "127.0.0.1"
        let verified = CarPlayMediaSession.VerifiedMediaStreams()
        init(credentials: AirPlayCredentials?) {
            if let credentials { setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) { try credentials.saveController($0, key: $1) }; verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) { try? credentials.controller($0) } }
        }
    }

    private func receive(_ connection: NWConnection, id: UUID, session: Session, configuration: ReceiverConfiguration, identity: AccessoryIdentity, generation run: UUID) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self, weak connection] data, _, complete, error in
            guard let self, let connection, self.isCurrent(run), self.connections[id] === connection, self.sessions[id] === session else { return }
            do {
                if let data, !data.isEmpty {
                    var input = data
                    while true {
                        let plaintext = try session.cipher?.receive(input) ?? input
                        guard let request = try session.parser.append(plaintext, maximumRequests: 1).first else { break }
                        let cipher = session.cipher
                        let response = try self.respond(request, session: session, configuration: configuration, identity: identity)
                        let encoded = response.encoded(for: request)
                        let wire = try cipher?.encrypt(encoded) ?? encoded
                        connection.send(content: wire, completion: .contentProcessed { _ in })
                        input = Data()
                        if session.cipher == nil, let keys = session.verify?.keys {
                            session.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            self.log("Pair-Verify 已通过，已启用加密控制")
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.isCurrent(run) else { return }
                                self.probe?.didVerifyControl()
                            }
                            input = session.parser.takeBufferedData()
                        }
                    }
                }
                if complete || error != nil { connection.cancel(); return }
                self.receive(connection, id: id, session: session, configuration: configuration, identity: identity, generation: run)
            } catch {
                self.log("CarPlay 控制失败：\(error.localizedDescription)")
                connection.cancel()
            }
        }
    }

    private func respond(_ request: RTSPRequest, session: Session, configuration: ReceiverConfiguration, identity: AccessoryIdentity) throws -> RTSPResponse {
        switch (request.method, request.target.split(separator: "?").first.map(String.init) ?? request.target) {
        case ("OPTIONS", _): return RTSPResponse()
        case ("POST", "/pair-setup"):
            guard session.cipher == nil, let setup = session.setup else { throw ProtocolError.malformed("pair-setup unavailable") }; return RTSPResponse(body: try setup.handle(request.body), contentType: "application/pairing+tlv8")
        case ("POST", "/pair-verify"):
            guard session.cipher == nil, let verify = session.verify else { throw ProtocolError.malformed("pair-verify unavailable") }; let body = try verify.handle(request.body); return RTSPResponse(body: body, contentType: "application/pairing+tlv8")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            session.authenticated = true
            return RTSPResponse(body: body)
        case ("GET", "/info"), ("POST", "/info"):
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: CarPlayInfo.build(configuration), format: .binary, options: 0), contentType: "application/x-apple-binary-plist")
        case ("SETUP", _):
            guard session.cipher != nil, session.authenticated, let secret = session.verify?.mediaSecret else { throw ProtocolError.malformed("SETUP before authentication") }
            if session.media == nil {
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: session.peerAddress, audioEnabled: configuration.audioEnabled, hevc: configuration.videoCodec == .h265, verifiedStreams: session.verified)
                media.onLog = { [weak self] in self?.log($0) }
                let run = currentGeneration()
                media.onStartupMilestone = { [weak self] milestone in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.isCurrent(run) else { return }
                        self.probe?.noteStartupMilestone(milestone)
                    }
                }
                media.onVideo = { [weak self] data, codec in
                    guard let self, self.isCurrent(run) else { return }
                    self.deliverVideo(data, codec: codec, generation: run)
                }
                session.media = media
            }
            do {
                return RTSPResponse(body: try session.media!.setup(request.body), contentType: "application/x-apple-binary-plist")
            } catch let refusal as CarPlayMediaSession.VerifiedMediaStreams.Refusal {
                switch refusal {
                case .reusedID: log("CarPlay screen: retired stream ID; a fresh video SETUP is required")
                case .exhausted: log("CarPlay screen: stream ID history full; a new verified control session is required")
                }
                return RTSPResponse(status: 455, reason: "Method Not Valid in This State")
            }
        case ("RECORD", _):
            guard session.media != nil else { throw ProtocolError.malformed("RECORD before SETUP") }
            log("已接受 CarPlay RECORD，正在等待视频")
            return RTSPResponse()
        case ("POST", "/feedback"):
            if let feedback = try session.media?.feedback() {
                return RTSPResponse(body: feedback, contentType: "application/x-apple-binary-plist")
            }
            return RTSPResponse()
        case ("POST", "/command"):
            guard session.cipher != nil else { throw ProtocolError.malformed("command before verification") }
            if let plist = try? PropertyListSerialization.propertyList(from: request.body, format: nil), let command = plist as? [String: Any] {
                let type = command["type"] as? String ?? "unknown"
                log("CarPlay 命令：\(type)；字段：\(command.keys.sorted().joined(separator: ", "))")
            }
            return RTSPResponse()
        case ("TEARDOWN", _):
            if let media = session.media, (try? media.teardown(request.body)) == true {
                session.media = nil
                log("CarPlay TEARDOWN：已停止全部媒体")
            }
            return RTSPResponse()
        default:
            log("尚未实现：\(request.method) \(request.target.prefix(80))")
            return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }

    private func deliverVideo(_ data: Data, codec: VideoCodec, generation: UUID) {
        let randomAccess = (try? AnnexB.units(in: data).contains(where: codec.isRandomAccess)) ?? false
        if dashboardCastEnabled && codec == .h264 {
            ZeehoCarPlayInstrumentBridge.shared.enqueueH264(accessUnit: data, isKeyFrame: randomAccess)
        }
        // 直接在后台解码中心异步解成 CVPixelBuffer，不阻塞主线程，卡片与全屏视图各自以 30~60fps 独立拉帧显示
        CarPlayDecodedFrameHub.shared.enqueue(accessUnit: data, codec: codec)
        if let onInstrumentVideo {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                onInstrumentVideo(data, codec, randomAccess)
            }
        }
    }
    @discardableResult
    private func stopOnQueue(emitIdle: Bool = true, generation token: UUID? = nil) -> UUID {
        let stoppedGeneration = token ?? advanceGeneration()
        touchSlots.reset()
        ZeehoCarPlayInstrumentBridge.shared.stop()
        probe?.stop()
        probe = nil
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        sessions.values.forEach { $0.media?.stop() }
        sessions.removeAll()
        config = nil
        identity = nil
        airPlayCredentials = nil
        previewReady = false
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(stoppedGeneration) else { return }
            self.previewView.reset()
            self.onPreviewState?(false)
            self.onDashboardState?(false, "未连接极核仪表")
            if emitIdle { self.setPhase(.idle, "已停止", generation: stoppedGeneration) }
        }
        return stoppedGeneration
    }
    private func setPhase(_ phase: Phase, _ message: String, generation run: UUID? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let run, !self.isCurrent(run) { return }
            self.currentPhase = phase
            self.currentStatusDetail = message
            self.onState?(phase, message)
        }
    }
    private func log(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onLog?(message) } }
    private func fail(_ message: String, generation run: UUID? = nil) {
        queue.async { [weak self] in
            guard let self, run == nil || run.map({ self.isCurrent($0) }) == true else { return }
            if var config = self.config, config.maxFPS > 30, let identity = self.identity {
                config.maxFPS = 30
                self.log("CarPlay 60 FPS 会话失败，回退 30 FPS：\(message)")
                let stopped = self.stopOnQueue(emitIdle: false)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isCurrent(stopped) else { return }
                    self.previewView.reset()
                    self.onPreviewState?(false)
                    self.queue.async { [weak self] in
                        guard let self, self.isCurrent(stopped) else { return }
                        self.begin(configuration: config, identity: identity)
                    }
                }
                return
            }
            let failedGeneration = self.stopOnQueue(emitIdle: false)
            self.setPhase(.failed, message, generation: failedGeneration)
            DispatchQueue.main.async { [weak self] in self?.keepAlive.stop() }
        }
    }
}
