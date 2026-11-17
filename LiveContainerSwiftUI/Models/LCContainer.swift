//
//  LCAppInfo.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/12/5.
//

import Foundation

class LCContainer : ObservableObject, Hashable {
    @Published var folderName : String
    @Published var name : String
    @Published var isShared : Bool
    
    @Published var storageBookMark: Data?
    @Published var resolvedContainerURL: URL?
    @Published var bookmarkResolved = false
    var bookmarkResolveContinuation: UnsafeContinuation<(), Never>? = nil
    
    @Published var isolateAppGroup : Bool

    @Published var spoofIdentifierForVendor : Bool {
        didSet {
            if spoofIdentifierForVendor && spoofedIdentifier == nil {
                spoofedIdentifier = UUID().uuidString
            }
        }
    }
    public var spoofedIdentifier: String?
    @Published var linkedSourceFolderName: String?
    @Published var linkedSourceName: String?
    @Published var isClone: Bool = false
    var antLegionResourcesOnly = false
    
    public var isLinked: Bool {
        return linkedSourceFolderName != nil
    }
    private var infoDict : [String:Any]?
    public var containerURL : URL {
        if let resolvedContainerURL {
            return resolvedContainerURL
        }
        
        if isShared {
            return LCPath.lcGroupDataPath.appendingPathComponent("\(folderName)")
        } else {
            return LCPath.dataPath.appendingPathComponent("\(folderName)")
        }
    }
    private var infoDictUrl : URL {
        return containerURL.appendingPathComponent("LCContainerInfo.plist")
    }
    public var keychainGroupId : Int {
        get {
            if infoDict == nil {
                infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
            }
            guard let infoDict else {
                return -1
            }
            return infoDict["keychainGroupId"] as? Int ?? -1
        }
    }
    
    public var appIdentifier : String? {
        get {
            if infoDict == nil {
                infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
            }
            guard let infoDict else {
                return nil
            }
            return infoDict["appIdentifier"] as? String ?? nil
        }
    }
    
    init(folderName: String, name: String, isShared : Bool, isolateAppGroup: Bool = false, spoofIdentifierForVendor: Bool = false, bookmarkData: Data? = nil, resolvedContainerURL: URL? = nil, linkedSourceFolderName: String? = nil, linkedSourceName: String? = nil, isClone: Bool = false) {
        self.folderName = folderName
        self.name = name
        self.isShared = isShared
        self.isolateAppGroup = isolateAppGroup
        self.spoofIdentifierForVendor = spoofIdentifierForVendor
        self.spoofedIdentifier = spoofIdentifierForVendor ? UUID().uuidString : nil
        self.storageBookMark = bookmarkData
        self.resolvedContainerURL = resolvedContainerURL
        self.linkedSourceFolderName = linkedSourceFolderName
        self.linkedSourceName = linkedSourceName
        self.isClone = isClone
    }
    
    convenience init(infoDict : [String : Any], isShared : Bool) {
        let bookmarkData : Data? = infoDict["bookmarkData"] as? Data
        
        self.init(folderName: infoDict["folderName"] as? String ?? "ERROR",
                  name: infoDict["name"] as? String ?? "ERROR",
                  isShared: isShared,
                  isolateAppGroup: false,
                  spoofIdentifierForVendor: false,
                  bookmarkData: bookmarkData,
                  resolvedContainerURL: nil,
                  linkedSourceFolderName: infoDict["linkedSourceFolderName"] as? String,
                  linkedSourceName: infoDict["linkedSourceName"] as? String,
                  isClone: infoDict["isClone"] as? Bool ?? false
        )
        
        antLegionResourcesOnly = infoDict["antLegionResourcesOnly"] as? Bool ?? false

        if let bookmarkData {

                do {
                    var isStale = false
                    let url = try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)

                    self.resolvedContainerURL = url

                } catch {
                    print(error.localizedDescription)
                }

                self.bookmarkResolved = true
        }
        
