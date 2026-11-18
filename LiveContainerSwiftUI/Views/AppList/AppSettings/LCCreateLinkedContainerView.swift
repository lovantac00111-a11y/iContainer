//
//  LCCreateLinkedContainerView.swift
//  LiveContainerSwiftUI
//
//  Created on 2026/11/17.
//

import SwiftUI

protocol LCCreateLinkedContainerDelegate {
    func createLinkedContainer(source: LCContainer, displayName: String, mode: Int, antLegionResourcesOnly: Bool) async
}

struct LCCreateLinkedContainerView: View {
    @Binding var isPresent: Bool
    let containers: [LCContainer]
    let delegate: LCCreateLinkedContainerDelegate
    
    @State private var selectedSourceIndex: Int = 0
    @State private var newContainerName: String = ""
    @State private var creationMode: Int = 0 // 0: APFS Clone (0 MB, 100% native game support), 1: Symlink
    
    @State private var antLegionResourcesOnly = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Picker("lc.container.mode".loc, selection: $creationMode) {
                        Text("lc.container.modeClone".loc).tag(0)
                        Text("lc.container.modeSymlink".loc).tag(1)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("lc.container.modeHeader".loc)
                } footer: {
                    if creationMode == 0 {
                        Text("lc.container.modeCloneDesc".loc)
                    } else {
                        Text("lc.container.modeSymlinkDesc".loc)
                    }
                }
                
                Section {
                    if containers.isEmpty {
                        Text("lc.container.selectUnused.noUnused".loc)
                            .foregroundColor(.secondary)
                    } else {
                        Picker("lc.container.sourceContainer".loc, selection: $selectedSourceIndex) {
                            ForEach(containers.indices, id: \.self) { index in
                                Text(containers[index].name).tag(index)
                            }
                        }
                    }
                } header: {
                    Text("lc.container.sourceContainerHeader".loc)
                }
                
                Section {
                    Toggle("Ant Legion — chỉ lấy tài nguyên", isOn: $antLegionResourcesOnly)
                } footer: {
                    if creationMode == 1 && !antLegionResourcesOnly {
                        Text("Symlink cần bật ‘Chỉ lấy tài nguyên’. Liên kết toàn bộ dữ liệu sẽ dùng chung cả phiên đăng nhập.")
                            .foregroundColor(.red)
                    } else {
                        Text("Dùng các thư mục tài nguyên Ant Legion. Container mới có dữ liệu đăng nhập riêng; game có thể tải thêm tài nguyên.")
                    }
                }

                Section {
                    TextField("lc.container.newContainerNamePlaceholder".loc, text: $newContainerName)
                } header: {
                    Text("lc.container.newContainerName".loc)
                }
                
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label {
                            Text(antLegionResourcesOnly ? "Chỉ sử dụng các thư mục tài nguyên Ant Legion đã chọn sẵn." : (creationMode == 0 ? "lc.container.cloneStorageDesc".loc : "lc.container.shareDocsDesc".loc))
                                .font(.subheadline)
                        } icon: {
                            Image(systemName: creationMode == 0 ? "doc.on.doc.fill" : "folder.badge.gearshape")
                                .foregroundColor(.blue)
                        }
                        
                        Label {
                            Text(antLegionResourcesOnly ? "Tạo dữ liệu phiên mới, Keychain và App Group riêng." : "Dữ liệu nguồn có thể chứa phiên đăng nhập của tài khoản cũ.")
                                .font(.subheadline)
                        } icon: {
                            Image(systemName: "person.badge.shield.checkmark")
                                .foregroundColor(.green)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("lc.container.sharedStorageDetails".loc)
                }
            }
            .navigationTitle(Text("lc.appSettings.newLinkedDataFolder".loc))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.cancel".loc) {
                        isPresent = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("lc.common.done".loc) {
                        let trimmed = newContainerName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty, containers.indices.contains(selectedSourceIndex),
                              creationMode != 1 || antLegionResourcesOnly else { return }
                        let source = containers[selectedSourceIndex]
                        isPresent = false
                        Task {
                            await delegate.createLinkedContainer(source: source, displayName: trimmed, mode: creationMode, antLegionResourcesOnly: antLegionResourcesOnly)
                        }
                    }
                    .disabled(newContainerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || containers.isEmpty || (creationMode == 1 && !antLegionResourcesOnly))
                }
            }
        }
    }
}
