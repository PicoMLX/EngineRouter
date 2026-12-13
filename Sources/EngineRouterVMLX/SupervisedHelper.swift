#if os(macOS)
import EngineRouterRemote
import Foundation

extension VMLXEngine {
    /// Translate the helper's batching protocol in the agent. The only
    /// child is the process that holds the weights, so the agent records,
    /// kills and waits for that exact process before reopening a model.
    public static func supervised(_ helper: EngineProcess, version: String) -> EngineProcess {
        let requests = Pipe()
        let replies = Pipe()
        // Capture only the server ends. Dropping the client must send EOF.
        let input = requests.fileHandleForReading
        let output = replies.fileHandleForWriting
        Task {
            defer {
                try? input.close()
                try? output.close()
            }
            do {
                let engine = try await VMLXEngine(
                    connection: HelperConnection(toHelper: helper.toProcess, fromHelper: helper.fromProcess),
                    onUnexpectedExit: {
                        // Signal a disconnect before pending calls can report
                        // a model error. A broken pipe needn't mean an exit.
                        try? output.close()
                        helper.kill()
                    })
                guard engine.modelSupport != nil else { throw VMLXError.launch("Missing vMLX model support.") }
                await EngineServer(engines: [engine], version: version).serve(input: input, output: output)
            } catch {
                helper.kill()
            }
        }
        return EngineProcess(
            toProcess: requests.fileHandleForWriting, fromProcess: replies.fileHandleForReading,
            exited: helper.exited, kill: helper.kill)
    }
}
#endif
