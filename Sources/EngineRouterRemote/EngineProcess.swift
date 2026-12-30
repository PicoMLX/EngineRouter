#if os(macOS)
import Darwin
import Foundation
import Synchronization

/// A process that serves one engine for a ``ProcessEngine``: the pipes to it,
/// and its exit.
///
/// The process serves its engine with an ``EngineServer`` over its standard
/// input and output, and exits once its input ends.
public struct EngineProcess: Sendable {
    /// Where requests to the process are written.
    public let toProcess: FileHandle
    /// Where its answers are read.
    public let fromProcess: FileHandle
    /// Returns once the process has exited.
    public let exited: @Sendable () async -> Void
    /// Ends the process at once.
    public let kill: @Sendable () -> Void

    public init(
        toProcess: FileHandle, fromProcess: FileHandle, exited: @escaping @Sendable () async -> Void,
        kill: @escaping @Sendable () -> Void
    ) {
        self.toProcess = toProcess
        self.fromProcess = fromProcess
        self.exited = exited
        self.kill = kill
    }

    /// Starts `executable` with `arguments`.
    ///
    /// - Parameter record: Keeps the process's ID while it runs, so that an
    ///   agent that starts after this one crashed can wait for it to exit.
    public static func start(executable: URL, arguments: [String], record: ProcessRecord? = nil, folders: [URL] = []) throws -> EngineProcess {
        let toProcess = Pipe()
        let fromProcess = Pipe()
        // `Process` gives a child only its standard input, output and error, so
        // an engine's process started later doesn't hold this one's pipes open.
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let grants = try folders.map { try $0.bookmarkData(options: []) }
        if !grants.isEmpty {
            var environment = ProcessInfo.processInfo.environment
            environment[WorkerAccess.marker] = String(grants.count)
            process.environment = environment
        }
        process.standardInput = toProcess
        process.standardOutput = fromProcess
        let exit = ExitSignal()
        process.terminationHandler = { finished in
            record?.remove(finished.processIdentifier)
            exit.signal()
        }
        try process.run()
        record?.add(process.processIdentifier)
        if !grants.isEmpty {
            let pipe = toProcess.fileHandleForWriting
            _ = fcntl(pipe.fileDescriptor, F_SETNOSIGPIPE, 1)
            do { try WorkerAccess.write(grants, to: pipe) }
            catch {
                process.terminate()
                process.waitUntilExit()
                throw error
            }
        }
        return EngineProcess(
            toProcess: toProcess.fileHandleForWriting, fromProcess: fromProcess.fileHandleForReading,
            exited: { await exit.wait() },
            kill: {
                // Held until then, and not signalled once reaped, when the ID may name another process.
                guard !exit.hasSignalled else { return }
                Darwin.kill(process.processIdentifier, SIGKILL)
            })
    }
}

/// The engine processes an agent has started that still run, kept in a file.
///
/// An agent that starts after another one crashed waits for that one's
/// processes to exit before it serves: until they have, the models open in
/// them may still hold memory, which the app that used them counts as taken.
public final class ProcessRecord: Sendable {
    private struct Entry: Codable, Hashable {
        var pid: Int32
        /// When the process started, in microseconds, so that a later
        /// process with the same ID isn't taken for it.
        var started: UInt64
    }

    private let url: URL
    private let entries = Mutex<Set<Entry>>([])

    /// - Parameter url: The file. Its folder is made when needed.
    public init(url: URL) {
        self.url = url
    }

    private var recorded: [Entry] {
        (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))) ?? []
    }

    /// A draining agent may refuse XPC while its workers are still in use.
    /// Check the on-disk record without modifying it or signalling processes.
    public var hasRunningProcesses: Bool { recorded.contains(where: Self.isRunning) }

    /// Returns once every process the file names has exited. One still
    /// running after `grace` is ended.
    public func waitForEarlierProcesses(grace: Duration) async {
        let earlier = recorded
        let deadline = ContinuousClock.now + grace
        var ended = false
        while case let running = earlier.filter(Self.isRunning), !running.isEmpty {
            if !ended, ContinuousClock.now >= deadline {
                for entry in running { Darwin.kill(entry.pid, SIGKILL) }
                ended = true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        entries.withLock { save($0) }
    }

    func add(_ pid: pid_t) {
        guard let started = Self.startTime(of: pid) else { return }
        entries.withLock { entries in
            entries.insert(Entry(pid: pid, started: started))
            save(entries)
        }
    }

    func remove(_ pid: pid_t) {
        entries.withLock { entries in
            entries = entries.filter { $0.pid != pid }
            save(entries)
        }
    }

    /// Written under the lock, so the file ends with the latest entries.
    private func save(_ entries: Set<Entry>) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(Array(entries)).write(to: url, options: .atomic)
    }

    private static func isRunning(_ entry: Entry) -> Bool {
        startTime(of: entry.pid) == entry.started
    }

    private static func startTime(of pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }
}

/// Wakes everything waiting for something to happen once it has, and
/// anything that waits afterwards at once.
final class ExitSignal: Sendable {
    private struct State {
        var signalled = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var hasSignalled: Bool { state.withLock { $0.signalled } }

    func signal() {
        let waiters = state.withLock { state in
            state.signalled = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let signalled = state.withLock { state in
                if !state.signalled { state.waiters.append(continuation) }
                return state.signalled
            }
            if signalled { continuation.resume() }
        }
    }
}
#endif
