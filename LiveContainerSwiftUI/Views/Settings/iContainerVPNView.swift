import Combine
import Foundation
import NetworkExtension
import SwiftUI

/// Controls only LiveContainer's own Packet Tunnel Provider.
/// System signing must include NetworkExtension for this to work on an iPhone.
@MainActor
final class LCLocalVPNController: ObservableObject {
    @Published var statusText = "Chưa kiểm tra VPN"
    @Published var connected = false
    @Published var busy = false
    @Published var lastError: String?

    private var manager: NETunnelProviderManager?

    private var providerID: String {
        (Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer") + ".TunnelProv"
    }

    func reload() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = managers.first { candidate in
                (candidate.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier == providerID
            }
            updateStatus()
        } catch {
            lastError = error.localizedDescription
            statusText = "Không thể đọc cấu hình VPN"
        }
    }

    func updateStatus() {
        guard let currentManager = manager else {
            connected = false
            statusText = "Chưa tạo cấu hình VPN"
            return
        }
        switch currentManager.connection.status {
        case .connected:
            connected = true
            statusText = "VPN đã kết nối"
        case .connecting, .reasserting:
            connected = false
            statusText = "VPN đang kết nối"
        case .disconnecting:
            connected = false
            statusText = "VPN đang ngắt"
        case .disconnected, .invalid:
            connected = false
            statusText = "VPN đã ngắt"
        @unknown default:
            connected = false
            statusText = "Trạng thái VPN không xác định"
        }
    }

    func connect() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        lastError = nil
        do {
            if manager == nil { await reload() }
            if manager == nil {
                let created = NETunnelProviderManager()
                let proto = NETunnelProviderProtocol()
                proto.providerBundleIdentifier = providerID
                proto.serverAddress = "LiveContainer Local VPN"
                proto.providerConfiguration = ["interfaceIP": "10.7.0.0" as NSString, "peerIP": "10.7.0.1" as NSString] as [String: Any]
                created.protocolConfiguration = proto
                created.localizedDescription = "LiveContainer Local VPN"
                created.isEnabled = true
                // The first save prompts for iOS VPN configuration permission.
                try await created.saveToPreferences()
                try await created.loadFromPreferences()
                manager = created
            }
            guard let currentManager = manager else { return }
            try currentManager.connection.startVPNTunnel(options: nil)
            updateStatus()
        } catch {
            lastError = "VPN không thể khởi động: " + error.localizedDescription
            updateStatus()
        }
    }

    func disconnect() {
        manager?.connection.stopVPNTunnel()
        updateStatus()
    }
}

// Backwards compatibility alias
typealias IContainerVPNController = LCLocalVPNController

struct LCLocalVPNView: View {
    @StateObject private var vpn = LCLocalVPNController()

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Trạng thái")
                    Spacer()
                    Text(vpn.statusText)
                        .foregroundColor(.secondary)
                }
                if let error = vpn.lastError {
                    Text(error)
                        .foregroundColor(.red)
                        .font(.footnote)
                }
                Button(vpn.connected ? "Ngắt Local VPN" : "Bật Local VPN") {
                    if vpn.connected {
                        vpn.disconnect()
                    } else {
                        Task { await vpn.connect() }
                    }
                }
                .disabled(vpn.busy)
            } header: {
                Text("LocalDevVPN tích hợp")
            } footer: {
                Text("Yêu cầu Network Extension entitlement hợp lệ trên cả LiveContainer và Tunnel Provider. Lần đầu iOS sẽ hỏi quyền cấu hình VPN. Không tự tắt VPN của ứng dụng khác.")
            }

            Section {
                Text("Sau khi VPN kết nối, sử dụng chức năng Refresh tích hợp sẵn của SideStore. Kết nối VPN không tự đảm bảo Refresh thành công.")
            } header: {
                Text("SideStore")
            }
        }
        .navigationTitle("LiveContainer Local VPN")
        .task { await vpn.reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name.NEVPNStatusDidChange)) { _ in
            vpn.updateStatus()
        }
    }
}

// Backwards compatibility alias
typealias IContainerVPNView = LCLocalVPNView
