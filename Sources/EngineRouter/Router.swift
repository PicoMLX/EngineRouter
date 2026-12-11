import Foundation

/// Opens each model on the engine its caller names and keeps every open model
/// inside one memory budget.
///
/// The router never picks an engine: the same model can be open on two
/// engines at once, each its own entry, so a caller can move a model to
/// another engine while requests still run on the first. It never closes a
/// model on its own either. When a model does not fit, or an exclusive engine
/// needs the memory to itself, `open` throws and the caller decides what to
/// close.
public actor Router {
    /// A model open on one engine.
    private struct Key: Hashable, Comparable {
        let model: String
        let engine: String

        static func < (lhs: Key, rhs: Key) -> Bool { (lhs.model, lhs.engine) < (rhs.model, rhs.engine) }
    }

    private struct Entry {
        let engine: String
        let isExclusive: Bool
        let loadBytes: Int
        /// The limit the model opened with, when its engine takes one.
        let memoryLimit: Int?
        let opening: Task<any LoadedModel, any Error>
        /// Set once `opening` has succeeded.
        var model: (any LoadedModel)?
        /// Set while `close` is running. The entry stays until it finishes, so
        /// the model keeps its bytes and its exclusivity until it has let go.
        var closing: Task<Void, Never>?

        /// What the model takes from the budget.
        var chargedBytes: Int { memoryLimit ?? loadBytes }
    }

    private let engines: [any InferenceEngine]
    private let memoryBudget: Int
    private var entries: [Key: Entry] = [:]

    /// - Parameters:
    ///   - engines: The engines models open on, by `name`. When a name is
    ///     registered more than once, the first registration is used.
    ///   - memoryBudget: The bytes all open models may hold together.
    public init(engines: [any InferenceEngine], memoryBudget: Int) {
        self.engines = engines
        self.memoryBudget = memoryBudget
    }

    /// The names of the engines models open on, in the order they were
    /// registered, each once, available before any models open. An engine
    /// that reports nothing about its build or what it runs is listed too.
    public nonisolated var engineNames: [String] {
        var seen = Set<String>()
        return engines.map(\.name).filter { seen.insert($0).inserted }
    }

    /// Known build information by engine name, available before any models open.
    /// When a name is registered more than once, the first registration supplies it.
    public nonisolated func engineBuildInfos() -> [String: EngineBuildInfo] {
        Dictionary(engines.map { ($0.name, $0.buildInfo) }, uniquingKeysWith: { first, _ in first })
            .compactMapValues { $0 }
    }

    /// The architectures and weight formats each engine says it runs, by
    /// engine name, available before any models open. Engines that can't say
    /// are left out. When a name is registered more than once, the first
    /// registration supplies it.
    public nonisolated func engineModelSupport() -> [String: EngineModelSupport] {
        Dictionary(engines.map { ($0.name, $0.modelSupport) }, uniquingKeysWith: { first, _ in first })
            .compactMapValues { $0 }
    }

    /// The sampling settings each engine honours beyond temperature and
    /// top-p, by engine name, available before any models open. When a name
    /// is registered more than once, the first registration supplies it.
    public nonisolated func engineSamplingSettings() -> [String: Set<SamplingSetting>] {
        Dictionary(engines.map { ($0.name, $0.samplingSettings) }, uniquingKeysWith: { first, _ in first })
    }

    /// Opens `model` on the engine registered as `engine`, or returns it when
    /// it is already open or opening there. A model that is closing there
    /// finishes closing first and then opens afresh. The router doesn't ask
    /// the engine's `canServe`, and it never tries another engine: an engine
    /// that can't run the model fails with its own error.
    ///
    /// With a `memoryLimit`, an engine that `acceptsMemoryLimit` holds the
    /// model to it: its weights and everything it allocates for requests. The
    /// router then charges the limit rather than `loadBytes`, and refuses a
    /// limit below the engine's `minimumMemoryLimit` for the model before
    /// anything loads. An engine that takes no
    /// limit opens the model without one. A model that is already open keeps
    /// the limit it opened with.
    public func open(_ model: EngineModel, on engine: String, memoryLimit: Int? = nil) async throws -> any LoadedModel {
        let key = Key(model: model.id, engine: engine)
        if let loaded = try await existing(key) { return loaded }

        guard let engine = engines.first(where: { $0.name == engine }) else {
            throw RouterError.unknownEngine(engine)
        }
        let bytes = try await engine.loadBytes(model)
        let limit = engine.acceptsMemoryLimit ? memoryLimit.flatMap { $0 > 0 ? $0 : nil } : nil
        if let limit {
            let minimum = try await engine.minimumMemoryLimit(model)
            if limit < minimum {
                throw RouterError.memoryLimitBelowMinimum(model: model.id, memoryLimit: limit, minimum: minimum)
            }
        }

        // Another caller may have opened this model during the awaits above.
        if let loaded = try await existing(key) { return loaded }
        try admit(engine, bytes: limit ?? bytes)

        // No suspension between `admit` and this insert, so two openers cannot
        // both take the same free budget.
        let opening = Task { try await engine.open(model, memoryLimit: limit) }
        entries[key] = Entry(
            engine: engine.name, isExclusive: engine.isExclusive, loadBytes: bytes, memoryLimit: limit,
            opening: opening)
        do {
            let loaded = try await opening.value
            if entries[key]?.opening == opening { entries[key]?.model = loaded }
            return loaded
        } catch {
            if entries[key]?.opening == opening { entries[key] = nil }
            throw error
        }
    }

    /// Closes the model on `engine`, then returns its bytes to the budget.
    /// The same model on another engine stays open. Does nothing for a model
    /// that is not open there.
    public func close(_ modelID: String, on engine: String) async {
        let key = Key(model: modelID, engine: engine)
        guard let entry = entries[key] else { return }
        let closing: Task<Void, Never>
        if let running = entry.closing {
            closing = running
        } else {
            closing = Task { if let model = try? await entry.opening.value { await model.close() } }
            entries[key]?.closing = closing
        }
        await closing.value
        finishClosing(key, closing)
    }

    /// The model under `key` when it is open or opening, after waiting out a
    /// close in progress; `nil` once nothing holds the key.
    private func existing(_ key: Key) async throws -> (any LoadedModel)? {
        while let entry = entries[key] {
            guard let closing = entry.closing else { return try await entry.opening.value }
            await closing.value
            // Whoever resumes first removes the entry, so this loop ends.
            finishClosing(key, closing)
        }
        return nil
    }

    private func finishClosing(_ key: Key, _ closing: Task<Void, Never>) {
        if entries[key]?.closing == closing { entries[key] = nil }
    }

    /// Every model that holds budget, sorted by ID and then engine: open,
    /// opening or closing.
    public func status() async -> [ModelStatus] {
        var result: [ModelStatus] = []
        for (key, entry) in entries.sorted(by: { $0.key < $1.key }) {
            result.append(ModelStatus(
                model: key.model, engine: entry.engine, loadBytes: entry.loadBytes, memoryLimit: entry.memoryLimit,
                memory: await entry.model?.memory()))
        }
        return result
    }

    /// Asks open models to drop caches until about `bytes` are free. Returns
    /// the bytes freed.
    public func trim(toFree bytes: Int) async -> Int {
        var freed = 0
        for entry in entries.values {
            guard freed < bytes, entry.closing == nil, let model = entry.model else { continue }
            freed += await model.trim(toFree: bytes - freed)
        }
        return freed
    }

    private func admit(_ engine: any InferenceEngine, bytes: Int) throws {
        if !entries.isEmpty, engine.isExclusive || entries.values.contains(where: \.isExclusive) {
            throw RouterError.exclusiveConflict(openModels: entries.keys.sorted().map(\.model))
        }
        let available = memoryBudget - entries.values.reduce(0) { $0 + $1.chargedBytes }
        guard bytes <= available else {
            throw RouterError.insufficientMemory(needed: bytes, available: available)
        }
    }
}

