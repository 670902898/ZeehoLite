import Foundation

/// 极核车机 BLE 私有帧协议编解码器
///
/// 帧格式：`AB CD <cmd:u8> <len:u16le> <payload> <sum8> CF`
/// 校验和：`sum8 = (cmd + lenLow + lenHigh + sum(payload)) & 0xFF`
enum BikeFrameCodec {
    static let magic: [UInt8] = [0xAB, 0xCD]
    static let tail: UInt8 = 0xCF
    static let maxPayload = 240

    // 常用车机 BLE 命令字
    enum Cmd {
        static let authStart: UInt8 = 0x5A
        static let authChallenge: UInt8 = 0x5B
        static let authResponse: UInt8 = 0x5C
        static let authResult: UInt8 = 0x5D
        static let bindKey: UInt8 = 0x77
        static let bindKeyAck: UInt8 = 0xF7
        static let switchHID: UInt8 = 0x78
        static let switchHIDAck: UInt8 = 0xF8
        static let telemetryStart: UInt8 = 0x7C
        static let telemetryAck: UInt8 = 0xFC
        static let periodicTelemetry: UInt8 = 0xFD
        static let dashTelemetry: UInt8 = 0xF3
    }

    struct Frame: Equatable {
        let command: UInt8
        let payload: Data
        let raw: Data
    }

    struct ProtoField: Equatable {
        let number: Int
        let wireType: Int
        let varint: UInt64
        let bytes: Data
    }

    struct TelemetryReading: Equatable {
        var headLockState: Int?
        var socPercent: Double?
        var voltageV: Double?
        var tempC: Double?
        var speedKph: Int?
        var powerRaw: Int?
        var odometerRaw: Int?
        var lastCommand: UInt8 = 0
        var updatedAt: Date = Date()
        var rawHex: String = ""
    }

    static func checksum(command: UInt8, payload: Data) -> UInt8 {
        let len = payload.count
        var sum = Int(command) + (len & 0xFF) + ((len >> 8) & 0xFF)
        for byte in payload {
            sum += Int(byte)
        }
        return UInt8(sum & 0xFF)
    }

    static func encode(command: UInt8, payload: Data = Data()) -> Data {
        var out = Data(magic)
        out.append(command)
        out.append(UInt8(payload.count & 0xFF))
        out.append(UInt8((payload.count >> 8) & 0xFF))
        out.append(payload)
        out.append(checksum(command: command, payload: payload))
        out.append(tail)
        return out
    }

    /// 流式分包解析器（自动跳过杂字节，保留半包，严格校验 sum8 与 0xCF 帧尾）
    final class StreamParser {
        private var buffer = Data()
        private let maxBuffer = 2048

        func clear() {
            buffer.removeAll()
        }

        func feed(_ chunk: Data) -> [Frame] {
            buffer.append(chunk)
            if buffer.count > maxBuffer {
                buffer.removeFirst(buffer.count - maxBuffer)
            }
            var frames: [Frame] = []
            while buffer.count >= 2 {
                if buffer[buffer.startIndex] != 0xAB {
                    buffer.removeFirst()
                    continue
                }
                if buffer[buffer.startIndex + 1] != 0xCD {
                    buffer.removeFirst()
                    continue
                }
                if buffer.count < 5 {
                    break
                }
                let cmd = buffer[buffer.startIndex + 2]
                let len = Int(buffer[buffer.startIndex + 3]) | (Int(buffer[buffer.startIndex + 4]) << 8)
                if len > BikeFrameCodec.maxPayload {
                    buffer.removeFirst()
                    continue
                }
                let total = 5 + len + 2
                if buffer.count < total {
                    break
                }
                let endIndex = buffer.startIndex + total
                let payload = Data(buffer[(buffer.startIndex + 5)..<(buffer.startIndex + 5 + len)])
                let gotSum = buffer[buffer.startIndex + 5 + len]
                let gotTail = buffer[buffer.startIndex + 5 + len + 1]
                let expectedSum = BikeFrameCodec.checksum(command: cmd, payload: payload)
                if gotSum == expectedSum && gotTail == BikeFrameCodec.tail {
                    let raw = Data(buffer[buffer.startIndex..<endIndex])
                    frames.append(Frame(command: cmd, payload: payload, raw: raw))
                    buffer.removeFirst(total)
                } else {
                    buffer.removeFirst()
                }
            }
            return frames
        }
    }

    // MARK: - Protobuf 轻量编解码

    static func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    static func encodeBytesField(number: Int, value: Data) -> Data {
        encodeVarint(UInt64((number << 3) | 2)) + encodeVarint(UInt64(value.count)) + value
    }

    static func encodeVarintField(number: Int, value: UInt64) -> Data {
        encodeVarint(UInt64((number << 3) | 0)) + encodeVarint(value)
    }

