import CoreFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Network
import ReplayKit

/// 极核 PXC/MotoPlay 投屏协议引擎（10930 探针 + 10922 控制 + 10711 媒体协商 + 10710 视频推流）
/// 同时支持：
/// 1) 主 App 直推模式（startDirect）：免 ReplayKit、免 App Group、全能签单包版直接可用；
/// 2) ReplayKit 屏幕广播扩展模式（startFromMailbox）：由 Broadcast Extension 读取票据推流。
final class CastBroadcastEngine {
    private let queue = DispatchQueue(label: "com.zeeholite.cast.engine", qos: .userInitiated)
    private let encoder: CastEncoder

    private var mailbox: CastMailbox?
    private var grant: CastGrant?
    private var identity: CastRSAIdentity?
    private var pathMonitor: Network.NWPathMonitor?
    private var currentPath: Network.NWPath?
    private var tickTimer: DispatchSourceTimer?
    private var finishCallback: ((String) -> Void)?
    private var heartbeatCallback: ((CastHeartbeat) -> Void)?

    private var listeners: [UInt16: NWListener] = [:]
    private var readyListeners: Set<UInt16> = []
    private var probeConn: NWConnection?
    private var controlConns: [NWConnection] = []
    private var auxConn: NWConnection?
    private var videoConn: NWConnection?
    private var reverseControlConn: NWConnection?
    private var connectedPorts: Set<UInt16> = []

    private var isActive = false
    private var isPaused = false
    private var probeAccepted = false
    private var signedHUID: Data?
    private var mediaConfigured = false
    private var mediaStarted = false
    private var sentFirstPrefix = false
    private var nextHeartbeatAt = Double.infinity
    private var nextControlID: UInt32 = 10

    private var phase = "初始化中"
    private var detail = "准备建立投屏会话…"
    private var sentFrames: UInt64 = 0
    private var sentBytes: UInt64 = 0

    private let sampleLock = NSLock()
    private var latestSample: CMSampleBuffer?
    private var latestCGImage: CGImage?
    private var screenWidth = 1024
    private var screenHeight = 600
    private var screenRotation = 0

    init() {
        encoder = CastEncoder(queue: queue)
        encoder.onError = { [weak self] msg in
            self?.fail(msg)
        }
    }

