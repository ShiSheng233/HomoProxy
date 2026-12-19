import Foundation
import NetworkExtension

// Internal packet framing only. Management messages use HP_TunnelCommand
// and HP_TunnelReply. Each data frame starts with its network-order IP length.
enum PacketBatch {
    static let capacity = 512 * 1024

    static func submit(_ packets: [Data], send: (inout Data) -> Bool) -> Bool {
        var batch = Data()
        for packet in packets {
            let n = packet.count
            guard n > 0, n <= Int(UInt16.max) else { return false }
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
        var packets: [NEPacket] = []
        var offset = 0
        while offset < batch.count {
            guard batch.count - offset >= 2 else { return nil }
            let length = Int(batch[offset]) << 8 | Int(batch[offset + 1])
            offset += 2
            guard length >= 20, length <= batch.count - offset else { return nil }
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
        return packets
    }
}
