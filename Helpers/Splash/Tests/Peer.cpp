// Exercise the pinned production codec without creating a model or Metal device.
#include "engine/Protocol.hpp"
#include <cassert>
#include <iostream>

using namespace splash::protocol;

static void send(EngineEvent event) {
    auto result = serializeEvent(event, {});
    assert(result);
    const auto &bytes = *result.value;
    std::cout.write(reinterpret_cast<const char *>(bytes.data()), bytes.size());
}

int main() {
    const std::vector<uint8_t> bytes(std::istreambuf_iterator<char>(std::cin), {});
    FrameParser parser({});
    auto read = [&](size_t offset) {
        auto step = parser.consume(std::span(bytes).subspan(offset));
        assert(step.frame);
        auto decoded = decodeFrame(std::move(*step.frame), {});
        assert(decoded);
        return std::pair(std::move(*decoded.value), step.consumedBytes);
    };
    auto [first, n] = read(0);
    const auto &request = std::get<RequestFrame>(first);
    assert(request.requestId == 41 && request.logicalMaxOutputTokens == 8);
    assert(request.promptTokens == std::vector<uint32_t>({22, 12, 3}));
    assert(request.sampling.seed == 42 && request.sampling.temperature == 0.6F);
    assert(request.sampling.topK == 20 && request.sampling.topP == 0.9F && request.sampling.minP == 0.1F);
    auto [second, m] = read(n);
    assert(n + m == bytes.size() && std::get<CancelFrame>(second).requestId == 41);
    send(WarmingEvent{1, 2});
    send(ReadyEvent{1, 4096, false, 500, {200, 201}, 1});
    send(StartEvent{41, 0, 2});
    send(TokensEvent{41, 0, {30}});
    send(TokensEvent{41, 1, {12, 200}});
    send(DoneEvent{41, splash::engine::EngineFinishReason::Stop, 3, 3});
    send(ErrorEvent{FailureClass::RequestError, 42, false, "rejected", "invalid prompt"});
}
