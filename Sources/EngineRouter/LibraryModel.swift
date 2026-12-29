import Foundation

/// What the companion found when it checked its own folder grants and files.
/// No paths, bookmarks or filesystem errors cross the app boundary.
public enum EngineLibraryStatus: String, Codable, Sendable {
    case noFolder, folderUnavailable, cacheUnavailable, empty, ready
}

/// Opens a specific engine's disclosure in the companion. The user still
/// chooses the folder in EngineRouter's own macOS picker.
public enum EngineLibraryLink {
    public static func url(for engine: String) -> URL? {
        guard engine.wholeMatch(of: /[a-z][a-z0-9-]*/) != nil else { return nil }
        return URL(string: "enginerouter://libraries/\(engine)")
    }

    public static func engine(in url: URL) -> String? {
        let name = url.lastPathComponent
        guard url.absoluteString == self.url(for: name)?.absoluteString else { return nil }
        return name
    }
}

/// The information an app needs to select a model in a companion library.
/// Only the companion holds the file URL and the bookmark.
public struct LibraryModel: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let engine: String
    public let displayName: String
    public let architecture: String
    public let weightFormat: String
    public let contextLength: Int?

    public init(engine: String, key: String, displayName: String, architecture: String,
                weightFormat: String, contextLength: Int?) {
        id = "enginerouter/\(engine)/\(key)"
        self.engine = engine
        self.displayName = displayName
        self.architecture = architecture
        self.weightFormat = weightFormat
        self.contextLength = contextLength
    }

    public static func engine(for id: String) -> String? {
        let parts = id.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "enginerouter", !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
        return String(parts[1])
    }

    /// A non-file reference so the existing router can key its reservations by ID.
    public var reference: EngineModel { EngineModel(id: id, directory: Self.location) }
    static let location = URL(string: "enginerouter://library")!
}
