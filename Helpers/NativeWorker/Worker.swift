import EngineRouter
import EngineRouterRemote
import Foundation
import Tokenizers
#if canImport(MLXLMCommon)
import MLXLMCommon
#endif

@main
enum Worker {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { exit(EX_USAGE) }
        // Protect EngineRouter's framing from native libraries logging to stdout.
        let fd = dup(STDOUT_FILENO)
        guard fd >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { exit(EX_IOERR) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let engine = NativeEngine()
        switch CommandLine.arguments[1] {
        case "--describe-engine":
            #if canImport(MLXLMCommon)
            try Qwen4ExpMetalHeaders.validateResources()
            #endif
            try output.write(contentsOf: JSONEncoder().encode(RemoteEngineDescription(engine)))
        case "--serve-engine":
            let grants = try WorkerAccess.receive()
            defer { withExtendedLifetime(grants) {} }
            await EngineServer(engines: [engine], version: revision).serve(input: .standardInput, output: output)
        default: exit(EX_USAGE)
        }
    }
}

extension NativeEngine {
    var isExclusive: Bool { true }

    func canServe(_ model: EngineModel) async -> Bool {
        (try? await loadBytes(model)) != nil
    }
}

extension URL {
    var hasTokenizer: Bool {
        ["tokenizer.json", "tokenizer_config.json"].allSatisfy {
            FileManager.default.isReadableFile(atPath: appending(path: $0).path)
        }
    }

    func weightBytes(_ suffix: String = "safetensors") throws -> Int {
        let files = try FileManager.default.contentsOfDirectory(
            at: self, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles)
        var size = 0
        for file in files where file.pathExtension == suffix {
            let url = file.resolvingSymlinksInPath()
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let bytes = values.fileSize, bytes > 0 else {
                throw WorkerError("Invalid weight file \(file.lastPathComponent)")
            }
            size += bytes
        }
        guard size > 0 else { throw WorkerError("No \(suffix) weights in \(lastPathComponent)") }
        return size
    }
}

protocol TokenModel: LoadedModel {
    var tokenizer: any Tokenizers.Tokenizer { get }
}

extension TokenModel {
    func tokenize(_ text: String) async throws -> [Int] {
        tokenizer.encode(text: text, addSpecialTokens: false)
    }

    func detokenize(_ tokens: [Int]) async throws -> String {
        tokenizer.decode(tokens: tokens, skipSpecialTokens: false)
    }
}
