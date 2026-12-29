import CryptoKit
import EngineRouter
import EngineRouterChat
import EngineRouterLocalCode
import EngineRouterRemote
import Foundation

/// Saved by the window and read by the launch agent, in EngineRouter's own container.
struct LibrarySettings: Codable, Sendable {
    struct Folder: Codable, Sendable {
        let path: String
        let bookmark: Data

        init(_ url: URL) throws {
            path = url.path
            bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
        }
    }
    struct Selection: Codable, Sendable {
        var models: Folder?
        var cache: Folder?
    }
    var revision: UUID?
    var folders: [String: Selection] = [:]
    static let file = URL.applicationSupportDirectory.appending(path: "com.starlingprotocol.enginerouter/libraries.json")

    static func read() throws -> Self {
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    func save() throws {
        try FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
    }
}

/// Keep explicit access alive until the agent and its workers drain.
final class LibraryAccess: Sendable {
    let url: URL
    private let scoped: Bool

    init(_ folder: LibrarySettings.Folder) throws {
        var stale = false
        url = try URL(resolvingBookmarkData: folder.bookmark, options: [.withSecurityScope, .withoutUI],
                      bookmarkDataIsStale: &stale)
        scoped = url.startAccessingSecurityScopedResource()
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw CocoaError(.fileReadNoPermission) }
    }

    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
}

/// Keep both grants alive for the lifetime of the agent's worker factory.
struct EngineLibrary: Sendable {
    let root: LibraryAccess?
    let cache: LibraryAccess?
    let entries: [LibraryEntry]
    let status: EngineLibraryStatus

    init(selection: LibrarySettings.Selection?, engine: RemoteEngineDescription) {
        root = selection?.models.flatMap { try? LibraryAccess($0) }
        cache = selection?.cache.flatMap { try? LibraryAccess($0) }
        guard let root else {
            entries = []
            status = selection?.models == nil ? .noFolder : .folderUnavailable
            return
        }
        var issue: EngineLibraryStatus?
        entries = LibraryEntry.scan(root.url, cache: cache?.url, engine: engine, issue: &issue)
        if selection?.cache != nil && cache == nil {
            status = .cacheUnavailable
        } else {
            status = issue ?? (entries.isEmpty ? .empty : .ready)
        }
    }
}

struct LibraryEntry: Sendable {
    let descriptor: LibraryModel
    let directory: URL
    let tokenizer: URL

    /// Inspect metadata only. Support a checkpoint, an organization/library tree,
    /// Hugging Face snapshots and Splash's hidden .resolved assemblies.
    static func scan(_ root: URL, cache: URL?, engine: RemoteEngineDescription) -> [Self] {
        var issue: EngineLibraryStatus?
        return scan(root, cache: cache, engine: engine, issue: &issue)
    }

