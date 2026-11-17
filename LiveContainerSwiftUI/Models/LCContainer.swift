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
    
    static func createAntLegionResources(from source: URL, at destination: URL, clone: Bool) throws {
        let fm = FileManager.default
        let paths = ["Documents/ABAsset", "Documents/CustomDatas/Audio", "Documents/CustomDatas/OpenPlot.mp4"]
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        do {
            for folder in ["Documents/local", "Library/Preferences", "tmp"] {
                try fm.createDirectory(at: destination.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            for path in paths {
                let sourceItem = source.appendingPathComponent(path).resolvingSymlinksInPath()
                guard fm.fileExists(atPath: sourceItem.path) else { continue }
                let targetItem = destination.appendingPathComponent(path)
                try fm.createDirectory(at: targetItem.deletingLastPathComponent(), withIntermediateDirectories: true)
                if clone {
                    try fm.copyItem(at: sourceItem, to: targetItem)
                } else {
                    try fm.createSymbolicLink(at: targetItem, withDestinationURL: sourceItem)
                }
            }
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
