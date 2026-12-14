import EngineRouter
import EngineRouterRemote
import Foundation
import Testing

struct EngineRecordTests {
    private let magnitude = RemoteEngineDescription(StubEngine(
        name: "magnitude", modelSupport: EngineModelSupport(architectures: ["lfm2"], weightFormats: ["gguf"]),
        isExclusive: true, samplingSettings: [.topK, .minP, .seed]))

    @Test("The picker keeps engine order and capabilities while ignoring unknown workers")
    func supportedEngines() throws {
        let vmlx = RemoteEngineDescription(StubEngine(name: "vmlx"))
        let unknown = RemoteEngineDescription(StubEngine(name: "future-engine"))
        let data = try JSONEncoder().encode([vmlx, unknown, magnitude])
        #expect(EngineRecord.decode(data) == [vmlx, magnitude])
    }

    @Test("A library built on a newer Mac only appears on supported systems")
    func platformRequirements() throws {
        let tensorFold = RemoteEngineDescription(StubEngine(name: "tensorfold"))
        let mlxServe = RemoteEngineDescription(StubEngine(name: "mlx-serve"))
        let localCode = RemoteEngineDescription(StubEngine(name: "local-code"))
        let data = try JSONEncoder().encode([tensorFold, mlxServe, localCode])
        var expected: [RemoteEngineDescription] = []
        if #available(macOS 26, *) { expected.append(tensorFold) }
        if #available(macOS 26.2, *) { expected.append(mlxServe) }
        if #available(macOS 27, *) { expected.append(localCode) }
        #expect(EngineRecord.decode(data) == expected)
    }

    @Test("A worker must contain a binary for the running architecture")
    func nativeBinary() throws {
        let executable = try #require(Bundle.main.executableURL)
        #expect(Engines.supportsCurrentArchitecture(at: executable))
        #expect(!Engines.supportsCurrentArchitecture(at: executable.appendingPathExtension("missing")))
        #expect(!Engines.supportsCurrentArchitecture(at: URL(fileURLWithPath: #filePath)))
    }

    @Test("A truncated engine record cannot advertise a partial list")
    func damagedRecord() throws {
        var data = try JSONEncoder().encode([magnitude])
        data.removeLast()
        #expect(EngineRecord.decode(data).isEmpty)
    }

    @Test("A worker cannot publish another engine's capabilities")
    func workerIdentity() throws {
        let data = try JSONEncoder().encode(magnitude)
        #expect(try EngineRecord.decodeDescription(data, for: "magnitude") == magnitude)
        #expect {
            try EngineRecord.decodeDescription(data, for: "tensorfold")
        } throws: { error in
            guard case EngineAppError.notDescribed("tensorfold") = error else { return false }
            return true
        }
    }
}
