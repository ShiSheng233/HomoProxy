import Foundation
import NetworkExtension

// Internal packet framing only. Management messages use HP_TunnelCommand
// and HP_TunnelReply. Each data frame starts with its network-order IP length.
enum PacketBatch {
    static let capacity = 512 * 1024
    static let ticketSize = 32

    // Use the team-qualified name already embedded in the signed provider.
    // The launch daemon registers a separate child of the same App Group.
    static func serviceName(for provider: String) -> String? {
        let suffix = ".dev.shisheng.homoproxy.service"
        guard provider.hasSuffix(suffix) else { return nil }
        let team = provider.dropLast(suffix.count)
        guard team.utf8.count == 10,
              team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else { return nil }
        return String(team) + ".dev.shisheng.homoproxy.packets"
    }

    // A stream may split any field. Read exactly one reply byte so the
    // first packet can immediately follow the acknowledgement.
    static func authorize(ticket: Data, write: (UnsafeRawBufferPointer) -> Int,
                          read: (UnsafeMutableRawBufferPointer) -> Int) -> Bool {
        guard ticket.count == ticketSize, writeAll(ticket, write: write) else { return false }
        var response: UInt8 = 0
        let count = withUnsafeMutableBytes(of: &response, read)
        return count == 1 && response == 1
    }

    static func writeAll(_ batch: Data, write: (UnsafeRawBufferPointer) -> Int) -> Bool {
        batch.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let n = write(UnsafeRawBufferPointer(rebasing: bytes[sent...]))
                guard n > 0, n <= bytes.count - sent else { return false }
                sent += n
            }
            return true
        }
    }

    static func submit(_ packets: [Data], send: (inout Data) -> Bool) -> Bool {
        var batch = Data()
        for packet in packets {
            let n = packet.count
            guard n >= 20, n <= Int(UInt16.max), let first = packet.first,
                  first >> 4 == 4 || (first >> 4 == 6 && n >= 40) else { return false }
            if batch.count + n + 2 > capacity {
                guard send(&batch) else { return false }
                batch.removeAll(keepingCapacity: true)
            }
            batch.append(UInt8(n >> 8))
            batch.append(UInt8(n & 255))
            batch.append(packet)
        }
        return batch.isEmpty || send(&batch)
    }

    static func decode(_ batch: UnsafeRawBufferPointer) -> [NEPacket]? {
        guard let result = prefix(batch), result.consumed == batch.count else { return nil }
        return result.packets
    }

    private static func prefix(_ batch: UnsafeRawBufferPointer) -> (packets: [NEPacket], consumed: Int)? {
        var packets: [NEPacket] = []
        var offset = 0
        while batch.count - offset >= 2 {
            let length = Int(batch[offset]) << 8 | Int(batch[offset + 1])
            guard length >= 20 else { return nil }
            guard length <= batch.count - offset - 2 else { break }
            offset += 2
            let family: sa_family_t
            switch batch[offset] >> 4 {
            case 4: family = sa_family_t(AF_INET)
            case 6 where length >= 40: family = sa_family_t(AF_INET6)
            default: return nil
            }
            let data = Data(bytes: batch.baseAddress!.advanced(by: offset), count: length)
            packets.append(NEPacket(data: data, protocolFamily: family))
            offset += length
        }
        return (packets, offset)
    }

    // Preserve a trailing partial frame in the same bounded scratch buffer.
    // Returned NEPackets own their data, so the storage is reusable immediately.
    struct Stream {
        private var storage = [UInt8](repeating: 0, count: capacity)
        private(set) var buffered = 0

        mutating func receive(_ read: (UnsafeMutableRawBufferPointer) -> Int) -> [NEPacket]? {
            let start = buffered
            let result = storage.withUnsafeMutableBytes { buffer -> ([NEPacket], Int)? in
                let tail = UnsafeMutableRawBufferPointer(rebasing: buffer[start...])
                let n = read(tail)
                guard n > 0, n <= tail.count else { return nil }
                let count = start + n
                let bytes = UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(buffer).prefix(count))
                guard let result = PacketBatch.prefix(bytes) else { return nil }
                let remaining = count - result.consumed
                if remaining > 0, result.consumed > 0, let base = buffer.baseAddress {
                    memmove(base, base.advanced(by: result.consumed), remaining)
                }
                return (result.packets, remaining)
            }
            guard let (packets, remaining) = result else { return nil }
            buffered = remaining
            return packets
        }
    }
}
