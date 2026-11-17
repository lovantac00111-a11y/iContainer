// iContainer local-only packet tunnel.
// Architecture inspired by LocalDevVPN / StosVPN.
// See THIRD_PARTY_NOTICES.md for attribution and terms.

import Foundation
import NetworkExtension
import Darwin

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var running = false

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        // LocalDevVPN-compatible address pair. Do not route general Internet traffic.
        // Match the peer address configured in SideStore if it differs from defaults.
        let proto = protocolConfiguration as? NETunnelProviderProtocol
        let configuration = proto?.providerConfiguration ?? [:]
        let interfaceIP = configuration["interfaceIP"] as? String ?? "10.7.0.0"
        let peerIP = configuration["peerIP"] as? String ?? "10.7.0.1"

        let ipv4 = NEIPv4Settings(addresses: [interfaceIP], subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: peerIP, subnetMask: "255.255.255.255")]
        ipv4.excludedRoutes = [.default()]
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: peerIP)
        settings.ipv4Settings = ipv4

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else {
                completionHandler(NSError(domain: "iContainerTunnel", code: 1))
                return
            }
            if error == nil {
                self.running = true
                self.forwardLoopbackPackets()
            }
            completionHandler(error)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        running = false
        completionHandler()
    }

    private func forwardLoopbackPackets() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, self.running else { return }
            var output = packets
            for index in output.indices where index < protocols.count && protocols[index].int32Value == AF_INET {
                guard output[index].count >= 20 else { continue }
                output[index].withUnsafeMutableBytes { raw in
                    guard let bytes = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    guard bytes[0] >> 4 == 4 else { return }
                    let headerLength = Int(bytes[0] & 0x0F) * 4
                    guard headerLength >= 20 && raw.count >= headerLength else { return }
                    // Swap IPv4 source and destination for a local-only loopback tunnel.
                    // The IPv4 header and pseudoheader checksums are invariant under a swap.
                    for offset in 0..<4 {
                        let temp = bytes[12 + offset]
                        bytes[12 + offset] = bytes[16 + offset]
                        bytes[16 + offset] = temp
                    }
                }
            }
            self.packetFlow.writePackets(output, withProtocols: protocols)
            self.forwardLoopbackPackets()
        }
    }
}
