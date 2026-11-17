import Foundation
import NetworkExtension
import SwiftUI

/// Controls only iContainer's own Packet Tunnel Provider.
/// System signing must include NetworkExtension for this to work on an iPhone.
@MainActor
final class IContainerVPNController: ObservableObject {
    @Published var statusText = "Chưa kiểm tra VPN"
    @Published var connected = false
    @Published var busy = false
    @Published var lastError: String?

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    private var providerID: String {
        (Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer") + ".TunnelProv"
    }

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateStatus() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func loadAll() async throws -> [NETunnelProviderManager] {
        try await withCheckedThrowingContinuation { continuation in
            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: managers ?? []) }
            }
        }
    }

    private func save(_ target: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            target.saveToPreferences { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    private func load(_ target: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            target.loadFromPreferences { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    func reload() async {
        do {
            manager = try await loadAll().first { candidate in
                (candidate.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier == providerID
            }
            updateStatus()
        } catch {
            lastError = error.localizedDescription
            statusText = "Không thể đọc cấu hình VPN"
        }
    }

    private func updateStatus() {
        guard let manager else {
            connected = false
            statusText = "Chưa tạo cấu hình VPN"
            return
        }
        switch manager.connection.status {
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
                proto.serverAddress = "iContainer Local VPN"
                proto.providerConfiguration = ["interfaceIP": "10.7.0.0", "peerIP": "10.7.0.1"]
                created.protocolConfiguration = proto
                created.localizedDescription = "iContainer Local VPN"
                created.isEnabled = true
                // The first save prompts for iOS VPN configuration permission.
                try await save(created)
                try await load(created)
                manager = created
            }
            guard let manager else { return }
            try manager.connection.startVPNTunnel()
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

struct IContainerVPNView: View {
    @StateObject private var vpn = IContainerVPNController()

    var body: some View {
        Form {
            Section("LocalDevVPN tích hợp") {
                HStack {
                    Text("Trạng thái")
                    Spacer()
                    Text(vpn.statusText).foregroundStyle(.secondary)
                }
                if let error = vpn.lastError {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
                Button(vpn.connected ? "Ngắt Local VPN" : "Bật Local VPN") {
                    if vpn.connected { vpn.disconnect() }
                    else { Task { await vpn.connect() } }
                }
                .disabled(vpn.busy)
            } footer: {
                Text("Yêu cầu Network Extension entitlement hợp lệ trên cả iContainer và Tunnel Provider. Lần đầu iOS sẽ hỏi quyền cấu hình VPN. Không tự tắt VPN của ứng dụng khác.")
            }
            Section("SideStore") {
                Text("Sau khi VPN kết nối, sử dụng chức năng Refresh tích hợp sẵn của SideStore. Kết nối VPN không tự đảm bảo Refresh thành công.")
            }
        }
        .navigationTitle("iContainer Local VPN")
        .task { await vpn.reload() }
    }
}
