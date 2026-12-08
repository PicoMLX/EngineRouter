import Foundation

/// The models an engine runs, as it says without opening one. A model whose
/// `config.json` names one of `architectures`, with weights in one of
/// `weightFormats`, may run on the engine; for a model already downloaded,
/// `canServe` decides.
public struct EngineModelSupport: Codable, Equatable, Sendable {
    /// `config.json` `model_type` values, such as `"qwen3_5"`.
    public let architectures: Set<String>
    /// How the weights are stored: an MLX quantization mode (`"affine"`,
    /// `"mxfp4"`, `"mxfp8"` or `"nvfp4"`), `"unquantized"` for weights kept
    /// as floats, or a file format such as `"gguf"`.
    public let weightFormats: Set<String>

    public init(architectures: Set<String>, weightFormats: Set<String>) {
        self.architectures = architectures
        self.weightFormats = weightFormats
    }
}

#if os(macOS)
extension EngineModelSupport {
    /// The optional native export returns a static NUL-terminated UTF-8 JSON string.
    package static func loadNative(from handle: UnsafeMutableRawPointer, symbol: String) -> Self? {
        typealias ModelSupport = @convention(c) () -> UnsafePointer<CChar>?
        guard let address = dlsym(handle, symbol) else { return nil }
        return decodeNative(unsafeBitCast(address, to: ModelSupport.self)())
    }

    /// A report that names no architecture or no format says nothing, so it is none.
    static func decodeNative(_ json: UnsafePointer<CChar>?) -> Self? {
        guard let json, let string = String(validatingCString: json),
            let support = try? JSONDecoder().decode(Self.self, from: Data(string.utf8)),
            !support.architectures.isEmpty, !support.weightFormats.isEmpty
        else { return nil }
        return support
    }
}
#endif
