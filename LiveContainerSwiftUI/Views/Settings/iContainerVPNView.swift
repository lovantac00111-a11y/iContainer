import Foundation
import SwiftUI
import UIKit

/// View cung cấp hướng dẫn và điều khiển tính năng Tự động làm mới (Auto-Refresh)
/// dựa trên kiến trúc SideStore CoreDevice + LocalDevVPN (từ NRG-Wardog/sidestore-auto-refresh).
struct LCAutoRefreshView: View {
    @State private var showingCopiedAlert = false
    @State private var copiedText = ""

    private let appStoreLocalDevVPNURL = URL(string: "https://apps.apple.com/app/localdevvpn/id6755608044")!
    private let sideStoreSchemeURL = URL(string: "sidestore://")!
    private let sideStoreBackupSchemeURL = URL(string: "sidestore-com.kdt.livecontainer://")!
    private let defaultAnisetteURL = "https://mac-ani.jkcoxson.com"

    var body: some View {
        Form {
            // MARK: - Giới thiệu
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.system(size: 32))
                            .foregroundColor(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("SideStore Auto-Refresh")
                                .font(.headline)
                            Text("Tự động gia hạn chứng chỉ 7 ngày không cần PC")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    Text("Hệ thống sử dụng cơ chế CoreDevice qua đường truyền cục bộ LocalDevVPN (App Store). Bạn có thể lên lịch làm mới ứng dụng hoàn toàn tự động trực tiếp trên iPhone.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            } header: {
                Text("Tổng quan")
            }

            // MARK: - Thao tác nhanh
            Section {
                Button {
                    openSideStore()
                } label: {
                    HStack {
                        Image(systemName: "arrow.up.forward.app.fill")
                            .foregroundColor(.purple)
                        Text("Mở SideStore tích hợp")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Link(destination: appStoreLocalDevVPNURL) {
                    HStack {
                        Image(systemName: "arrow.down.app.fill")
                            .foregroundColor(.blue)
                        Text("Tải LocalDevVPN trên App Store")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "arrow.up.forward.app")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    HStack {
                        Image(systemName: "gearshape.fill")
                            .foregroundColor(.gray)
                        Text("Mở Cài đặt hệ thống (Wi-Fi / Quyền)")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("Thao tác nhanh")
            } footer: {
                Text("LocalDevVPN là ứng dụng chính thức từ App Store (Coxson Engineering LLC) có sẵn quyền VPN từ Apple, giải quyết triệt để lỗi cấp quyền khi dùng tài khoản Apple miễn phí.")
            }

            // MARK: - Hướng dẫn 3 bước
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    StepRow(
                        number: "1",
                        title: "Cài đặt và cấu hình LocalDevVPN",
                        details: """
                        • Tải LocalDevVPN từ App Store (miễn phí).
                        • Kết nối Wi-Fi trên iPhone (vào Cài đặt > Wi-Fi > chữ ⓘ để xem IP hiện tại, ví dụ: 192.168.1.15).
                        • Mở app LocalDevVPN > Settings > Network Configuration:
                          - Tunnel IP: 192.168.1.200/32
                          - Device IP: 192.168.1.201/32
                          (chọn 2 IP chưa dùng cùng dải Wi-Fi, thêm đuôi /32)
                          - Bật "Allow Intermediate Addresses"
                        • Nhấn Done > Save & Apply.
                        """
                    )

                    Divider()

                    StepRow(
                        number: "2",
                        title: "Bật VPN trên LocalDevVPN",
                        details: """
                        • Gạt công tắc bật VPN trong ứng dụng LocalDevVPN.
                        • Lần đầu iOS sẽ hiển thị hộp thoại yêu cầu cấp quyền VPN, hãy nhập mật mã máy / Face ID để đồng ý.
                        • Khi trên thanh trạng thái xuất hiện biểu tượng VPN là đã sẵn sàng.
                        """
                    )

                    Divider()

                    StepRow(
                        number: "3",
                        title: "Đăng nhập và bật Tự động làm mới",
                        details: """
                        • Mở SideStore (bấm nút Mở SideStore ở trên).
                        • Vào Settings > Account and Signing > Đăng nhập tài khoản Apple ID bạn đã dùng để ký app.
                        • Nếu cần Anisette Server, sử dụng máy chủ: \(defaultAnisetteURL).
                        • Vào tab Refresh > bấm thử "Refresh All" lần đầu để xác nhận thành công.
                        • Bật "Automatic Refresh" và chọn lịch: 6 tiếng, mỗi ngày, hoặc mỗi tuần.
                        """
                    )
                }
                .padding(.vertical, 4)
            } header: {
                Text("Hướng dẫn thiết lập chuẩn (3 bước)")
            }

            // MARK: - Anisette Server
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Anisette Server khuyên dùng:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(defaultAnisetteURL)
                            .font(.system(.footnote, design: .monospaced))
                    }
                    Spacer()
                    Button("Sao chép") {
                        UIPasteboard.general.string = defaultAnisetteURL
                        copiedText = defaultAnisetteURL
                        showingCopiedAlert = true
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
            } header: {
                Text("Máy chủ xác thực Anisette")
            } footer: {
                Text("Máy chủ Anisette được cung cấp công khai bởi cộng đồng SideStore để tạo chữ ký xác thực mà không cần thiết bị Mac bên cạnh.")
            }

            // MARK: - Lưu ý quan trọng
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    bulletPoint("Wi-Fi:", "Auto-refresh chỉ chạy khi iPhone đang kết nối mạng Wi-Fi đã cấu hình.")
                    bulletPoint("Làm mới trong nền:", "Hãy đảm bảo tính năng 'Làm mới ứng dụng trong nền' (Background App Refresh) đã được BẬT cho cả LiveContainer và SideStore.")
                    bulletPoint("Khi đổi mạng Wi-Fi:", "Nếu chuyển sang dải mạng Wi-Fi khác (ví dụ từ nhà sang cơ quan), chỉ cần vào lại LocalDevVPN cập nhật lại 2 địa chỉ IP cùng dải mới.")
                }
                .font(.caption)
                .foregroundColor(.secondary)
            } header: {
                Text("Lưu ý quan trọng")
            }
        }
        .navigationTitle("Tự động làm mới")
        .alert("Đã sao chép vào bộ nhớ tạm", isPresented: $showingCopiedAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(copiedText)
        }
    }

    private func openSideStore() {
        if UIApplication.shared.canOpenURL(sideStoreSchemeURL) {
            UIApplication.shared.open(sideStoreSchemeURL)
        } else if UIApplication.shared.canOpenURL(sideStoreBackupSchemeURL) {
            UIApplication.shared.open(sideStoreBackupSchemeURL)
        } else {
            // Mở thông qua URL scheme cài đặt hoặc thông báo
            if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(settingsURL)
            }
        }
    }

    @ViewBuilder
    private func bulletPoint(_ title: String, _ desc: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•")
                .bold()
            Text("**\(title)** \(desc)")
        }
    }
}

private struct StepRow: View {
    let number: String
    let title: String
    let details: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.blue)
                    .frame(width: 24, height: 24)
                Text(number)
                    .font(.caption2.bold())
                    .foregroundColor(.white)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.footnote.bold())
                Text(details)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }
}

// MARK: - Backwards Compatibility Aliases
typealias LCLocalVPNView = LCAutoRefreshView
typealias IContainerVPNView = LCAutoRefreshView
