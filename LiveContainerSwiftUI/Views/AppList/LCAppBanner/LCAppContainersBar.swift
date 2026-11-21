import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Thanh hiển thị và chuyển đổi nhanh các container con ở dạng lưới (Grid) ngay dưới banner ứng dụng
struct LCAppContainersBar: View {
    @ObservedObject var app: LCAppModel
    var onLaunch: ((LCContainer) -> Void)? = nil
    var onOpenSettings: (() -> Void)? = nil

    @State private var renamingContainer: LCContainer? = nil
    @State private var newNameText: String = ""
    @State private var showRenameAlert: Bool = false
    @State private var draggedContainer: LCContainer?
    @State private var renameError: String?

    // Cột lưới linh hoạt: tự động chia 3 hoặc 4 cột tùy kích thước màn hình
    // Giúp hiển thị tất cả các container cùng lúc mà không cần cuộn ngang
    private let columns = [
        GridItem(.adaptive(minimum: 74, maximum: 140), spacing: 6)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Tiêu đề thanh containers
            HStack {
                HStack(spacing: 4) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Text("Containers (\(app.uiContainers.count)):")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                }

                Spacer()

                if let onOpenSettings {
                    Button {
                        onOpenSettings()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 11))
                            Text("Thêm")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundColor(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 2)

            // Dạng lưới (Grid): hiển thị toàn bộ container trên nhiều dòng
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(app.uiContainers, id: \.self) { container in
                    let isSelected = container == app.uiSelectedContainer
                    HStack(spacing: 4) {
                        // Nút chọn container
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                app.uiSelectedContainer = container
                            }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            HStack(spacing: 4) {
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundColor(.white)
                                } else {
                                    Image(systemName: "circle")
                                        .font(.system(size: 9))
                                        .foregroundColor(.secondary)
                                }

                                Text(displayContainerName(container))
                                    .font(.system(size: 11, weight: isSelected ? .bold : .medium))
                                    .foregroundColor(isSelected ? .white : .primary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)

                        // Nút mở nhanh container này
                        Button {
                            app.uiSelectedContainer = container
                            onLaunch?(container)
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.system(size: 7))
                                .foregroundColor(isSelected ? .white : Color.accentColor)
                                .padding(3)
                                .background(isSelected ? Color.white.opacity(0.25) : Color.accentColor.opacity(0.12))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, 7)
                    .padding(.trailing, 4)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isSelected ? Color.accentColor : Color(UIColor.secondarySystemBackground))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(isSelected ? Color.clear : Color.gray.opacity(0.2), lineWidth: 1)
                    )
                    .onDrag {
                        draggedContainer = container
                        let provider = NSItemProvider()
                        let identifier = Data(container.folderName.utf8)
                        provider.registerDataRepresentation(forTypeIdentifier: LCContainerOrderDrop.type.identifier, visibility: .ownProcess) { completion in
                            completion(identifier, nil)
                            return nil
                        }
                        return provider
                    }
                    .onDrop(of: [LCContainerOrderDrop.type], delegate: LCContainerOrderDrop(app: app, target: container, dragged: $draggedContainer))
                    .contextMenu {
                        Button {
                            renamingContainer = container
                            if UUID(uuidString: container.name) != nil || (container.name.count > 20 && container.name.contains("-")) {
                                newNameText = ""
                            } else {
                                newNameText = container.name
                            }
                            showRenameAlert = true
                        } label: {
                            Label("Đổi tên container", systemImage: "pencil")
                        }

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
            }
            .onDrop(of: [LCContainerOrderDrop.type], delegate: LCContainerOrderDrop(app: app, target: nil, dragged: $draggedContainer))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground).opacity(0.5))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.gray.opacity(0.15), lineWidth: 0.5)
        )
        .alert("Đổi tên Container", isPresented: $showRenameAlert) {
            TextField("Nhập tên mới (ví dụ: Acc Chính, Farm 1...)", text: $newNameText)
            Button("Hủy", role: .cancel) {}
            Button("Lưu") {
                if let container = renamingContainer {
                    saveRenamedContainer(container: container, newName: newNameText)
                }
            }
        } message: {
            Text("Tên này sẽ được hiển thị trên các ô trong lưới Containers.")
        }
        .alert("Không thể đổi tên", isPresented: Binding(get: { renameError != nil }, set: { if !$0 { renameError = nil } })) {
            Button("Đóng", role: .cancel) { renameError = nil }
        } message: {
            Text(renameError ?? "")
        }
    }

    private func displayContainerName(_ container: LCContainer) -> String {
        let name = container.name
        // Nếu tên là UUID dài do hệ thống tự sinh ban đầu, hiển thị Gốc (1)
        if UUID(uuidString: name) != nil || (name.count > 20 && name.contains("-")) {
            return "Gốc (1)"
        }
        return name
    }

    private func saveRenamedContainer(container: LCContainer, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let previousName = container.name
        do {
            try LCContainerIdentity.validateName(trimmed, existing: app.uiContainers.filter { $0 !== container }.map(\.name))
            guard app.uiContainers.filter({ $0.folderName.caseInsensitiveCompare(container.folderName) == .orderedSame }).count == 1 else {
                throw LCContainerIdentity.error("Có nhiều mục dùng cùng Folder UUID. Không ghi đè metadata của thư mục đang dùng chung.")
            }
            container.reloadInfoPlist()
            let groupId = container.keychainGroupId
            guard groupId > 0, groupId < SharedModel.keychainAccessGroupCount,
                  let bundleId = app.appInfo.bundleIdentifier() else {
                throw LCContainerIdentity.error("Không đọc được định danh/Keychain hiện tại. Đã giữ nguyên dữ liệu, không gán về nhóm dùng chung.")
            }
            container.name = trimmed
            try container.writeLCContainerInfoPlist(appIdentifier: bundleId, keychainGroupId: groupId)
            app.appInfo.containers = app.uiContainers
            app.objectWillChange.send()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } catch {
            container.name = previousName
            renameError = error.localizedDescription
        }
    }
}

private struct LCContainerOrderDrop: DropDelegate {
    static let type = UTType(exportedAs: "com.livecontainer.container-order", conformingTo: .data)
    let app: LCAppModel
    let target: LCContainer?
    @Binding var dragged: LCContainer?

    func validateDrop(info: DropInfo) -> Bool {
        dragged != nil && info.hasItemsConforming(to: [Self.type])
    }

    func dropEntered(info: DropInfo) {
        guard validateDrop(info: info), let source = dragged, let target, source !== target,
              let from = app.uiContainers.firstIndex(where: { $0 === source }),
              let to = app.uiContainers.firstIndex(where: { $0 === target }) else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            app.uiContainers.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
        // Save each completed hover move, including when the drag ends outside the grid.
        app.appInfo.containers = app.uiContainers
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        validateDrop(info: info) ? DropProposal(operation: .move) : nil
    }

    func performDrop(info: DropInfo) -> Bool {
        guard validateDrop(info: info) else { return false }
        dragged = nil
        return true
    }
}
