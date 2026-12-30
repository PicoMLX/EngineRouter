import EngineRouter
import EngineRouterRemote
import Foundation
import Testing

struct ModelLibraryTests {
    private func description(_ name: String) -> RemoteEngineDescription {
        RemoteEngineDescription(StubEngine(name: name, modelSupport: .init(
            architectures: ["qwen4_moe"], weightFormats: ["affine"])))
    }

    private func fixture(_ url: URL, assembly: Bool = false) throws {
        func put(_ path: String, _ text: String = "{}") throws {
            let file = url.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        try put("config.json", """
            {"model_type":"qwen4_moe","quantization":{"mode":"affine"},"text_config":{
              "hidden_size":2048,"num_hidden_layers":40,"num_experts":256,"vocab_size":248320,"max_position_embeddings":131072}}
            """)
        let prefix = assembly ? "tokenizer/" : ""
        try put(prefix + "tokenizer.json")
        try put(prefix + "tokenizer_config.json", #"{"chat_template":"test"}"#)
        if assembly {
            try put("model.json", #"{"model":"org/Qwen"}"#)
            try put("target/model.safetensors")
            try put("draft/config.json")
            try put("draft/model.safetensors")
        } else {
            try put("model.safetensors")
        }
    }

    @Test func layrRequiresRunnerVocabularyAndTopLevelQuantization() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try fixture(root)
        let layr = description("layr")
        let configURL = root.appending(path: "config.json")
        let affine = ["mode": "affine"]
        let text: [String: Any] = [
            "hidden_size": 2048, "num_hidden_layers": 40, "num_experts": 256, "vocab_size": 248_320,
        ]
        func advertised(_ fields: [String: Any]) throws -> Bool {
            var config = fields
            config["model_type"] = "qwen4_moe"
            try JSONSerialization.data(withJSONObject: config).write(to: configURL)
            return !LibraryEntry.scan(root, cache: nil, engine: layr).isEmpty
        }

        #expect(try advertised(["text_config": text, "quantization": affine]))
        var flat = text
        flat["quantization"] = ["bits": 4]
        #expect(try advertised(flat))
        var invalid = text
        invalid.removeValue(forKey: "vocab_size")
        #expect(try !advertised(["text_config": invalid, "quantization": affine]))
        invalid["vocab_size"] = 248_321
        #expect(try !advertised(["text_config": invalid, "quantization": affine]))
        #expect(try !advertised(["text_config": text, "quantization_config": affine]))
        #expect(try !advertised(["text_config": text, "quantization": ["mode": "mxfp4"]]))
    }

    @Test func linksOnlyNavigateToAnEngine() throws {
        let url = try #require(EngineLibraryLink.url(for: "mlx-serve"))
        #expect(EngineLibraryLink.engine(in: url) == "mlx-serve")
        #expect(EngineLibraryLink.url(for: "../private") == nil)
        for invalid in ["file:///private/layr", "enginerouter://libraries/layr?file=secret",
                        "enginerouter://libraries/layr/extra", "enginerouter://libraries/%2Ftmp"] {
            let link = try #require(URL(string: invalid))
            #expect(EngineLibraryLink.engine(in: link) == nil)
        }
    }

    @Test func missingAndUnreadableFoldersHaveSeparateStates() throws {
        let layr = description("layr")
        #expect(EngineLibrary(selection: nil, engine: layr).status == .noFolder)
        let data = Data(#"{"models":{"path":"/private/test","bookmark":"AA=="}}"#.utf8)
        let invalid = try JSONDecoder().decode(LibrarySettings.Selection.self, from: data)
        let library = EngineLibrary(selection: invalid, engine: layr)
        #expect(library.status == .folderUnavailable)
        #expect(library.entries.isEmpty)
    }

    @Test func snapshotUsesOnlyApprovedRootsAndStableIDs() throws {
        let temp = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = temp.appending(path: "models")
        let model = root.appending(path: "models--org--Qwen/snapshots/revision")
        try fixture(model)
        let cache = temp.appending(path: "cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let file = model.appending(path: "model.safetensors")
        let target = cache.appending(path: "weights")
        try FileManager.default.moveItem(at: file, to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        let layr = description("layr")
        var issue: EngineLibraryStatus?
        #expect(LibraryEntry.scan(root, cache: nil, engine: layr, issue: &issue).isEmpty)
        #expect(issue == .cacheUnavailable)
        let item = try #require(LibraryEntry.scan(root, cache: cache, engine: layr).first?.descriptor)
        #expect(item.displayName == "org/Qwen")
        #expect(item.contextLength == 32768)
        #expect(item == LibraryEntry.scan(model, cache: cache, engine: layr).first?.descriptor)
        #expect(item.id != LibraryEntry.scan(root, cache: cache, engine: description("vmlx")).first?.descriptor.id)
        #expect(LibraryEntry.scan(root, cache: cache, engine: description("splash")).isEmpty)
        let encoded = try JSONEncoder().encode(item.reference)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("directory"))
        #expect(try JSONDecoder().decode(EngineModel.self, from: encoded) == item.reference)
    }

    @Test func splashUsesNestedTokenizerAndRejectsForgedPaths() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try fixture(root.appending(path: ".resolved/qwen"), assembly: true)
        let splash = description("splash")
        let entries = LibraryEntry.scan(root, cache: nil, engine: splash)
        let entry = try #require(entries.first)
        #expect(entries.count == 1)
        #expect(entry.descriptor.displayName == "org/Qwen")
        #expect(entry.tokenizer.lastPathComponent == "tokenizer")
        let worker = ProcessEngine(splash) {
            Issue.record("A fabricated model reference started the worker")
            throw ChatError.incomplete
        }
        let engine = CompanionEngine(worker: worker, entries: entries, libraryStatus: .ready)
        let connection = try await RemoteEngineTests.connect(to: EngineServer(engines: [engine], version: "test"))
        defer { connection.disconnect() }
        let remote = try #require(connection.engines.first)
        #expect(remote.library == [entry.descriptor])
        #expect(remote.libraryStatus == .ready)
        let forged = EngineModel(id: entry.descriptor.id, directory: root)
        #expect(await !remote.canServe(forged))
        await #expect(throws: RemoteEngineError.self) { try await remote.open(forged) }
        try FileManager.default.removeItem(at: entry.directory.appending(path: "draft/config.json"))
        #expect(LibraryEntry.scan(root, cache: nil, engine: splash).isEmpty)
    }
}
