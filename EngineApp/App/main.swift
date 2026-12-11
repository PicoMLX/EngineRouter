import Foundation

// One executable plays every part, so each carries the app's signature and its
// app group, and reads the models in the group's container:
// - the app, which a person opens to add the agent;
// - the agent, which launchd starts when Pico connects (see Agent.swift);
// - an engine's process, which the agent starts (see Engines.swift);
// - the step of the app's build that writes the engine record.
let arguments = CommandLine.arguments
switch arguments.dropFirst().first {
case "--agent":
    Agent.run()
case "--engine" where arguments.count > 2:
    Engines.serve(arguments[2], agentVersion: arguments.dropFirst(3).first)
case "--describe-engine" where arguments.count > 2:
    Engines.describe(arguments[2])
case "--write-engine-record" where arguments.count > 2:
    EngineRecord.write(to: URL(fileURLWithPath: arguments[2]))
default:
    EngineRouterApp.main()
}
