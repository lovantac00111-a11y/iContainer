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

    private func providerIdentifier() throws -> String {
        guard let pluginsURL = Bundle.main.builtInPlugInsURL,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: pluginsURL, includingPropertiesForKeys: nil),
              let provider = urls.compactMap({ Bundle(url: $0) }).first(where: {
                  $0.bundleURL.lastPathComponent == "iContainerTunnel.appex"
              }),
              let identifier = provider.bundleIdentifier else {
            throw NSError(domain: "LCLocalVPN", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Bản cài đặt thiếu iContainerTunnel.appex. Hãy ký và cài IPA có đầy đủ extension VPN."
            ])
        }
        return identifier
    }

    private func loadManager() async throws {
        let identifier = try providerIdentifier()
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        manager = managers.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == identifier
        }
    }

    private func describe(_ error: Error) -> String {
        let nsError = error as NSError
        return "\(error.localizedDescription) (\(nsError.domain), mã \(nsError.code)). Nếu iOS từ chối quyền VPN, kiểm tra quyền packet-tunnel-provider trong chữ ký và provisioning profile của app cùng extension."
    }

    func reload() async {
        do {
            try await loadManager()
            lastError = nil
            updateStatus()
        } catch {
            lastError = describe(error)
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
        await configure(startTunnel: true)
    }

    func configure(startTunnel: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        lastError = nil
        do {
            try await loadManager()
            let currentManager = manager ?? NETunnelProviderManager()
            let proto = currentManager.protocolConfiguration as? NETunnelProviderProtocol ?? NETunnelProviderProtocol()
            proto.providerBundleIdentifier = try providerIdentifier()
            proto.serverAddress = "LiveContainer Local VPN"
            if proto.providerConfiguration == nil {
                proto.providerConfiguration = ["interfaceIP": "10.7.0.0", "peerIP": "10.7.0.1"]
            }
            currentManager.protocolConfiguration = proto
            currentManager.localizedDescription = "LiveContainer Local VPN"
            currentManager.isEnabled = true
            try await currentManager.saveToPreferences()
            try await currentManager.loadFromPreferences()
            manager = currentManager
            if startTunnel {
                try currentManager.connection.startVPNTunnel(options: nil)
            }
            updateStatus()
        } catch {
            lastError = "Không thể cấu hình hoặc khởi động VPN: " + describe(error)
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
                    VStack(alignment: .leading, spacing: 4) {
                        Text(error)
                            .foregroundColor(.red)
                            .font(.footnote)
                        if error.contains("mã 5") || error.contains("permission denied") {
                            Text("⚠️ Lưu ý: Tài khoản Apple miễn phí (Free Apple ID) bị iOS chặn quyền Network Extension nên không thể lưu cấu hình VPN trực tiếp trong app. Hãy xem giải pháp LocalDevVPN từ App Store ở bên dưới.")
                                .font(.caption)
                                .foregroundColor(.orange)
                        }
                    }
                }
                Button("Tạo / cập nhật cấu hình VPN") {
                    Task { await vpn.configure() }
                }
                .disabled(vpn.busy || vpn.connected)
                Button(vpn.connected ? "Ngắt Local VPN" : "Bật Local VPN") {
                    if vpn.connected {
                        vpn.disconnect()
                    } else {
                        Task { await vpn.connect() }
                    }
                }
                .disabled(vpn.busy)
            } header: {
                Text("LocalDevVPN tích hợp (Yêu cầu Apple Dev trả phí)")
            } footer: {
                Text("Dành cho tài khoản Apple Developer có cấp quyền Network Extension packet-tunnel-provider.")
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Đây là phương pháp chuẩn được SideStore và repo sidestore-auto-refresh sử dụng để vượt qua giới hạn của tài khoản Apple miễn phí:")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    if let appStoreURL = URL(string: "https://apps.apple.com/app/localdevvpn/id6738554763") {
                        Link(destination: appStoreURL) {
                            HStack {
                                Image(systemName: "arrow.down.app.fill")
                                Text("Tải LocalDevVPN trên App Store")
                                Spacer()
                                Image(systemName: "arrow.up.forward.app")
                            }
                            .font(.body.weight(.medium))
                        }
                    }

                    Divider()

                    Text("Hướng dẫn cấu hình từng bước:")
                        .font(.caption.bold())

                    VStack(alignment: .leading, spacing: 4) {
                        Text("1. Kết nối Wi-Fi trên iPhone (Vào Cài đặt > Wi-Fi > chữ ⓘ để xem IP hiện tại, ví dụ 192.168.1.15).")
                        Text("2. Mở ứng dụng LocalDevVPN vừa tải từ App Store.")
                        Text("3. Vào Settings > Network Configuration.")
                        Text("4. Điền 2 địa chỉ IP chưa dùng cùng dải Wi-Fi (kèm /32):\n   • Tunnel IP: 192.168.1.200/32\n   • Device IP: 192.168.1.201/32")
                        Text("5. Bật tuỳ chọn 'Allow Intermediate Addresses'.")
                        Text("6. Nhấn Done > Save & Apply, sau đó gạt bật VPN.")
                        Text("7. Mở SideStore và bấm Refresh! Chứng chỉ sẽ được làm mới tự động trên máy.")
                    }
                    .font(.caption2)
                    .foregroundColor(.secondary)
                }
            } header: {
                Text("Giải pháp cho tài khoản miễn phí (Khuyên dùng)")
            }

            Section {
                Text("Sau khi VPN kết nối (qua app LocalDevVPN hoặc VPN tích hợp), sử dụng chức năng Refresh tích hợp sẵn của SideStore.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } header: {
                Text("Làm mới ứng dụng (SideStore)")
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