    static func scan(_ root: URL, cache: URL?, engine: RemoteEngineDescription,
                     issue: inout EngineLibraryStatus?) -> [Self] {
        let root = root.resolvingSymlinksInPath()
        let allowed = [root, cache?.resolvingSymlinksInPath()].compactMap { $0 }
        var entries: [Self] = []
        var remaining = 4096
        func visit(_ url: URL, depth: Int) {
            guard remaining > 0, depth <= 4 else { return }
            remaining -= 1
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
                if depth == 0 { issue = .folderUnavailable }
                return
            }
            let names = Set(files.map(\.lastPathComponent))
            if names.contains("config.json") || names.contains("model.json") || files.contains(where: { $0.pathExtension == "ckpt" }) {
                if let entry = Self(directory: url, files: files, engine: engine, allowed: allowed, issue: &issue) { entries.append(entry) }
                // A draft, tower or tokenizer under a checkpoint is never another model.
                if names.contains("model.json") || files.contains(where: { ["ckpt", "safetensors", "gguf"].contains($0.pathExtension) }) { return }
            }
            for child in files.sorted(by: { $0.path < $1.path }) {
                let name = child.lastPathComponent
                if name.hasPrefix(".") && !(name == ".resolved" && engine.name == "splash") { continue }
                if ["blobs", "refs", "draft", "tokenizer", "target", "vision"].contains(name) { continue }
                guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink != true else { continue }
                visit(child, depth: depth + 1)
            }
        }
        visit(root, depth: 0)
        return entries.sorted { ($0.descriptor.displayName, $0.descriptor.id) < ($1.descriptor.displayName, $1.descriptor.id) }
    }

    private init?(directory: URL, files: [URL], engine: RemoteEngineDescription, allowed: [URL],
                  issue: inout EngineLibraryStatus?) {
        guard let support = engine.modelSupport else { return nil }
        func permitted(_ url: URL) -> Bool {
            let path = url.resolvingSymlinksInPath().path
            let granted = allowed.contains { path == $0.path || path.hasPrefix($0.path + "/") }
            if !granted { issue = .cacheUnavailable }
            return granted
        }
        func readable(_ file: URL) -> Bool {
            guard permitted(file), let values = try? file.resolvingSymlinksInPath().resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
            return values.isRegularFile == true && (values.fileSize ?? 0) > 0
        }
        func metadata(_ url: URL) -> [String: Any]? {
            guard readable(url), let size = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= 16 << 20, let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        func weights(_ folder: URL, _ suffix: String) -> Bool {
            guard permitted(folder), let list = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { return false }
            let shards = list.filter { $0.pathExtension.lowercased() == suffix }
            guard !shards.isEmpty, shards.allSatisfy(readable) else { return false }
            if engine.name == "magnitude" {
                guard shards.allSatisfy({ (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true })
                else { return false }
                let targets = shards.map(\.lastPathComponent).filter {
                    $0.lowercased() != "deepseek-v4.1-flash-1214-dspark.gguf"
                }.sorted()
                guard let first = targets.first, shards.count - targets.count <= 1,
                      !first.lowercased().hasPrefix("mmproj-") else { return false }
                guard let suffix = first.range(of: #"-[0-9]{5}-of-[0-9]{5}\.gguf$"#, options: .regularExpression)
                else { return targets.count == 1 }
                let stem = String(first[..<suffix.lowerBound])
                return !stem.isEmpty && targets.count > 1 && targets.enumerated().allSatisfy { index, name in
                    name == stem + String(format: "-%05d-of-%05d.gguf", index + 1, targets.count)
                }
            }
            if suffix == "safetensors", let index = list.first(where: { $0.lastPathComponent == "model.safetensors.index.json" }) {
                guard let map = metadata(index)?["weight_map"] as? [String: String], !map.isEmpty else { return false }
                return Set(map.values).isSubset(of: Set(shards.map(\.lastPathComponent)))
            }
            return true
        }
        guard files.allSatisfy(permitted) else { return nil }
        self.directory = directory
        var label = directory.lastPathComponent
        if directory.deletingLastPathComponent().lastPathComponent == "snapshots" {
            label = directory.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                .replacingOccurrences(of: "models--", with: "").replacingOccurrences(of: "--", with: "/")
        }
        let type: String
        let format: String
        var context: Int?
        if engine.name == "local-code" {
            guard let family = LocalCodeEngine.checkpointArchitecture(in: directory) else { return nil }
            type = family
            format = "local-code"
            tokenizer = directory
        } else {
            guard let config = metadata(directory.appending(path: "config.json")),
                  let architecture = config["model_type"] as? String, architecture != "gpt_oss" else { return nil }
            type = architecture
            let text = config["text_config"] as? [String: Any] ?? config
            context = text["max_position_embeddings"] as? Int ?? text["model_max_length"] as? Int
            let assembly = engine.name == "splash" ? metadata(directory.appending(path: "model.json")) : nil
            let nested = directory.appending(path: "tokenizer")
            tokenizer = engine.name == "splash" && !readable(directory.appending(path: "tokenizer.json")) ? nested : directory
            guard readable(tokenizer.appending(path: "tokenizer.json")),
                  let settings = metadata(tokenizer.appending(path: "tokenizer_config.json")),
                  settings["chat_template"] != nil || readable(tokenizer.appending(path: "chat_template.jinja"))
                    || readable(tokenizer.appending(path: "chat_template.json")) || type.hasPrefix("deepseek_v41")
            else { return nil }
            if engine.name == "splash" {
                let draft = directory.appending(path: "draft")
                guard readable(draft.appending(path: "config.json")), weights(draft, "safetensors") else { return nil }
                if let model = assembly?["model"] as? String, !model.isEmpty, !model.hasPrefix("/") { label = model }
            }
            if engine.name == "layr" {
                guard text["hidden_size"] as? Int == 2048, text["num_hidden_layers"] as? Int == 40,
                      text["num_experts"] as? Int == 256 else { return nil }
                context = min(context ?? 32768, 32768)
            }
            let target = assembly == nil ? directory : directory.appending(path: "target")
            if engine.name == "magnitude" || assembly?["target_format"] as? String == "gguf" {
                guard weights(target, "gguf") else { return nil }
                format = "gguf"
            } else {
                guard weights(target, "safetensors") else { return nil }
                let quantization = config["quantization"] as? [String: Any] ?? config["quantization_config"] as? [String: Any]
                format = quantization?["mode"] as? String ?? (quantization == nil && assembly == nil ? "unquantized" : "affine")
            }
        }
        guard support.architectures.contains(type), support.weightFormats.contains(format) else { return nil }
        // The same folder can arrive from a picker or a directory listing.
        // Normalize trailing slashes and symlinks before deriving its identity.
        let path = directory.resolvingSymlinksInPath().standardizedFileURL.pathComponents.joined(separator: "/")
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        descriptor = LibraryModel(engine: engine.name, key: digest, displayName: label, architecture: type,
                                  weightFormat: format, contextLength: context.flatMap { $0 > 0 ? $0 : nil })
    }
}

/// Only this side of the agent resolves an ID into a directory. Pass the same
/// URL to inspections, crash recovery, memory admission and generation.
struct CompanionEngine: LibraryEngine {
    let worker: ProcessEngine
    let entries: [LibraryEntry]
    var libraryStatus: EngineLibraryStatus?
    var name: String { worker.name }
    var buildInfo: EngineBuildInfo? { worker.buildInfo }
    var modelSupport: EngineModelSupport? { worker.modelSupport }
    var samplingSettings: Set<SamplingSetting> { worker.samplingSettings }
    var isExclusive: Bool { worker.isExclusive }
    var acceptsMemoryLimit: Bool { worker.acceptsMemoryLimit }
    var library: [LibraryModel] { entries.map(\.descriptor) }

    private func resolve(_ reference: EngineModel) throws -> (EngineModel, URL) {
        guard let entry = entries.first(where: { $0.descriptor.reference == reference }) else {
            throw ChatError.engine("This model is unavailable in the selected engine library.")
        }
        return (EngineModel(id: reference.id, directory: entry.directory), entry.tokenizer)
    }

    func resetCrashCount(of model: EngineModel) async {
        if let local = try? resolve(model).0 { await worker.resetCrashCount(of: local) }
    }
    func canServe(_ model: EngineModel) async -> Bool {
        guard let local = try? resolve(model).0 else { return false }
        return await worker.canServe(local)
    }
    func loadBytes(_ model: EngineModel) async throws -> Int {
        try await worker.loadBytes(resolve(model).0)
    }
    func minimumMemoryLimit(_ model: EngineModel) async throws -> Int {
        try await worker.minimumMemoryLimit(resolve(model).0)
    }
    func open(_ model: EngineModel) async throws -> any LoadedModel {
        try await open(model, memoryLimit: nil)
    }
    func open(_ model: EngineModel, memoryLimit: Int?) async throws -> any LoadedModel {
        let (local, tokenizer) = try resolve(model)
        let loaded = try await worker.open(local, memoryLimit: memoryLimit)
        if let chat = loaded as? any ChatModel { return chat }
        do { return try await TokenChatModel(engine: loaded, model: local, tokenizerDirectory: tokenizer) }
        catch {
            await loaded.close()
            throw error
        }
    }
}
