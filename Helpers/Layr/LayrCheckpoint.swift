/// Compiled into the companion and the isolated Layr worker. The companion
/// can inspect config.json without linking the worker's MLX runtime.
enum LayrCheckpoint {
    /// Qwen4Runner.vocabSize at the revision pinned in NativeWorker/build.sh.
    static let vocabularySize = 248_320
    static let contextLength = 32_768

    static func accepts(_ config: [String: Any]) -> Bool {
        let text = config["text_config"] as? [String: Any] ?? config
        guard text["hidden_size"] as? Int == 2048, text["num_hidden_layers"] as? Int == 40,
              text["vocab_size"] as? Int == vocabularySize, text["num_experts"] as? Int == 256,
              let quantization = config["quantization"] as? [String: Any] else { return false }
        return (quantization["mode"] as? String ?? "affine") == "affine"
    }
}
