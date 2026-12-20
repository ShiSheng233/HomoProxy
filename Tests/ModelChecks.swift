import Foundation

@main enum ModelChecks {
    static func main() throws {
        var n = 0
        func expect(_ test: @autoclosure () -> Bool, _ label: String) {
            precondition(test(), label)
            n += 1
        }
        for bad in ["ff:ff:ff:ff:ff:ff", "00:00:00:00:00:00", "01:02:03:04:05:06", "aa::bb:cc:dd:ee", "aabbccdd", "00:aa:zz:11:22:33", "02-aa:bc:de:ff:00"] {
            expect(HardwareAddress.canonical(bad) == nil, bad)
        }
        for text in ["02-AA-BC-DE-FF-00", "02aa.bcde.ff00", "02aabcdeff00", "02:aa:bc:de:ff:00"] {
            expect(HardwareAddress.canonical(text) == "02:aa:bc:de:ff:00", text)
        }
        let v = VendorIndex("00aabb\tA\n00aabbc\tB\n00aabbcdd\tC\n02aabb\tPrivate\n")
        expect(v.vendor("00:aa:bb:cd:df:00") == "C", "MA-S wins")
        expect(v.vendor("00:aa:bb:c2:df:00") == "B", "MA-M wins")
        expect(v.vendor("00:aa:bb:12:df:00") == "A", "MA-L")
        expect(v.vendor("02:aa:bb:12:df:00").contains("私有"), "private")
        let base = GatewaySettings(port:"en7", host:"192.168.1.10",router:"192.168.1.1",vm:"192.168.1.2",dns:"192.168.1.1",first:"192.168.1.50",last:"192.168.1.100")
        _ = try base.validated()
        for ip in [base.router,base.host,"192.168.1.255","192.168.1.0","192.168.2.1","192.168.1.000","1..1.1","-1.22.33.44"] {
            var copy = base
            copy.vm = ip
            expect((try? copy.validated()) == nil, ip)
        }
        var copy = base
        copy.dns = copy.vm
        expect((try? copy.validated()) == nil, "unmanaged DNS cannot depend on VM")
        for ip in ["127.0.0.1","169.254.1.1","192.168.1.0","192.168.1.255","0.0.0.0"] {
            copy = base
            copy.dns = ip
            expect((try? copy.validated()) == nil, "invalid DNS \(ip)")
        }
        let withInbound = try ProxyProfile(#"{"outbounds":[{"type":"direct","tag":"direct"}],"inbounds":[{"type":"tun"}]}"#)
        expect(withInbound.json.contains("inbounds"), "preserve original inbound")
        expect(!withInbound.effectiveJSON.contains("inbounds"), "managed inbound must not reach the engine")
        let mac = "00:aa:bb:cd:df:00"
        copy = base
        copy.devices[mac] = Policy(fixed:base.router)
        expect((try? copy.validated()) == nil, "router reservation")
        copy.devices[mac] = Policy(managed:true, outbound:"node")
        let profile = try ProxyProfile(ProxyProfile.direct)
        expect((try? profile.validateReferences(copy)) == nil, "missing node")
        expect((try? ProxyProfile("{}").tags) == ["direct"], "empty local profile uses direct")
        expect((try? ProfileReview.validateSubscription("{}")) == nil, "empty subscription must not replace a profile")
        let decoded = try JSONDecoder().decode(GatewaySettings.self, from: JSONEncoder().encode(copy))
        expect(decoded == copy, "JSON round trip")
        expect(DeviceRecord(mac:mac).routeSummary(Policy(managed:true)) == "等待重新连接", "pending ACK")
        expect(DeviceRecord(mac:mac,granted:true,seen4:true).routeSummary(Policy(managed:true,outbound:"A")) == "A", "flow seen")
        print("Passed \(n) model checks")
    }
}
