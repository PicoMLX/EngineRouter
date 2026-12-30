#if os(macOS)
import Foundation

/// A worker can be a separate executable. Resolve implicit bookmarks there,
/// including after exec, instead of relying on dynamic sandbox inheritance.
/// The agent sends these only over the child's private input pipe, before hello.
public enum WorkerAccess {
    static let marker = "ENGINE_ROUTER_FOLDER_COUNT"

    static func write(_ grants: [Data], to pipe: FileHandle) throws {
        for grant in grants {
            guard grant.count <= 1 << 20 else { throw CocoaError(.fileWriteOutOfSpace) }
            var size = UInt32(grant.count).bigEndian
            try withUnsafeBytes(of: &size) { try pipe.write(contentsOf: Data($0)) }
            try pipe.write(contentsOf: grant)
        }
    }

    public static func receive() throws -> [URL] {
        guard let value = ProcessInfo.processInfo.environment[marker] else { return [] }
        guard let count = Int(value), (1...2).contains(count) else { throw CocoaError(.fileReadCorruptFile) }
        func read(_ size: Int) throws -> Data {
            var bytes = Data()
            while bytes.count < size {
                guard let chunk = try FileHandle.standardInput.read(upToCount: size - bytes.count),
                      !chunk.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                bytes.append(chunk)
            }
            return bytes
        }
        return try (0..<count).map { _ in
            let length = try read(4).reduce(0) { ($0 << 8) | Int($1) }
            guard (1...(1 << 20)).contains(length) else { throw CocoaError(.fileReadCorruptFile) }
            var stale = false
            return try URL(resolvingBookmarkData: read(length), options: [.withoutUI], bookmarkDataIsStale: &stale)
        }
    }
}
#endif
