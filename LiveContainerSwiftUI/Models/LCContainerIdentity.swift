import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum LCContainerIdentity {
    static func error(_ message: String) -> NSError {
        NSError(domain: "LCContainerIdentity", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func validateName(_ name: String, existing: [String]) throws {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !normalized.isEmpty else { throw error("Tên thùng chứa không được để trống.") }
        guard !existing.contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.caseInsensitiveCompare(normalized) == .orderedSame
        }) else { throw error("Tên thùng chứa đã có. Hãy nhập tên khác để tránh nhầm dữ liệu.") }
    }

    static func unusedKeychainGroup(existing: [Int], limit: Int) throws -> Int {
        guard existing.allSatisfy({ $0 > 0 && $0 < limit }), Set(existing).count == existing.count else {
            throw error("Thông tin Keychain của thùng chứa hiện tại bị thiếu hoặc trùng. Không tạo thêm để tránh lẫn tài khoản.")
        }
        guard limit > 1, let group = (1..<limit).first(where: { !existing.contains($0) }) else {
            throw error("Không còn nhóm Keychain riêng để tạo thùng chứa mới.")
        }
        return group
    }

    static func createExclusiveDirectory(at url: URL) throws {
        let (result, failure) = url.path.withCString { path -> (Int32, Int32) in
            let result = mkdir(path, 0o700)
            return (result, errno)
        }
        if result != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure), userInfo: [NSFilePathErrorKey: url.path]) }
    }

    static func reserveDirectory(in root: URL, otherRoots: [URL], registered: [String], nextID: () -> String = { UUID().uuidString }) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let used = Set(registered.map { $0.lowercased() })
        for _ in 0..<32 {
            let id = nextID()
            guard UUID(uuidString: id) != nil else { throw error("Định danh thùng chứa không hợp lệ.") }
            if used.contains(id.lowercased()) { continue }
            var occupied = false
            for base in [root] + otherRoots {
                let path = base.appendingPathComponent(id).path
                if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
                    occupied = true
                    break
                }
                do {
                    _ = try fm.attributesOfItem(atPath: path)
                    occupied = true
                    break
                } catch let failure as NSError {
                    let missing = (failure.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(failure.code))
                        || (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT))
                    if !missing { throw failure }
                }
            }
            if occupied { continue }
            let destination = root.appendingPathComponent(id, isDirectory: true)
            do {
                try createExclusiveDirectory(at: destination)
                return destination
            } catch let failure as NSError {
                if failure.domain == NSPOSIXErrorDomain && failure.code == Int(EEXIST) { continue }
                throw failure
            }
        }
        throw error("Không cấp được thư mục mới riêng biệt. Hãy thử lại.")
    }

    /// Returns a relative symlink target when both paths live under `commonRoot`
    /// so linked assets survive iOS sandbox UUID changes on reinstall/restore.
    /// Falls back to an absolute path for targets outside `commonRoot`.
    static func relativeSymlinkDestination(from linkDirectory: URL, to destination: URL, within commonRoot: URL) -> String {
        let rootComponents = commonRoot.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let fromComponents = linkDirectory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let toComponents = destination.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard fromComponents.starts(with: rootComponents), toComponents.starts(with: rootComponents) else {
            return destination.path
        }
        var shared = 0
        while shared < fromComponents.count && shared < toComponents.count && fromComponents[shared] == toComponents[shared] {
            shared += 1
        }
        let ups = Array(repeating: "..", count: fromComponents.count - shared)
        let tail = Array(toComponents.dropFirst(shared))
        let parts = ups + tail
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }
}
