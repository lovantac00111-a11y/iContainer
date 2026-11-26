import Foundation

func expectFailure(_ action: () throws -> Void) {
    do { try action(); fatalError("Expected operation to be rejected") }
    catch { }
}

let fm = FileManager.default
let scratch = fm.temporaryDirectory.appendingPathComponent("ContainerIdentityTests-" + UUID().uuidString)
try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: scratch) }
let privateRoot = scratch.appendingPathComponent("private")
let sharedRoot = scratch.appendingPathComponent("shared")
try fm.createDirectory(at: privateRoot, withIntermediateDirectories: true)
try fm.createDirectory(at: sharedRoot, withIntermediateDirectories: true)

try LCContainerIdentity.validateName("Farm 2", existing: ["Farm 1"])
expectFailure { try LCContainerIdentity.validateName(" farm 1 ", existing: ["Farm 1"]) }
expectFailure { try LCContainerIdentity.validateName("  ", existing: []) }
let freeGroup = try LCContainerIdentity.unusedKeychainGroup(existing: [1, 3], limit: 5)
assert(freeGroup == 2)
expectFailure { _ = try LCContainerIdentity.unusedKeychainGroup(existing: [1, 1], limit: 5) }
expectFailure { _ = try LCContainerIdentity.unusedKeychainGroup(existing: [-1, 2], limit: 5) }
expectFailure { _ = try LCContainerIdentity.unusedKeychainGroup(existing: [1, 2], limit: 3) }

let occupied = UUID().uuidString
let occupiedURL = sharedRoot.appendingPathComponent(occupied)
try LCContainerIdentity.createExclusiveDirectory(at: occupiedURL)
let marker = occupiedURL.appendingPathComponent("account-data")
try Data("KEEP".utf8).write(to: marker)
expectFailure { try LCContainerIdentity.createExclusiveDirectory(at: occupiedURL) }

let registered = UUID().uuidString
let dangling = UUID().uuidString
try fm.createSymbolicLink(at: privateRoot.appendingPathComponent(dangling), withDestinationURL: scratch.appendingPathComponent("missing"))
let fresh = UUID().uuidString
var proposals = [occupied, registered, dangling, fresh]
let reserved = try LCContainerIdentity.reserveDirectory(in: privateRoot, otherRoots: [sharedRoot], registered: [registered.lowercased()]) {
    proposals.removeFirst()
}
assert(reserved.lastPathComponent == fresh && proposals.isEmpty)
let reservedContents = try fm.contentsOfDirectory(atPath: reserved.path)
let unchangedData = try Data(contentsOf: marker)
assert(reservedContents.isEmpty)
assert(unchangedData == Data("KEEP".utf8))
expectFailure {
    _ = try LCContainerIdentity.reserveDirectory(in: privateRoot, otherRoots: [], registered: []) { "../account-data" }
}

let repeatedlyOccupied = UUID().uuidString
try LCContainerIdentity.createExclusiveDirectory(at: privateRoot.appendingPathComponent(repeatedlyOccupied))
expectFailure {
    _ = try LCContainerIdentity.reserveDirectory(in: privateRoot, otherRoots: [], registered: []) { repeatedlyOccupied }
}

let sandboxA = scratch.appendingPathComponent("SandboxA")
let sandboxB = scratch.appendingPathComponent("SandboxB")
let dataRootA = sandboxA.appendingPathComponent("Data/Application")
let srcAsset = dataRootA.appendingPathComponent("SRC-UUID/Documents/ABAsset/test.assetbundles")
let dstAssetDir = dataRootA.appendingPathComponent("DST-UUID/Documents/ABAsset")
try fm.createDirectory(at: srcAsset.deletingLastPathComponent(), withIntermediateDirectories: true)
try fm.createDirectory(at: dstAssetDir, withIntermediateDirectories: true)
try Data("ASSET_PAYLOAD".utf8).write(to: srcAsset)
let relTarget = LCContainerIdentity.relativeSymlinkDestination(from: dstAssetDir, to: srcAsset, within: dataRootA)
assert(relTarget == "../../../SRC-UUID/Documents/ABAsset/test.assetbundles")
let linkInA = dstAssetDir.appendingPathComponent("test.assetbundles")
try fm.createSymbolicLink(atPath: linkInA.path, withDestinationPath: relTarget)
try fm.moveItem(at: sandboxA, to: sandboxB)
let linkInB = sandboxB.appendingPathComponent("Data/Application/DST-UUID/Documents/ABAsset/test.assetbundles")
let relocatedPayload = try Data(contentsOf: linkInB.resolvingSymlinksInPath())
assert(relocatedPayload == Data("ASSET_PAYLOAD".utf8))
let outsideTarget = LCContainerIdentity.relativeSymlinkDestination(from: linkInB.deletingLastPathComponent(), to: marker, within: sandboxB.appendingPathComponent("Data/Application"))
assert(outsideTarget == marker.path)

print("PASS: duplicate names, Keychain isolation, exclusive directory allocation, cross-root collisions, broken symlinks, no overwrite, relocatable relative symlinks")
