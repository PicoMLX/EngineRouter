import EngineRouter
import Foundation

// Splash runtime/engine/Protocol.hpp v21. Only text generation and cancel
// travel in this direction. The companion never opens a network listener.
struct Frame {
    let type: UInt16
    let data: Data
    static let invalid = WorkerError("Invalid Splash runtime message")

    static func request(_ request: EngineRequest, id: UInt64, limit: Int) -> Frame {
        var body = Data()
        let timeout: UInt64 = 86_400_000_000
        body.put(id)
        body.append(contentsOf: [1, 0]) // normal priority, unconstrained
        body.put(UInt64(Date().timeIntervalSince1970 * 1e6) + timeout)
        body.put(timeout)
        body.put(UInt32(limit))
        body.put(UInt32(request.promptTokens.count))
        body.put(UInt32(0)) // image spans
        body.put((request.temperature ?? 1).bitPattern)
        body.put((request.topP ?? 1).bitPattern)
        body.put(UInt32(request.topK ?? 0))
        body.put(Float(0).bitPattern)
        body.put(Float(0).bitPattern)
        body.put(Float(1).bitPattern)
        body.put((request.minP ?? 0).bitPattern)
        body.put(request.seed ?? UInt64.random(in: .min ... .max))
        body.append(Data(count: 28)) // no scores, generation suffix, flags or salt
        body.put(UInt32.max) // no thinking budget
        body.append(Data(count: 16)) // no thinking boundaries or head
        body.append(Data(repeating: 255, count: 20)) // no call opening
        for token in request.promptTokens { body.put(UInt32(token)) }
        return Frame(type: 1, data: body)
    }

    static func cancel(_ id: UInt64) -> Frame {
        var body = Data()
        body.put(id)
        return Frame(type: 2, data: body)
    }

    var bytes: Data {
        var result = Data("SPLH".utf8)
        result.put(UInt16(21))
        result.put(type)
        result.put(UInt64(data.count))
        result.append(data)
        return result
    }

    static func read(_ input: FileHandle) throws -> Frame {
        func exactly(_ count: Int) throws -> Data {
            var bytes = Data()
            while bytes.count < count {
                guard let chunk = try input.read(upToCount: count - bytes.count), !chunk.isEmpty
                else { throw WorkerError("Splash runtime disconnected") }
                bytes.append(chunk)
            }
            return bytes
        }
        let header = try exactly(16)
        let length: UInt64 = try header.get(8)
        guard header.prefix(4) == Data("SPLH".utf8), try header.get(4) == UInt16(21),
            length <= 4 << 20 else { throw invalid }
        return try Frame(type: header.get(6), data: exactly(Int(length)))
    }
}

extension Data {
    fileprivate mutating func put<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    func get<T: FixedWidthInteger>(_ offset: Int) throws -> T {
        guard count >= offset + MemoryLayout<T>.size else { throw Frame.invalid }
        return withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    func word(_ offset: Int) throws -> Int { Int(try get(offset) as UInt32) }

    func tokens(_ offset: Int) throws -> [Int] {
        let n = try word(offset)
        guard n > 0, n <= (count - offset - 4) / 4 else { throw Frame.invalid }
        return try (0..<n).map { try word(offset + 4 + $0 * 4) }
    }
}

struct Ready: Sendable {
    let context: Int
    let vocabulary: Int
    let stops: Set<Int>

    static func read(_ input: FileHandle) throws -> Ready {
        while true {
            let frame = try Frame.read(input)
            switch frame.type {
            case 0x10a: continue // warming up
            case 0x109: throw WorkerError(String(decoding: frame.data.dropFirst(26), as: UTF8.self))
            case 0x100:
                return try Ready(context: frame.data.word(4), vocabulary: frame.data.word(9),
                                 stops: Set(frame.data.tokens(17)))
            default: throw Frame.invalid
            }
        }
    }

    func receive(_ input: FileHandle, id: UInt64, prompt: Int, stream: Events.Continuation) throws {
        var reply = Reply(stream: stream, stops: stops)
        var cached = 0
        var offset = 0
        while true {
            let frame = try Frame.read(input)
            let data = frame.data
            if frame.type == 0x105 {
                let error = WorkerError(String(decoding: data.dropFirst(27 + (try data.word(19))), as: UTF8.self))
                guard data.first == 1, try data.get(6) == id else { throw error }
                stream.finish(throwing: error)
                return
            }
            guard try data.get(0) == id else { throw Frame.invalid }
            switch frame.type {
            case 0x101:
                cached = try data.word(12)
                guard cached <= prompt else { throw Frame.invalid }
            case 0x102:
                guard try data.word(8) == offset else { throw Frame.invalid }
                let tokens = try data.tokens(12)
                offset += tokens.count
                reply.send(tokens)
            case 0x104:
                let reason: UInt8 = try data.get(8)
                switch reason {
                case 0, 1: reply.finish(stopped: reason == 0, prompt: prompt, cached: cached)
                case 2: stream.finish(throwing: CancellationError())
                default: throw Frame.invalid
                }
                return
            default: throw Frame.invalid
            }
        }
    }
}
