import EngineRouter
import Foundation
import SplashRuntime
import Synchronization
import Tokenizers

struct NativeEngine: InferenceEngine {
    let name = "splash"
    let buildInfo: EngineBuildInfo? = .init(revision: revision, tag: "1.9.3", dirty: true)
    let samplingSettings: Set<SamplingSetting> = [.topK, .minP, .seed]
    let modelSupport: EngineModelSupport? = .init(
        architectures: [
            "qwen3_5", "qwen3_5_text", "qwen3_5_moe", "qwen3_5_moe_text",
            "qwen4_moe", "qwen4_moe_text", "qwen4_exp", "qwen4_exp_text",
            "muse_glimmer", "muse_glimmer_text", "flint", "inkling2_loop", "inkling2_loop_text", "mistral_large5",
        ], weightFormats: ["affine", "gguf"])

    func loadBytes(_ model: EngineModel) async throws -> Int {
        try Assembly(model.directory).bytes
    }

    func open(_ model: EngineModel) async throws -> any LoadedModel {
        let assembly = try Assembly(model.directory)
        let tokenizer = try await AutoTokenizer.from(modelFolder: assembly.tokenizer, strict: false)
        let runtime = Runtime(assembly)
        let ready = try await runtime.start()
        return SplashModel(tokenizer: tokenizer, runtime: runtime, ready: ready)
    }
}

// Accept an installed Splash assembly or an ordinary Pico MLX folder with
// its matching draft/ alongside the target shards. Never edit the model.
final class Assembly: Sendable {
    let root: URL
    let tokenizer: URL
    let bytes: Int
    private let temporary: Bool

    init(_ directory: URL) throws {
        let files = FileManager.default
        guard directory.isFileURL else { throw WorkerError("Splash needs a local model") }
        let draft = directory.appending(path: "draft")
        let draftBytes = try draft.weightBytes()
        let installed = files.fileExists(atPath: directory.appending(path: "model.json").path)
        tokenizer = directory.hasTokenizer ? directory : directory.appending(path: "tokenizer")
        guard tokenizer.hasTokenizer else { throw WorkerError("Splash needs local tokenizer files") }
        temporary = !installed
        if installed {
            root = directory
            let data = try Data(contentsOf: root.appending(path: "model.json"))
            let record = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let gguf = record?["target_format"] as? String == "gguf"
            bytes = try draftBytes + root.appending(path: "target").weightBytes(gguf ? "gguf" : "safetensors")
        } else {
            bytes = try draftBytes + directory.weightBytes()
            root = files.temporaryDirectory.appending(path: UUID().uuidString)
            try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                for (name, url) in [("target", directory), ("draft", draft),
                                    ("config.json", directory.appending(path: "config.json"))] {
                    try files.createSymbolicLink(at: root.appending(path: name), withDestinationURL: url)
                }
                let metadata = try JSONSerialization.data(withJSONObject: [
                    "version": 1, "model": directory.lastPathComponent,
                    "target_format": "mlx-affine", "vision_format": "none",
                ])
                try metadata.write(to: root.appending(path: "model.json"))
            } catch {
                try? files.removeItem(at: root)
                throw error
            }
        }
        guard splash_supports(root.path) else {
            if temporary { try? files.removeItem(at: root) }
            throw WorkerError("Splash needs a supported target and a matching DFlash2 draft")
        }
    }

    deinit {
        if temporary { try? FileManager.default.removeItem(at: root) }
    }
}

// Blocking reads and writes stay off Swift's cooperative pool. Only one
// request owns the reader at a time. Cancellation can still write while a
// request is in prefill. Drain its terminal event before serving the next.
private final class Runtime: Sendable {
    let assembly: Assembly
    let commands = Pipe()
    let events = Pipe()
    let reader = DispatchQueue(label: "Splash.read")
    let writer = DispatchQueue(label: "Splash.write")
    let done = DispatchGroup()

    init(_ assembly: Assembly) {
        self.assembly = assembly
        for pipe in [commands, events] {
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }
    }

    func start() async throws -> Ready {
        done.enter()
        Thread.detachNewThread { [self] in
            let input = commands.fileHandleForReading
            let output = events.fileHandleForWriting
            _ = splash_serve(assembly.root.path, input.fileDescriptor, output.fileDescriptor)
            try? input.close()
            try? output.close()
            done.leave()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                reader.async { [self] in
                    do { result.resume(returning: try Ready.read(events.fileHandleForReading)) }
                    catch {
                        stop()
                        result.resume(throwing: error)
                    }
                }
            }
        } onCancel: { self.stop() }
    }

    func send(_ frame: Frame) {
        writer.async { [self] in
            do { try commands.fileHandleForWriting.write(contentsOf: frame.bytes) }
            catch { try? commands.fileHandleForWriting.close() }
        }
    }

    func stop() {
        writer.async { [self] in try? commands.fileHandleForWriting.close() }
    }

    func close() async {
        stop()
        await withCheckedContinuation { result in
            done.notify(queue: reader) { result.resume() }
        }
    }
}

private final class RequestStateBox: Sendable {
    enum State { case waiting, sent, cancelled }
    let status = Mutex(State.waiting)
}

private struct SplashModel: TokenModel {
    let tokenizer: any Tokenizer
    let runtime: Runtime
    let ready: Ready

    func stopTokens() async throws -> Set<Int>? { ready.stops }

    func generate(_ request: EngineRequest) -> Events {
        Events { stream in
            do {
                let limit = try request.checkedLimit(context: ready.context, vocabulary: ready.vocabulary)
                let id = UInt64.random(in: 1 ... .max)
                // Install cancellation before queueing. A cancelled request that
                // has not been sent must never reach the native runtime.
                let state = RequestStateBox()
                stream.onTermination = { termination in
                    guard case .cancelled = termination else { return }
                    state.status.withLock {
                        if $0 == .sent { runtime.send(.cancel(id)) }
                        $0 = .cancelled
                    }
                }
                runtime.reader.async {
                    let sent = state.status.withLock { status in
                        guard status == .waiting else { return false }
                        runtime.send(.request(request, id: id, limit: limit))
                        status = .sent
                        return true
                    }
                    guard sent else { return }
                    do {
                        try ready.receive(runtime.events.fileHandleForReading, id: id,
                                          prompt: request.promptTokens.count, stream: stream)
                    } catch {
                        runtime.stop()
                        stream.finish(throwing: error)
                    }
                }
            } catch { stream.finish(throwing: error) }
        }
    }

    func memory() async -> EngineMemory {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        let active = result == 0 ? Int(usage.ri_phys_footprint) : runtime.assembly.bytes
        return .init(active: active, cache: 0, peak: max(active, Int(usage.ri_lifetime_max_phys_footprint)))
    }

    func trim(toFree bytes: Int) async -> Int { 0 }
    func close() async { await runtime.close() }
}
