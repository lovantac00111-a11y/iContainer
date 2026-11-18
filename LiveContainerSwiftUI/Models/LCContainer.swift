//
//  LCAppInfo.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/12/5.
//

import Foundation
import CryptoKit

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
    
    private static func resourceSHA256(at file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func antLegionResourceReport(at root: URL) -> String {
        let fm = FileManager.default
        var lines = ["Ant Legion resource diagnostics v2"]
        if let info = NSDictionary(contentsOf: root.appendingPathComponent("LCContainerInfo.plist")) {
            lines.append("Isolation: keychainGroup=\(info["keychainGroupId"] ?? "missing"), appGroup=\(info["isolateAppGroup"] ?? false), spoofIDFV=\(info["spoofIdentifierForVendor"] ?? false)")
            if let identifier = info["spoofedIdentifierForVendor"] as? String {
                let hash = SHA256.hash(data: Data(identifier.utf8)).map { String(format: "%02x", $0) }.joined()
                lines.append("IDFV SHA256=\(hash)")
            }
        }
        for path in ["Documents", "Documents/local", "Library", "Library/Preferences",
                     "Library/Application Support", "Library/Caches", "Library/Cookies", "Library/WebKit", "LCAppGroup"] {
            let url = root.appendingPathComponent(path).standardizedFileURL
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            lines.append("Private storage \(path): exists=\(fm.fileExists(atPath: url.path)), redirected=\(url.path != resolved.path)")
        }
        let paths = ["Documents/ABAsset", "Documents/CustomDatas", "Documents/AB",
                     "Documents/CSDll", "Documents/DynamicDown", "Library/UnityCache"]
        for path in paths {
            let directory = root.appendingPathComponent(path).resolvingSymlinksInPath()
            var files = 0, links = 0, unreadable = 0
            var bytes: Int64 = 0
            var fingerprints: [String] = []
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
                        let relativePath = String(file.path.dropFirst(directory.path.count + 1))
                        let digest = try resourceSHA256(at: file.resolvingSymlinksInPath())
                        fingerprints.append("\(relativePath)\t\(digest)")
                    }
                } catch { unreadable += 1 }
            }
            lines.append("\(path): files=\(files), bytes=\(bytes), links=\(links), readErrors=\(unreadable)")
            let treeHash = SHA256.hash(data: Data(fingerprints.sorted().joined(separator: "\n").utf8))
                .map { String(format: "%02x", $0) }.joined()
            lines.append("  contentSHA256=\(treeHash), complete=\(unreadable == 0 && fingerprints.count == files)")
        }
        for path in ["Documents/local/LastGameVersion.bin", "Documents/ABAsset/ABAsset",
                     "Documents/ABAsset/Version.txt", "Documents/ABAsset/PackageVersion.txt",
                     "Documents/ABAsset/VersionTime.txt"] {
            let file = root.appendingPathComponent(path).resolvingSymlinksInPath()
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            lines.append("\(path): present=\(values?.isRegularFile == true), bytes=\(values?.fileSize ?? 0)")
            if values?.isRegularFile == true {
                lines.append("  SHA256=\((try? resourceSHA256(at: file)) ?? "READ ERROR")")
            }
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
        for file in preferenceFiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where file.pathExtension == "plist" {
            guard let dict = NSDictionary(contentsOf: file),
                  let version = dict["currUnityVersion"] as? String else { continue }
            // Only report the engine version, never authentication preferences.
            lines.append("Unity preference: domain=\(file.deletingPathExtension().lastPathComponent), currUnityVersion=\(version)")
        }
        let versionTime = root.appendingPathComponent("Documents/ABAsset/VersionTime.txt")
        if let data = try? Data(contentsOf: versionTime), data.count <= 64,
           let value = String(data: data, encoding: .utf8) {
            lines.append("VersionTime=\(value.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return lines.joined(separator: "\n")
    }

    static func prepareAntLegionResourceMetadata(from source: URL, at destination: URL) throws {
        let fm = FileManager.default
        let markerPath = "Documents/local/LastGameVersion.bin"
        let sourceMarker = source.appendingPathComponent(markerPath).resolvingSymlinksInPath()
        let destinationMarker = destination.appendingPathComponent(markerPath)
        if !fm.fileExists(atPath: destinationMarker.path), fm.fileExists(atPath: sourceMarker.path) {
            try fm.createDirectory(at: destinationMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contentsOf: sourceMarker).write(to: destinationMarker, options: .atomic)
        }

        let preferences = source.appendingPathComponent("Library/Preferences")
        guard fm.fileExists(atPath: preferences.path) else { return }
        for file in try fm.contentsOfDirectory(at: preferences, includingPropertiesForKeys: nil)
            where file.pathExtension == "plist" {
            let sourceData = try Data(contentsOf: file)
            guard let values = try PropertyListSerialization.propertyList(from: sourceData, format: nil) as? [String: Any],
                  let version = values["currUnityVersion"] as? String, !version.isEmpty else { continue }
            let target = destination.appendingPathComponent("Library/Preferences").appendingPathComponent(file.lastPathComponent)
            var targetValues: [String: Any] = [:]
            if fm.fileExists(atPath: target.path) {
                let data = try Data(contentsOf: target)
                guard let existing = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                    throw NSError(domain: "AntLegionResources", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Invalid destination preferences: \(file.lastPathComponent)"])
                }
                targetValues = existing
            }
            // Bootstrap only the known engine marker. Unknown keys may identify an account.
            guard targetValues["currUnityVersion"] == nil else { continue }
            targetValues["currUnityVersion"] = version
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: targetValues, format: .binary, options: 0)
            try data.write(to: target, options: .atomic)
        }
    }

    static func cleanAccountPreferences(in preferencesURL: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: preferencesURL.path),
              let files = try? fm.contentsOfDirectory(at: preferencesURL, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "plist" {
            guard let dict = NSDictionary(contentsOf: file) as? [String: Any] else { continue }
            var cleanedDict = dict
            var modified = false
            for (key, _) in dict {
                let lowerKey = key.lowercased()
                let isAccountKey = lowerKey.contains("token") || lowerKey.contains("account") ||
                                   lowerKey.contains("login") || lowerKey.contains("session") ||
                                   lowerKey.contains("password") || lowerKey.contains("auth") ||
                                   lowerKey.contains("deviceid") || lowerKey.contains("guestid")
                if isAccountKey {
                    cleanedDict.removeValue(forKey: key)
                    modified = true
                }
            }
            if modified, let data = try? PropertyListSerialization.data(fromPropertyList: cleanedDict, format: .binary, options: 0) {
                try? data.write(to: file, options: .atomic)
            }
        }
    }

    static func createAntLegionResources(from source: URL, at destination: URL, clone: Bool) throws {
        let fm = FileManager.default
        // A clone can contain symlinks or files written after its creation.
        // Select known asset files, not entire trees inherited from that clone.
        let patterns = [
            #"^Documents/ABAsset/(?:[0-9a-fA-F]{32}\.assetbundles|ABAsset|Version\.txt|PackageVersion\.txt|VersionTime\.txt)$"#,
            #"^Documents/CustomDatas/OpenPlot\.mp4$"#,
            #"^Documents/CustomDatas/Audio/GeneratedSoundBanks/(?:iOS|iPhone)/(?:[A-Za-z0-9_.-]+\.(?:bnk|wem|json)|Media/[0-9]+\.wem|(?:PlatformInfo|PluginInfo|SoundbanksInfo)\.xml)$"#
        ]
        var assets: [(path: String, source: URL)] = []
        // Walk through linked directories as well, but reject cycles. Only the
        // original relative path determines whether a resolved file is an asset.
        func collect(_ directory: URL, relativePath: String, ancestors: Set<String>) throws {
            let resolved = directory.resolvingSymlinksInPath().standardizedFileURL
            guard !ancestors.contains(resolved.path) else {
                throw "Phát hiện vòng lặp Symlink trong tài nguyên nguồn: \(relativePath)"
            }
            var visited = ancestors
            visited.insert(resolved.path)
            for item in try fm.contentsOfDirectory(at: resolved, includingPropertiesForKeys: nil) {
                let path = relativePath + "/" + item.lastPathComponent
                let target = item.resolvingSymlinksInPath()
                let values = try target.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                if values.isDirectory == true {
                    try collect(target, relativePath: path, ancestors: visited)
                } else if values.isRegularFile == true,
                          patterns.contains(where: { path.range(of: $0, options: .regularExpression) != nil }) {
                    assets.append((path, target))
                }
            }
        }
        for path in ["Documents/ABAsset", "Documents/CustomDatas"] {
            let directory = source.appendingPathComponent(path)
            if fm.fileExists(atPath: directory.path) {
                try collect(directory, relativePath: path, ancestors: [])
            }
        }
        guard assets.contains(where: { $0.path.hasSuffix(".assetbundles") }) else {
            throw "Nguồn không có AssetBundle Ant Legion phù hợp. Hãy kiểm tra báo cáo tài nguyên của container nguồn."
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        do {
            for folder in ["Documents/local", "Library/Preferences", "tmp"] {
                try fm.createDirectory(at: destination.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            for asset in assets {
                let target = destination.appendingPathComponent(asset.path)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if clone {
                    // Copy the resolved file so a clone never inherits the source's links.
                    try fm.copyItem(at: asset.source, to: target)
                } else {
                    // Link only this asset; new files in the source stay private.
                    try fm.createSymbolicLink(at: target, withDestinationURL: asset.source)
                }
            }

            try prepareAntLegionResourceMetadata(from: source, at: destination)
        } catch {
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
