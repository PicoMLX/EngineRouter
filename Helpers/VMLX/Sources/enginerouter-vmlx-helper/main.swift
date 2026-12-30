import Darwin
import EngineRouterVMLXService
#if PICO_VMLX_COMPANION
import Dispatch

// A live parent can close stdin to request a graceful shutdown. If the
// parent dies, waiting for a pending load on EOF could leave an orphan
// holding weights while the replacement starts. Observe the parent
// independently of stdin, the server actor and MLX.
let grants = try WorkerAccess.receive()
let parentPID = getppid()
guard parentPID > 1 else { _exit(EXIT_FAILURE) }
let parentExit = DispatchSource.makeProcessSource(
    identifier: parentPID, eventMask: .exit,
    queue: DispatchQueue(label: "enginerouter.vmlx.parent-exit", qos: .userInitiated))
parentExit.setEventHandler { _exit(EXIT_FAILURE) }
parentExit.setRegistrationHandler {
    // Registration is asynchronous. The parent may already have exited.
    if getppid() != parentPID { _exit(EXIT_FAILURE) }
}
parentExit.activate()
#endif

// Standard output carries protocol frames and nothing else. Keep a private
// descriptor for the frames and point descriptor 1 at standard error, so a
// stray print() anywhere in the process cannot corrupt the stream.
let protocolFD = dup(STDOUT_FILENO)
guard protocolFD >= 0 else {
    fputs("enginerouter-vmlx-helper: could not duplicate standard output: \(String(cString: strerror(errno)))\n", stderr)
    exit(1)
}
dup2(STDERR_FILENO, STDOUT_FILENO)
// A client that goes away must surface as a write error, not a SIGPIPE death.
for fd in [STDOUT_FILENO, STDERR_FILENO] { _ = fcntl(fd, F_SETNOSIGPIPE, 1) }

let status = await VMLXHelper.serve(input: STDIN_FILENO, output: protocolFD)
#if PICO_VMLX_COMPANION
// Keep the source alive through pending loads and model shutdown.
withExtendedLifetime(grants) {}
parentExit.cancel()
#endif
exit(status)
