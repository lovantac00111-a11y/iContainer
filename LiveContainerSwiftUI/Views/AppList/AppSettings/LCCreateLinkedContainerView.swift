//
//  LCCreateLinkedContainerView.swift
//  LiveContainerSwiftUI
//
//  Created on 2026/11/17.
//

import SwiftUI

@MainActor protocol LCCreateLinkedContainerDelegate {
    func createLinkedContainer(source: LCContainer, displayName: String) async
}

struct LCCreateLinkedContainerView: View {
    @Binding var isPresent: Bool
    let containers: [LCContainer]
    let delegate: LCCreateLinkedContainerDelegate
    
    @State private var selectedSourceIndex: Int = 0
    @State private var newContainerName: String = ""
    @State private var isSubmitting = false

    private var isNameValid: Bool {
        (try? LCContainerIdentity.validateName(newContainerName, existing: containers.map(\.name))) != nil
    }

    var body: some View {
        NavigationView {
            Form {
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
                    TextField("lc.container.newContainerNamePlaceholder".loc, text: $newContainerName)
                    if !newContainerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isNameValid {
                        Text("Tên này đã có. Hãy chọn tên riêng cho thùng chứa mới.")
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                } header: {
                    Text("lc.container.newContainerName".loc)
                }
                
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label {
                            Text("Symlink — chỉ lấy tài nguyên Ant Legion")
                                .font(.subheadline)
                        } icon: {
                            Image(systemName: "folder.badge.gearshape")
                                .foregroundColor(.blue)
                        }
                        
                        Label {
                            Text("Dùng chung tài nguyên; dữ liệu đăng nhập, Keychain và App Group riêng.")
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
                        guard !isSubmitting, !trimmed.isEmpty, containers.indices.contains(selectedSourceIndex) else { return }
                        isSubmitting = true
                        let source = containers[selectedSourceIndex]
                        isPresent = false
                        Task {
                            await delegate.createLinkedContainer(source: source, displayName: trimmed)
                        }
                    }
                    .disabled(isSubmitting || !isNameValid || containers.isEmpty)
                }
            }
        }
    }
}
