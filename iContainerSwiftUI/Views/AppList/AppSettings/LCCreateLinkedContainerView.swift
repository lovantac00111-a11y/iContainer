//
//  LCCreateLinkedContainerView.swift
//  iContainerSwiftUI
//
//  Created on 2026/11/17.
//

import SwiftUI

protocol LCCreateLinkedContainerDelegate {
    func createLinkedContainer(source: LCContainer, displayName: String) async
}

struct LCCreateLinkedContainerView: View {
    @Binding var isPresent: Bool
    let containers: [LCContainer]
    let delegate: LCCreateLinkedContainerDelegate
    
    @State private var selectedSourceIndex: Int = 0
    @State private var newContainerName: String = ""
    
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
                } footer: {
                    Text("lc.container.sourceContainerFooter".loc)
                }
                
                Section {
                    TextField("lc.container.newContainerNamePlaceholder".loc, text: $newContainerName)
                } header: {
                    Text("lc.container.newContainerName".loc)
                }
                
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label {
                            Text("lc.container.shareDocsDesc".loc)
                                .font(.subheadline)
                        } icon: {
                            Image(systemName: "folder.badge.gearshape")
                                .foregroundColor(.blue)
                        }
                        
                        Label {
                            Text("lc.container.shareAppSupportDesc".loc)
                                .font(.subheadline)
                        } icon: {
                            Image(systemName: "link")
                                .foregroundColor(.green)
                        }
                        
                        Label {
                            Text("lc.container.independentAuthDesc".loc)
                                .font(.subheadline)
                        } icon: {
                            Image(systemName: "person.badge.shield.checkmark")
                                .foregroundColor(.orange)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("lc.container.sharedStorageDetails".loc)
                } footer: {
                    Text("lc.container.linkedContainerDesc".loc)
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
                        guard !trimmed.isEmpty, selectedSourceIndex < containers.count else { return }
                        let source = containers[selectedSourceIndex]
                        isPresent = false
                        Task {
                            await delegate.createLinkedContainer(source: source, displayName: trimmed)
                        }
                    }
                    .disabled(newContainerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || containers.isEmpty)
                }
            }
        }
    }
}
