import SwiftUI
import UIKit

/// Thanh hiển thị và chuyển đổi nhanh các container con ngay dưới banner ứng dụng
struct LCAppContainersBar: View {
    @ObservedObject var app: LCAppModel
    var onLaunch: ((LCContainer) -> Void)? = nil
    var onOpenSettings: (() -> Void)? = nil

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // Biểu tượng Containers
                HStack(spacing: 4) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Text("Containers:")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                .padding(.leading, 6)

                // Danh sách các container
                ForEach(app.uiContainers, id: \.self) { container in
                    let isSelected = container == app.uiSelectedContainer
                    HStack(spacing: 6) {
                        // Nút chọn container
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                app.uiSelectedContainer = container
                            }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            HStack(spacing: 5) {
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundColor(.white)
                                } else {
                                    Image(systemName: "circle")
                                        .font(.system(size: 10))
                                        .foregroundColor(.secondary)
                                }

                                Text(displayContainerName(container))
                                    .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                                    .foregroundColor(isSelected ? .white : .primary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)

                        // Nút mở nhanh container này
                        Button {
                            app.uiSelectedContainer = container
                            onLaunch?(container)
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.system(size: 8))
                                .foregroundColor(isSelected ? .white : Color.accentColor)
                                .padding(4)
                                .background(isSelected ? Color.white.opacity(0.25) : Color.accentColor.opacity(0.12))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, 8)
                    .padding(.trailing, 6)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(isSelected ? Color.accentColor : Color(UIColor.secondarySystemBackground))
                    )
                    .overlay(
                        Capsule()
                            .stroke(isSelected ? Color.clear : Color.gray.opacity(0.2), lineWidth: 1)
                    )
                    .contextMenu {
                        Button {
                            app.uiSelectedContainer = container
                            onLaunch?(container)
                        } label: {
                            Label("Chạy với container này", systemImage: "play.fill")
                        }

                        Button {
                            UIPasteboard.general.string = container.folderName
                        } label: {
                            Label("Sao chép Folder UUID", systemImage: "doc.on.doc")
                        }

                        if let onOpenSettings {
                            Button {
                                onOpenSettings()
                            } label: {
                                Label("Quản lý Containers...", systemImage: "gear")
                            }
                        }
                    }
                }

                // Nút thêm/quản lý containers
                if let onOpenSettings {
                    Button {
                        onOpenSettings()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.secondary)
                            .padding(6)
                            .background(Color(UIColor.secondarySystemBackground))
                            .clipShape(Circle())
                            .overlay(
                                Circle()
                                    .stroke(Color.gray.opacity(0.2), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                }
            }
            .padding(.vertical, 2)
        }
        .padding(.horizontal, 2)
    }

    private func displayContainerName(_ container: LCContainer) -> String {
        let name = container.name
        // Nếu tên là UUID dài, hiển thị Gốc (1)
        if UUID(uuidString: name) != nil || (name.count > 20 && name.contains("-")) {
            return "Gốc (1)"
        }
        return name
    }
}