        do {
            let fm = FileManager.default
            if(!fm.fileExists(atPath: infoDictUrl.deletingLastPathComponent().path)) {
                try fm.createDirectory(at: infoDictUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            
            let plistInfo = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoDictUrl), format: nil)
            if let plistInfo = plistInfo as? [String : Any] {
                antLegionResourcesOnly = plistInfo["antLegionResourcesOnly"] as? Bool ?? antLegionResourcesOnly
                isolateAppGroup = plistInfo["isolateAppGroup"] as? Bool ?? false
                spoofIdentifierForVendor = plistInfo["spoofIdentifierForVendor"] as? Bool ?? false
                spoofedIdentifier = plistInfo["spoofedIdentifierForVendor"] as? String
                if linkedSourceFolderName == nil {
                    linkedSourceFolderName = plistInfo["linkedSourceFolderName"] as? String
                }
                if linkedSourceName == nil {
                    linkedSourceName = plistInfo["linkedSourceName"] as? String
                }
                if !isClone {
                    isClone = plistInfo["isClone"] as? Bool ?? false
                }
            }
        } catch {
            
        }
    }
    
    func toDict() -> [String : Any] {
        var ans : [String: Any] = [
            "folderName" : folderName,
            "name" : name
        ]
        if let storageBookMark {
            ans["bookmarkData"] = storageBookMark
        }
        if let linkedSourceFolderName {
            ans["linkedSourceFolderName"] = linkedSourceFolderName
        }
        if let linkedSourceName {
            ans["linkedSourceName"] = linkedSourceName
        }
        if isClone {
            ans["isClone"] = true
        }
        ans["antLegionResourcesOnly"] = antLegionResourcesOnly
        return ans
    }
    
    func makeLCContainerInfoPlist(appIdentifier : String, keychainGroupId : Int) {
        var newInfoDict: [String: Any] = [
            "appIdentifier" : appIdentifier,
            "name" : name,
            "keychainGroupId" : keychainGroupId,
            "isolateAppGroup" : isolateAppGroup,
            "spoofIdentifierForVendor": spoofIdentifierForVendor
        ]
        if let spoofedIdentifier {
            newInfoDict["spoofedIdentifierForVendor"] = spoofedIdentifier
        }
        if let linkedSourceFolderName {
            newInfoDict["linkedSourceFolderName"] = linkedSourceFolderName
        }
        if let linkedSourceName {
            newInfoDict["linkedSourceName"] = linkedSourceName
        }
        if isClone {
            newInfoDict["isClone"] = true
        }
        newInfoDict["antLegionResourcesOnly"] = antLegionResourcesOnly
        infoDict = newInfoDict
        
        do {
            let fm = FileManager.default
            if(!fm.fileExists(atPath: infoDictUrl.deletingLastPathComponent().path)) {
                try fm.createDirectory(at: infoDictUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            
            let plistData = try PropertyListSerialization.data(fromPropertyList: infoDict as Any, format: .binary, options: 0)
            try plistData.write(to: infoDictUrl)
        } catch {
            
        }
    }
    
    func reloadInfoPlist() {
        infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
    }

    func loadName() {
        reloadInfoPlist()
        guard let infoDict else {
            return
        }
        antLegionResourcesOnly = infoDict["antLegionResourcesOnly"] as? Bool ?? false
        name = infoDict["name"] as? String ?? "ERROR"
        isolateAppGroup = infoDict["isolateAppGroup"] as? Bool ?? false
        spoofIdentifierForVendor = infoDict["spoofIdentifierForVendor"] as? Bool ?? false
        spoofedIdentifier = infoDict["spoofedIdentifierForVendor"] as? String
        linkedSourceFolderName = infoDict["linkedSourceFolderName"] as? String
        linkedSourceName = infoDict["linkedSourceName"] as? String
        isClone = infoDict["isClone"] as? Bool ?? false
    }
    
    static func antLegionResourceReport(at root: URL) -> String {
        let fm = FileManager.default
        var lines = ["Ant Legion resource diagnostics v1"]
        let paths = ["Documents/ABAsset", "Documents/CustomDatas", "Documents/AB",
                     "Documents/CSDll", "Documents/DynamicDown", "Library/UnityCache"]
        for path in paths {
            let directory = root.appendingPathComponent(path).resolvingSymlinksInPath()
            var files = 0, links = 0, unreadable = 0
            var bytes: Int64 = 0
            guard let enumerator = fm.enumerator(at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey],
                errorHandler: { _, _ in unreadable += 1; return true }) else {
                lines.append("\(path): absent or unreadable")
                continue
            }
            for case let file as URL in enumerator {
                do {
                    let original = try file.resourceValues(forKeys: [.isSymbolicLinkKey])
                    if original.isSymbolicLink == true { links += 1 }
                    let values = try file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    if values.isRegularFile == true {
                        files += 1
                        bytes += Int64(values.fileSize ?? 0)
                    }
                } catch { unreadable += 1 }
            }
            lines.append("\(path): files=\(files), bytes=\(bytes), links=\(links), readErrors=\(unreadable)")
        }
        for path in ["Documents/local/LastGameVersion.bin", "Documents/ABAsset/ABAsset",
                     "Documents/ABAsset/Version.txt", "Documents/ABAsset/PackageVersion.txt",
                     "Documents/ABAsset/VersionTime.txt"] {
            let file = root.appendingPathComponent(path).resolvingSymlinksInPath()
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            lines.append("\(path): present=\(values?.isRegularFile == true), bytes=\(values?.fileSize ?? 0)")
        }
        let catalog = root.appendingPathComponent("Documents/ABAsset/PackageVersion.txt")
        if let data = try? Data(contentsOf: catalog),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let entries = json["data"] as? [[String: Any]] {
            let names = entries.compactMap { $0["guidName"] as? String }
            let validNames = names.filter {
                $0 == "ABAsset" || $0.range(of: #"^[0-9a-fA-F]{32}\.assetbundles$"#, options: .regularExpression) != nil
            }
            let available = validNames.filter { name in
                let file = root.appendingPathComponent("Documents/ABAsset").appendingPathComponent(name).resolvingSymlinksInPath()
                let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                return values?.isRegularFile == true && (values?.fileSize ?? 0) > 0
            }.count
            lines.append("Package catalog: entries=\(entries.count), recognized=\(validNames.count), available=\(available)")
        } else {
            lines.append("Package catalog: unavailable or format differs from Android")
        }
        let preferenceFiles = (try? fm.contentsOfDirectory(at: root.appendingPathComponent("Library/Preferences"),
                                                         includingPropertiesForKeys: nil)) ?? []
        let versionCount = preferenceFiles.filter {
            (NSDictionary(contentsOf: $0)?["currUnityVersion"] as? String)?.isEmpty == false
        }.count
        lines.append("Preferences containing currUnityVersion: \(versionCount)")
        return lines.joined(separator: "\n")
    }

    static func prepareAntLegionResourceMetadata(from source: URL, at destination: URL) throws {
        let fm = FileManager.default
        let markerPath = "Documents/local/LastGameVersion.bin"
        let sourceMarker = source.appendingPathComponent(markerPath).resolvingSymlinksInPath()
        let destinationMarker = destination.appendingPathComponent(markerPath)
        if !fm.fileExists(atPath: destinationMarker.path), fm.fileExists(atPath: sourceMarker.path) {
            try fm.createDirectory(at: destinationMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: sourceMarker, to: destinationMarker)
        }

        let preferences = source.appendingPathComponent("Library/Preferences")
        guard fm.fileExists(atPath: preferences.path) else { return }
        for file in try fm.contentsOfDirectory(at: preferences, includingPropertiesForKeys: nil)
            where file.pathExtension == "plist" {
            guard let values = NSDictionary(contentsOf: file) as? [String: Any],
                  let unityVersion = values["currUnityVersion"] as? String,
                  !unityVersion.isEmpty else { continue }
            let target = destination.appendingPathComponent("Library/Preferences").appendingPathComponent(file.lastPathComponent)
            var targetValues: [String: Any] = [:]
            if fm.fileExists(atPath: target.path) {
                // Preserve existing preferences, including the destination's own login.
                let data = try Data(contentsOf: target)
                guard let existing = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                    throw NSError(domain: "LCContainer", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "Không đọc được Preferences của container đích."
                    ])
                }
                targetValues = existing
            }
            guard targetValues["currUnityVersion"] == nil else { continue }
            targetValues["currUnityVersion"] = unityVersion
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: targetValues, format: .binary, options: 0)
            try data.write(to: target, options: .atomic)
        }
    }

    static func createAntLegionResources(from source: URL, at destination: URL, clone: Bool) throws {
        let fm = FileManager.default
        // Android's working implementation shares only recognized resource files.
        // iOS uses the iOS/iPhone sound-bank platform directory.
        let resourcePatterns = [
            #"^Documents/ABAsset/(?:[0-9a-f]{32}\.assetbundles|ABAsset|Version\.txt|PackageVersion\.txt|VersionTime\.txt)$"#,
            #"^Documents/CustomDatas/OpenPlot\.mp4$"#,
            #"^Documents/CustomDatas/Audio/GeneratedSoundBanks/(?:iOS|iPhone)/(?:[A-Za-z0-9_.-]+\.(?:bnk|wem|json)|Media/[0-9]+\.wem|(?:PlatformInfo|PluginInfo|SoundbanksInfo)\.xml)$"#
        ]
        var resourceFiles: [(source: URL, path: String)] = []
        for rootPath in ["Documents/ABAsset", "Documents/CustomDatas"] {
            let root = source.appendingPathComponent(rootPath).resolvingSymlinksInPath()
            guard fm.fileExists(atPath: root.path) else { continue }
            var enumerationError: Error?
            guard let enumerator = fm.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                errorHandler: { _, error in enumerationError = error; return false }
            ) else {
                throw NSError(domain: "LCContainer", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Không đọc được thư mục tài nguyên."
                ])
            }
            for case let file as URL in enumerator {
                let relative = rootPath + "/" + String(file.path.dropFirst(root.path.count + 1))
                guard resourcePatterns.contains(where: {
                    relative.range(of: $0, options: .regularExpression) != nil
                }) else { continue }
                let resolvedFile = file.resolvingSymlinksInPath()
                let resolvedValues = try resolvedFile.resourceValues(forKeys: [.isRegularFileKey])
                guard resolvedValues.isRegularFile == true else { continue }
                resourceFiles.append((resolvedFile, relative))
            }
            if let enumerationError { throw enumerationError }
        }
        guard resourceFiles.contains(where: { $0.path.hasSuffix(".assetbundles") }) else {
            throw NSError(domain: "LCContainer", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Không tìm thấy AssetBundle phù hợp trong container nguồn. Hãy sao chép báo cáo tài nguyên Ant Legion ở cài đặt container để kiểm tra."
            ])
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        do {
            for folder in ["Documents/local", "Library/Preferences", "tmp"] {
                try fm.createDirectory(at: destination.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            for resource in resourceFiles {
                let sourceItem = resource.source
                let targetItem = destination.appendingPathComponent(resource.path)
                try fm.createDirectory(at: targetItem.deletingLastPathComponent(), withIntermediateDirectories: true)
                if clone {
                    try fm.copyItem(at: sourceItem, to: targetItem)
                } else {
                    try fm.createSymbolicLink(at: targetItem, withDestinationURL: sourceItem)
                }
            }
            try prepareAntLegionResourceMetadata(from: source, at: destination)
        } catch {
            // This UUID directory was created above; removing it unlinks resource links.
            try? fm.removeItem(at: destination)
            throw error
        }
    }

    static func == (lhs: LCContainer, rhs: LCContainer) -> Bool {
        return lhs === rhs
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}

extension LCAppInfo {
    var containers : [LCContainer] {
        get {
            if self is BuiltInSideStoreAppInfo {
                let container = LCContainer(folderName: "", name: "SideStore", isShared: false)
                container.resolvedContainerURL = LCPath.docPath.appendingPathComponent("SideStore")
                return [container]
            }
            
            var upgrade = false
            // upgrade
            if let oldDataUUID = dataUUID, containerInfo == nil {
                containerInfo = [[
                    "folderName": oldDataUUID,
                    "name": oldDataUUID
                ]]
                upgrade = true
            }
            let dictArr = containerInfo as? [[String : Any]] ?? []
            return dictArr.map{ dict in
                let ans = LCContainer(infoDict: dict, isShared: isShared)
                if upgrade {
                    ans.makeLCContainerInfoPlist(appIdentifier: bundleIdentifier()!, keychainGroupId: 1)
                }
                return ans
            }
        }
        set {
            containerInfo = newValue.map { container in
                return container.toDict()
            }
        }
    }

}