    /// 模式 1：主 App 内直推（不依赖 App Group 与 Broadcast Extension）
    func startDirect(
        grant: CastGrant,
        onHeartbeat: @escaping (CastHeartbeat) -> Void,
        onError: @escaping (String) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.isActive {
                self.shutdown(phase: "重启中", detail: "切换投屏会话", notifyError: false)
            }
            self.heartbeatCallback = onHeartbeat
            self.finishCallback = onError
            self.mailbox = nil
            do {
                self.grant = grant
                self.identity = try CastRSAIdentity()
                self.screenWidth = grant.profile.width
                self.screenHeight = grant.profile.height
                self.screenRotation = 0
                self.beginSession(route: grant.route)
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    /// 模式 2：ReplayKit Broadcast Extension 从 App Group 邮箱启动
    func start(onError: @escaping (String) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.isActive else { return }
            self.heartbeatCallback = nil
            self.finishCallback = onError
            do {
                let box = try CastMailbox()
                let g = try box.readGrant()
                let now = Date().timeIntervalSince1970
                guard !g.revoked, now < g.expiresAt else {
                    throw CastError.reason("投屏票据已过期，请先回到 ZeehoLite 点击「准备镜像」")
                }
                self.mailbox = box
                self.grant = g
                self.identity = try CastRSAIdentity()
                self.screenWidth = 1179
                self.screenHeight = 2556
                self.screenRotation = 0
                self.beginSession(route: g.route)
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    private func beginSession(route: CastWiFiRoute) {
        self.isActive = true
        self.isPaused = false
        self.probeAccepted = false
        self.mediaConfigured = false
        self.mediaStarted = false
        self.sentFirstPrefix = false
        self.sentFrames = 0
        self.sentBytes = 0
        self.connectedPorts.removeAll()
        self.readyListeners.removeAll()
        self.phase = "等待网络"
        self.detail = "校验车机 Wi-Fi 路由（\(route.sourceIP) → \(route.targetIP)）…"
        self.publishHeartbeat()
        self.startTimer()
        self.startRouteMonitor(route: route)
    }

    func pause() {
        queue.async { [weak self] in
            self?.isPaused = true
            self?.phase = "已暂停"
            self?.detail = "投屏暂停中"
            self?.publishHeartbeat()
        }
    }

    func resume() {
        queue.async { [weak self] in
            self?.isPaused = false
            self?.encoder.requestKeyframe()
            self?.phase = "恢复投屏"
            self?.publishHeartbeat()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.shutdown(phase: "已停止", detail: "投屏已结束", notifyError: false)
        }
    }

    /// 喂入 ReplayKit 录屏样本帧
    func handleVideoSample(_ sample: CMSampleBuffer) {
        if let img = CMSampleBufferGetImageBuffer(sample) {
            let w = CVPixelBufferGetWidth(img)
            let h = CVPixelBufferGetHeight(img)
            let orient = (CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber)?.intValue ?? 1
            let rot = [1: 0, 3: 2, 6: 1, 8: 3][orient] ?? 0
            sampleLock.lock()
            screenWidth = w
            screenHeight = h
            screenRotation = rot
            latestSample = sample
            latestCGImage = nil
            sampleLock.unlock()
        }
        encoder.submit(sample)
    }

    /// 喂入主 App 离屏渲染的 1024×600 CGImage 仪表帧
    func handleRenderedImage(_ image: CGImage) {
        sampleLock.lock()
        screenWidth = image.width
        screenHeight = image.height
        screenRotation = 0
        latestCGImage = image
        latestSample = nil
        sampleLock.unlock()
        encoder.submit(image)
    }

    // MARK: - 网络监听与探针

    private func startRouteMonitor(route: CastWiFiRoute) {
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.isActive else { return }
            let first = (self.currentPath == nil)
            self.currentPath = path
            if first {
                self.startListenersAndProbe(path: path)
            }
        }
        monitor.start(queue: queue)
    }

    private func startListenersAndProbe(path: Network.NWPath) {
        guard let grant, let wifi = path.availableInterfaces.first(where: { $0.type == .wifi && $0.name == grant.route.interfaceName }) else {
            fail("车机 Wi-Fi 网卡已变更或断开")
            return
        }
        phase = "监听端口"
        detail = "绑定 \(grant.route.sourceIP) 端口 \(grant.ports.control)/\(grant.ports.auxiliary)/\(grant.ports.video)…"
        publishHeartbeat()

        do {
            for port in grant.ports.listenerPorts {
                let params = try grant.route.parameters(interface: wifi, localPort: NWEndpoint.Port(rawValue: port)!)
                let listener = try NWListener(using: params)
                listeners[port] = listener
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self, self.isActive else { return }
                    switch state {
                    case .ready:
                        self.readyListeners.insert(port)
                        if self.readyListeners.count == 3 {
                            self.sendAnnouncementProbe(wifi: wifi)
                        }
                    case .failed(let err):
                        self.fail("端口 \(port) 监听失败：\(err.localizedDescription)")
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] conn in
                    self?.acceptIncoming(conn, port: port)
                }
                listener.start(queue: queue)
            }
        } catch {
            fail("初始化投屏端口失败：\(error.localizedDescription)")
        }
    }

    private func sendAnnouncementProbe(wifi: NWInterface) {
        guard let grant, let targetIPv4 = IPv4Address(grant.targetIP) else { return }
        phase = "连接仪表"
        detail = "正在探测仪表 \(grant.targetIP):\(grant.ports.announcement)…"
        publishHeartbeat()

        do {
            let params = try grant.route.parameters(interface: wifi)
            let conn = NWConnection(
                host: .ipv4(targetIPv4),
                port: NWEndpoint.Port(rawValue: grant.ports.announcement)!,
                using: params
            )
            probeConn = conn
            conn.stateUpdateHandler = { [weak self] state in
                guard let self, self.isActive else { return }
                switch state {
                case .ready:
                    let body = (try? CastWire.encodeJSON([
                        "phoneType": "iOS",
                        "packageName": "com.zeeholite.app"
                    ])) ?? Data()
                    let frame = CastWire.encodeControl(0x70000010, payload: body)
                    conn.send(content: frame, completion: .contentProcessed { [weak self] err in
                        if let err { self?.fail("发送探针失败：\(err.localizedDescription)"); return }
                        self?.readControlFrame(from: conn) { [weak self] reply in
                            guard let self else { return }
                            conn.cancel()
                            self.probeConn = nil
                            guard reply.command == 0x70000011 else {
                                self.fail(String(format: "仪表探针回应异常（0x%08X）", reply.command))
                                return
                            }
                            if let obj = try? CastWire.decodeJSON(reply.payload),
                               let ok = obj["status"] as? Bool, !ok {
                                self.fail("仪表拒绝本次 iOS 投屏请求，请确认仪表停留在投屏模式")
                                return
                            }
                            self.probeAccepted = true
                            self.phase = "协议握手"
                            self.detail = "仪表已响应 10930 探针，等待车机回连控制与媒体通道…"
                            self.publishHeartbeat()
                        }
                    })
                case .failed(let err):
                    self.fail("连接仪表 \(grant.targetIP):\(grant.ports.announcement) 失败：\(err.localizedDescription)")
                default:
                    break
                }
            }
            conn.start(queue: queue)
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func acceptIncoming(_ conn: NWConnection, port: UInt16) {
        guard isActive, let grant else { conn.cancel(); return }
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.isActive else { return }
            switch state {
            case .ready:
                self.connectedPorts.insert(port)
                if port == grant.ports.control {
                    self.controlConns.append(conn)
                    self.controlLoop(conn)
                } else if port == grant.ports.auxiliary {
                    self.auxConn?.cancel()
                    self.auxConn = conn
                    self.auxLoop(conn)
                } else if port == grant.ports.video {
                    self.videoConn?.cancel()
                    self.videoConn = conn
                    self.sentFirstPrefix = false
                    self.videoPullLoop(conn)
                }
                self.publishHeartbeat()
            case .failed:
                self.connectedPorts.remove(port)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    // MARK: - 控制通道（10922）

    private func controlLoop(_ conn: NWConnection) {
        readControlFrame(from: conn) { [weak self] frame in
            guard let self, self.isActive else { return }
            self.handleControlFrame(frame, on: conn)
        }
    }

    private func handleControlFrame(_ frame: CastWire.ControlFrame, on conn: NWConnection) {
        switch frame.command {
        case 0x10010:
            guard let identity,
                  let obj = try? CastWire.decodeJSON(frame.payload),
                  let huid = obj["HUID"] as? String, !huid.isEmpty,
                  let sig = try? identity.signHUID(huid) else {
                fail("仪表身份认证（0x10010）失败")
                return
            }
            signedHUID = sig
            let respObj: [String: Any] = [
                "pxcVersion": "1.0.2",
                "phoneUUID": identity.phoneUUID,
                "phoneBrand": "iPhone",
                "phoneModel": "iPhone",
                "phoneOsVersion": ProcessInfo.processInfo.operatingSystemVersionString,
                "phoneOs": "iOS",
                "package": "com.zeeholite.app",
                "versionCode": 100,
                "token": 0,
                "pubkey": identity.publicKeyBase64,
                "encryptedHUID": sig.base64EncodedString(),
                "bluetoothName": "",
                "supportH264IFrame": true,
                "supportFunction": 128,
                "mirrorRequestReconnect": true
            ]
            let payload = (try? CastWire.encodeJSON(respObj)) ?? Data()
            let reply = CastWire.encodeControl(0x10011, identifier: frame.identifier, payload: payload)
            sendData(reply, on: conn) { [weak self] in self?.controlLoop(conn) }

        case 0x10450:
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let localMs = nowMs + Int64(TimeZone.current.secondsFromGMT()) * 1000
            let payload = (try? CastWire.encodeJSON([
                "time": nowMs,
                "currentTime": localMs,
                "currentTimeZone": TimeZone.current.identifier
            ])) ?? Data()
            let reply = CastWire.encodeControl(0x10451, identifier: frame.identifier, payload: payload)
            sendData(reply, on: conn) { [weak self] in self?.controlLoop(conn) }

        case 0x20000:
            var batch = CastWire.encodeControl(0x20001, identifier: frame.identifier)
            if reverseControlConn == nil {
                reverseControlConn = conn
                sampleLock.lock()
                let w = screenWidth, h = screenHeight, rot = screenRotation
                sampleLock.unlock()

                let mode2: [String: Any] = ["displayRotation": 0, "width": min(w, h), "height": max(w, h), "enableAccessibility": false, "enableAOAHid": false, "mode": 2]
                let mode1: [String: Any] = ["displayRotation": rot, "width": w, "height": h, "enableAccessibility": false, "enableAOAHid": false, "mode": 1]

                if let p1 = try? CastWire.encodeJSON(["state": 0, "msg": ""]) { batch.append(CastWire.encodeControl(0x204c0, identifier: 1, payload: p1)) }
                if let p2 = try? CastWire.encodeJSON(mode2) { batch.append(CastWire.encodeControl(0x20020, identifier: 2, payload: p2)) }
                if let p3 = try? CastWire.encodeJSON(mode1) { batch.append(CastWire.encodeControl(0x20030, identifier: 3, payload: p3)) }
                batch.append(CastWire.encodeControl(0x20050, identifier: 4))
                if let p5 = try? CastWire.encodeJSON(["isMaskVisible": false]) { batch.append(CastWire.encodeControl(0x205a0, identifier: 5, payload: p5)) }
                if let p6 = try? CastWire.encodeJSON(["control": 1]) { batch.append(CastWire.encodeControl(0x20590, identifier: 6, payload: p6)) }
                nextHeartbeatAt = ProcessInfo.processInfo.systemUptime + 2.0
            }
            sendData(batch, on: conn) { [weak self] in self?.controlLoop(conn) }

        case 0x10000, 0x10740, 0x10040, 0x70000000, 0x10690, 0x10780, 0x103e0, 0x10350, 0x10490:
            let reply = CastWire.encodeControl(frame.command &+ 1, identifier: frame.identifier)
            sendData(reply, on: conn) { [weak self] in self?.controlLoop(conn) }

        default:
            controlLoop(conn)
        }
    }

    // MARK: - 媒体控制通道（10711）

    private func auxLoop(_ conn: NWConnection) {
        readAuxFrame(from: conn) { [weak self] frame in
            guard let self, self.isActive else { return }
            self.handleAuxFrame(frame, on: conn)
        }
    }

    private func handleAuxFrame(_ frame: CastWire.AuxFrame, on conn: NWConnection) {
        guard let grant else { return }
        switch frame.command {
        case 0x10:
            var ackPayload = Data()
            CastWire.append32(2, to: &ackPayload) // H.264
            CastWire.append16(UInt16(grant.profile.width), to: &ackPayload)
            CastWire.append16(UInt16(grant.profile.height), to: &ackPayload)
            mediaConfigured = true
            let reply = CastWire.encodeAux(0x11, token: frame.token, payload: ackPayload)
            sendData(reply, on: conn) { [weak self] in self?.auxLoop(conn) }

        case 0x70:
            do {
                if !encoder.isRunning {
                    try encoder.start(profile: grant.profile)
                }
                mediaStarted = true
                phase = "等待拉帧"
                detail = "H.264 硬件编码就绪（\(grant.profile.width)×\(grant.profile.height) @ \(grant.profile.fps)fps）"
                publishHeartbeat()
                let reply = CastWire.encodeAux(0x71, token: frame.token)
                sendData(reply, on: conn) { [weak self] in self?.auxLoop(conn) }
            } catch {
                fail(error.localizedDescription)
            }

        case 0x40:
            let reply = CastWire.encodeAux(0x41, token: frame.token)
            sendData(reply, on: conn) { [weak self] in self?.auxLoop(conn) }

        case 0x30:
            var payload = Data()
            CastWire.append32(5002, to: &payload)
            CastWire.append32(1, to: &payload)
            let reply = CastWire.encodeAux(0x31, token: frame.token, payload: payload)
            sendData(reply, on: conn) { [weak self] in self?.auxLoop(conn) }

        case 0x60:
            let payload = (try? CastWire.encodeJSON(["supportFunction": 0])) ?? Data()
            let reply = CastWire.encodeAux(0x61, token: frame.token, payload: payload)
            sendData(reply, on: conn) { [weak self] in self?.auxLoop(conn) }

        case 0x20:
            auxLoop(conn)

        default:
            let reply = CastWire.encodeAux(0x7F02, token: frame.token)
            sendData(reply, on: conn) { [weak self] in self?.auxLoop(conn) }
        }
    }

    // MARK: - 视频推流通道（10710，按仪表 0x72 拉帧节奏发送）

    private func videoPullLoop(_ conn: NWConnection) {
        readAuxFrame(from: conn) { [weak self] frame in
            guard let self, self.isActive else { return }
            guard frame.command == 0x72 else {
                self.videoPullLoop(conn)
                return
            }
            self.deliverNextVideoFrame(on: conn, attemptsLeft: 12)
        }
    }

    private func deliverNextVideoFrame(on conn: NWConnection, attemptsLeft: Int) {
        guard isActive else { return }
        if !isPaused, encoder.isRunning, let encoded = encoder.pollFrame() {
            let packet = CastWire.encodeVideoPacket(accessUnit: encoded.data, includeFirstPrefix: !sentFirstPrefix)
            sendData(packet, on: conn) { [weak self] in
                guard let self, self.isActive else { return }
                self.sentFirstPrefix = true
                self.sentFrames &+= 1
                self.sentBytes &+= UInt64(packet.count)
                self.phase = "投屏中"
                self.detail = "已推送 \(self.sentFrames) 帧（\(self.sentBytes / 1024) KB）"
                self.videoPullLoop(conn)
            }
            return
        }

        // 画面静止时重编码最近一帧（兼容 ReplayKit 样本与主 App 直推 CGImage）
        if !isPaused, encoder.isRunning {
            sampleLock.lock()
            let cachedSample = latestSample
            let cachedImage = latestCGImage
            sampleLock.unlock()
            if let cachedImage {
                encoder.submit(cachedImage)
            } else if let cachedSample {
                encoder.submit(cachedSample)
            }
        }

        if attemptsLeft > 0 {
            queue.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
                self?.deliverNextVideoFrame(on: conn, attemptsLeft: attemptsLeft - 1)
            }
        } else {
            let empty = CastWire.encodeVideoPacket(accessUnit: nil, includeFirstPrefix: false)
            sendData(empty, on: conn) { [weak self] in
                self?.videoPullLoop(conn)
            }
        }
    }

    // MARK: - 定时保活与状态广播

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        t.setEventHandler { [weak self] in
            self?.tick()
        }
        tickTimer = t
        t.resume()
    }

    private func tick() {
        guard isActive, let grant else { return }
        if let mailbox,
           let current = try? mailbox.readGrant(),
           current.id != grant.id || current.revoked || Date().timeIntervalSince1970 >= current.expiresAt {
            shutdown(phase: "已停止", detail: "收到主 App 停止投屏指令", notifyError: true)
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextHeartbeatAt, let ctrl = reverseControlConn {
            nextHeartbeatAt = now + 2.0
            let hb = CastWire.encodeControl(0x70000000, identifier: nextControlID)
            nextControlID &+= 1
            sendData(hb, on: ctrl) {}
        }
        publishHeartbeat()
    }

    private func publishHeartbeat() {
        guard let grant else { return }
        let hb = CastHeartbeat(
            grantId: grant.id,
            updatedAt: Date().timeIntervalSince1970,
            phase: phase,
            detail: detail,
            isActive: isActive,
            probeAccepted: probeAccepted,
            connectedPorts: connectedPorts.sorted(),
            sentFrames: sentFrames,
            sentBytes: sentBytes,
            droppedFrames: encoder.droppedFrames,
            width: grant.profile.width,
            height: grant.profile.height,
            fps: grant.profile.fps
        )
        mailbox?.writeHeartbeat(hb)
        heartbeatCallback?(hb)
    }

    private func fail(_ message: String) {
        shutdown(phase: "投屏中断", detail: message, notifyError: true)
    }

    private func shutdown(phase: String, detail: String, notifyError: Bool) {
        guard isActive || finishCallback != nil else { return }
        if let ctrl = reverseControlConn, let p = try? CastWire.encodeJSON(["control": 0]) {
            let stopFrame = CastWire.encodeControl(0x20590, identifier: UInt32.max, payload: p)
            ctrl.send(content: stopFrame, completion: .contentProcessed { _ in ctrl.cancel() })
        }
        isActive = false
        self.phase = phase
        self.detail = detail
        tickTimer?.cancel()
        tickTimer = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        currentPath = nil
        probeConn?.cancel()
        probeConn = nil
        controlConns.forEach { $0.cancel() }
        controlConns.removeAll()
        auxConn?.cancel()
        auxConn = nil
        videoConn?.cancel()
        videoConn = nil
        reverseControlConn = nil
        listeners.values.forEach { $0.cancel() }
        listeners.removeAll()
        readyListeners.removeAll()
        connectedPorts.removeAll()
        encoder.stop()
        publishHeartbeat()

        let cb = finishCallback
        finishCallback = nil
        if notifyError {
            cb?(detail)
        }
    }

    // MARK: - 精确字节读取工具

    private func readControlFrame(from conn: NWConnection, completion: @escaping (CastWire.ControlFrame) -> Void) {
        readExactly(16, from: conn) { [weak self] header in
            guard let self, self.isActive else { return }
            do {
                let bodyLen = try CastWire.decodeControlLength(header: header)
                self.readExactly(bodyLen, from: conn) { [weak self] body in
                    guard let self, self.isActive else { return }
                    let frame = CastWire.ControlFrame(
                        command: CastWire.u32(header, 0),
                        identifier: CastWire.u32(header, 12),
                        payload: body
                    )
                    completion(frame)
                }
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    private func readAuxFrame(from conn: NWConnection, completion: @escaping (CastWire.AuxFrame) -> Void) {
        readExactly(8, from: conn) { [weak self] header in
            guard let self, self.isActive else { return }
            let cmd = CastWire.u16(header, 0)
            let len = Int(CastWire.u16(header, 2))
            let token = CastWire.u32(header, 4)
            self.readExactly(len, from: conn) { [weak self] body in
                guard let self, self.isActive else { return }
                completion(CastWire.AuxFrame(command: cmd, token: token, payload: body))
            }
        }
    }

    private func readExactly(_ count: Int, from conn: NWConnection, accumulated: Data = Data(), completion: @escaping (Data) -> Void) {
        guard isActive else { return }
        if count == 0 {
            completion(accumulated)
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: count) { [weak self] data, _, isComplete, error in
            guard let self, self.isActive else { return }
            if let error {
                self.fail("投屏连接中断：\(error.localizedDescription)")
                return
            }
            var joined = accumulated
            if let data { joined.append(data) }
            if joined.count >= count {
                completion(joined)
            } else if isComplete {
                self.fail("仪表主动关闭了投屏连接")
            } else {
                self.readExactly(count - (data?.count ?? 0), from: conn, accumulated: joined, completion: completion)
            }
        }
    }

    private func sendData(_ data: Data, on conn: NWConnection, completion: @escaping () -> Void) {
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.fail("发送投屏数据失败：\(error.localizedDescription)")
                return
            }
            completion()
        })
    }
}