    static func decodeFields(_ payload: Data) -> [ProtoField] {
        var result: [ProtoField] = []
        var offset = payload.startIndex

        func readVarint() -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from: 0, to: 64, by: 7) {
                guard offset < payload.endIndex else { return nil }
                let byte = payload[offset]
                offset += 1
                value |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 { return value }
            }
            return nil
        }

        while offset < payload.endIndex {
            guard let tag = readVarint(), tag > 0 else { break }
            let number = Int(tag >> 3)
            let wire = Int(tag & 0x07)
            switch wire {
            case 0:
                guard let v = readVarint() else { return result }
                result.append(ProtoField(number: number, wireType: 0, varint: v, bytes: Data()))
            case 1:
                guard offset + 8 <= payload.endIndex else { return result }
                let b = Data(payload[offset..<(offset + 8)])
                offset += 8
                let bits = b.enumerated().reduce(UInt64(0)) { $0 | (UInt64($1.element) << ($1.offset * 8)) }
                result.append(ProtoField(number: number, wireType: 1, varint: bits, bytes: b))
            case 2:
                guard let len = readVarint(), len <= 512, offset + Int(len) <= payload.endIndex else { return result }
                let b = Data(payload[offset..<(offset + Int(len))])
                offset += Int(len)
                result.append(ProtoField(number: number, wireType: 2, varint: len, bytes: b))
            case 5:
                guard offset + 4 <= payload.endIndex else { return result }
                let b = Data(payload[offset..<(offset + 4)])
                offset += 4
                let bits = b.enumerated().reduce(UInt64(0)) { $0 | (UInt64($1.element) << ($1.offset * 8)) }
                result.append(ProtoField(number: number, wireType: 5, varint: bits, bytes: b))
            default:
                return result
            }
        }
        return result
    }

    // MARK: - 认证与遥测解析

    /// 解析 0x5B 挑战帧，使用云端 32 字节 AES Key 做 AES-256-ECB + PKCS7 解密得到 8 字节 PIN
    static func solveChallenge(payload: Data, aesKeyText: String) -> Data? {
        let fields = decodeFields(payload)
        guard let challengeField = fields.first(where: { $0.number == 1 && $0.wireType == 2 }) else {
            return nil
        }
        // 车机 field 1 既可能是 ASCII 十六进制串，也可能直接是 16 字节密文
        let cipherData: Data
        if let hexStr = String(data: challengeField.bytes, encoding: .utf8),
           let decoded = Data(hexString: hexStr), !decoded.isEmpty, decoded.count % 16 == 0 {
            cipherData = decoded
        } else if challengeField.bytes.count % 16 == 0 {
            cipherData = challengeField.bytes
        } else {
            return nil
        }
        let keyData = Data(aesKeyText.utf8)
        return GatewaySigner.aesECBDecrypt(cipherData: cipherData, keyData: keyData)
    }

    /// 解析 0x5D 认证结果（核心修复：Proto3 省略默认值 0，空载荷 `{}` 必须判定为成功 0！）
    static func parseAuthResult(payload: Data) -> Int64 {
        if payload.isEmpty { return 0 }
        let fields = decodeFields(payload)
        guard let f1 = fields.first(where: { $0.number == 1 && $0.wireType == 0 }) else {
            return 0
        }
        return Int64(bitPattern: f1.varint)
    }

    /// 解析 0xFD 周期遥测帧与 0xF3 仪表遥测帧
    static func parseTelemetry(frame: Frame, existing: TelemetryReading = TelemetryReading()) -> TelemetryReading {
        var reading = existing
        reading.lastCommand = frame.command
        reading.updatedAt = Date()
        reading.rawHex = frame.payload.hexString

        let fields = decodeFields(frame.payload)
        if frame.command == Cmd.periodicTelemetry {
            for field in fields {
                switch field.number {
                case 1 where field.wireType == 0:
                    if field.varint <= 2 { reading.headLockState = Int(field.varint) }
                case 2 where field.wireType == 0:
                    if field.varint <= 200 { reading.socPercent = Double(field.varint) / 2.0 }
                case 5 where field.wireType == 5:
                    let v = Double(Float(bitPattern: UInt32(truncatingIfNeeded: field.varint)))
                    if v.isFinite, v >= 0, v <= 200 { reading.voltageV = v }
                case 6 where field.wireType == 5:
                    let t = Double(Float(bitPattern: UInt32(truncatingIfNeeded: field.varint)))
                    if t.isFinite, t >= -50, t <= 150 { reading.tempC = t }
                default:
                    break
                }
            }
        } else if frame.command == Cmd.dashTelemetry {
            var hasSpeed = false
            for field in fields where field.wireType == 0 {
                switch field.number {
                case 1:
                    if field.varint <= 300 { reading.speedKph = Int(field.varint); hasSpeed = true }
                case 2:
                    if field.varint <= 100_000 { reading.powerRaw = Int(field.varint) - 1500 }
                case 3:
                    reading.odometerRaw = Int(field.varint)
                case 4:
                    if field.varint <= 200 { reading.socPercent = Double(field.varint) }
                default:
                    break
                }
            }
            if !hasSpeed, !fields.isEmpty {
                reading.speedKph = 0
            }
        }
        return reading
    }
}

extension Data {
    init?(hexString: String) {
        let clean = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0 else { return nil }
        var data = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        self = data
    }

    var hexString: String {
        map { String(format: "%02X", $0) }.joined()
    }
}