public struct ModelStatus: Sendable, Equatable {
    public var model: String
    public var engine: String
    /// The bytes the model holds once open, before any request, as its engine
    /// reported them before opening it.
    public var loadBytes: Int
    /// The most the model may hold, when it opened with a limit. The router
    /// charges this against its budget instead of `loadBytes`.
    public var memoryLimit: Int?
    /// The model's own report; `nil` while it is still opening.
    public var memory: EngineMemory?

    public init(model: String, engine: String, loadBytes: Int, memoryLimit: Int? = nil, memory: EngineMemory?) {
        self.model = model
        self.engine = engine
        self.loadBytes = loadBytes
        self.memoryLimit = memoryLimit
        self.memory = memory
    }
}

public enum RouterError: LocalizedError, Codable, Equatable, CustomStringConvertible {
    /// No engine is registered under the name the open gave.
    case unknownEngine(String)
    /// The model's charge exceeds what the budget has left.
    case insufficientMemory(needed: Int, available: Int)
    /// The model was opened with a memory limit smaller than the engine's
    /// `minimumMemoryLimit` for it.
    case memoryLimitBelowMinimum(model: String, memoryLimit: Int, minimum: Int)
    /// The model, or one of `openModels`, belongs to an exclusive engine.
    case exclusiveConflict(openModels: [String])

    public var description: String {
        switch self {
        case .unknownEngine(let engine):
            "No engine is registered as \(engine)."
        case .insufficientMemory(let needed, let available):
            "The model needs \(needed) bytes and the memory budget has \(available) left."
        case .memoryLimitBelowMinimum(let model, let memoryLimit, let minimum):
            "\(model) opens with a memory limit of at least \(minimum) bytes, more than its limit of \(memoryLimit)."
        case .exclusiveConflict(let openModels):
            "An engine that needs the machine's memory to itself cannot share it with: "
                + openModels.joined(separator: ", ") + "."
        }
    }

    /// The description, so an app that shows `localizedDescription` shows
    /// the reason instead of the error's type and case number.
    public var errorDescription: String? { description }
}
