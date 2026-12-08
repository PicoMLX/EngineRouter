#if os(macOS)
import Darwin
@testable import EngineRouter
import Testing

struct EngineModelSupportTests {
    @Test
    func readsANativeReport() {
        let json = #"{"architectures":["qwen3_5","gemma3","gemma3"],"weightFormats":["affine","nvfp4"]}"#
        #expect(json.withCString(EngineModelSupport.decodeNative) ==
            EngineModelSupport(architectures: ["qwen3_5", "gemma3"], weightFormats: ["affine", "nvfp4"]))
    }

    @Test(arguments: [
        "{}", "invalid", #"{"architectures":"qwen3","weightFormats":["affine"]}"#,
        #"{"architectures":[],"weightFormats":["affine"]}"#, #"{"architectures":["qwen3"],"weightFormats":[]}"#,
    ])
    func ignoresAReportThatSaysNothing(json: String) {
        #expect(json.withCString(EngineModelSupport.decodeNative) == nil)
    }

    @Test
    func allowsLibrariesThatCantSay() throws {
        let handle = try #require(dlopen(nil, RTLD_NOW))
        defer { dlclose(handle) }
        #expect(EngineModelSupport.loadNative(from: handle, symbol: "pico_model_support_absent_fixture") == nil)
        #expect(EngineModelSupport.decodeNative(nil) == nil)
    }
}
#endif
