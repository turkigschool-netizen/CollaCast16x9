import Foundation

/// Binary framing helpers for zero-buffer loopback H.264 streaming between
/// `CollaCastBroadcast` and `CollaCast16x9` on `127.0.0.1:8889`.
enum DirectFrameWireFormat {
    static let magic: UInt32 = 0x4343_3136 // "CC16"
    static let headerSize = 42

    struct Packet {
        let isKeyframe: Bool
        let width: UInt16
        let height: UInt16
        let ptsMicros: UInt64
        let captureHostNanos: UInt64
        let encodeDoneNanos: UInt64
        let sps: Data?
        let pps: Data?
        let avccPayload: Data
    }

    static func serialize(_ packet: Packet) -> Data {
        let spsData = packet.sps ?? Data()
        let ppsData = packet.pps ?? Data()
        var flags: UInt8 = packet.isKeyframe ? 1 : 0
        if !spsData.isEmpty && !ppsData.isEmpty {
            flags |= 2
        }

        var out = Data(capacity: headerSize + spsData.count + ppsData.count + packet.avccPayload.count)
        appendUInt32(magic, to: &out)
        out.append(flags)
        out.append(0)
        appendUInt16(packet.width, to: &out)
        appendUInt16(packet.height, to: &out)
        appendUInt64(packet.ptsMicros, to: &out)
        appendUInt64(packet.captureHostNanos, to: &out)
        appendUInt64(packet.encodeDoneNanos, to: &out)
        appendUInt16(UInt16(spsData.count), to: &out)
        appendUInt16(UInt16(ppsData.count), to: &out)
        appendUInt32(UInt32(packet.avccPayload.count), to: &out)
        out.append(spsData)
        out.append(ppsData)
        out.append(packet.avccPayload)
        return out
    }

    static func tryPopPacket(from buffer: inout Data) -> Packet? {
        while buffer.count >= 4 {
            let headMagic = readUInt32(buffer, at: 0)
            if headMagic == magic {
                break
            }
            buffer.removeFirst()
        }
        guard buffer.count >= headerSize else { return nil }

        let flags = buffer[buffer.startIndex + 4]
        let width = readUInt16(buffer, at: 6)
        let height = readUInt16(buffer, at: 8)
        let ptsMicros = readUInt64(buffer, at: 10)
        let captureHostNanos = readUInt64(buffer, at: 18)
        let encodeDoneNanos = readUInt64(buffer, at: 26)
        let spsLen = Int(readUInt16(buffer, at: 34))
        let ppsLen = Int(readUInt16(buffer, at: 36))
        let dataLen = Int(readUInt32(buffer, at: 38))

        let totalLen = headerSize + spsLen + ppsLen + dataLen
        guard totalLen >= headerSize, totalLen < 16_777_216 else {
            buffer.removeAll()
            return nil
        }
        guard buffer.count >= totalLen else { return nil }

        let base = buffer.startIndex
        let spsStart = base + headerSize
        let ppsStart = spsStart + spsLen
        let dataStart = ppsStart + ppsLen

        let sps = spsLen > 0 ? buffer.subdata(in: spsStart..<ppsStart) : nil
        let pps = ppsLen > 0 ? buffer.subdata(in: ppsStart..<dataStart) : nil
        let payload = buffer.subdata(in: dataStart..<(base + totalLen))

        buffer.removeFirst(totalLen)
        return Packet(
            isKeyframe: (flags & 1) != 0,
            width: width,
            height: height,
            ptsMicros: ptsMicros,
            captureHostNanos: captureHostNanos,
            encodeDoneNanos: encodeDoneNanos,
            sps: sps,
            pps: pps,
            avccPayload: payload
        )
    }

    private static func appendUInt16(_ val: UInt16, to data: inout Data) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ val: UInt32, to data: inout Data) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64(_ val: UInt64, to data: inout Data) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        var result: UInt64 = 0
        let start = data.startIndex + offset
        for idx in 0..<8 {
            result = (result << 8) | UInt64(data[start + idx])
        }
        return result
    }
}
