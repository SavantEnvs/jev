// The model-free part of a request: what `jev decide` (src/main.cpp) and Api::systemone run before any
// tokenizer or model: pyjson::loads, check_wire (pydantic's wire model), to_native per question,
// check_native, render_state, and the 422 body (rendered_error), plus the pretty json.dumps `jev decide`
// writes answers with. No tokenizer, no model: far faster per input than fuzz_systemone. No state is
// kept across inputs.
#include <cstdint>
#include <string>
#include <vector>

#include "prompt.hpp"
#include "server.hpp"
#include "wire.hpp"

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    Value body;
    try {
        body = pyjson::loads(std::string(reinterpret_cast<const char*>(data), size));
    } catch (const pyjson::DecodeError&) {
        return 0;
    } catch (const pyjson::BodyError&) {
        return 0;
    }
    pyjson::DumpOptions pretty{2, false, ", ", ": ", false};
    try {
        (void)pyjson::dumps(body, pretty);
    } catch (const pyjson::NanError&) {
    }
    try {
        Errs errs;
        check_wire(body, errs);
        if (!errs.empty()) throw unprocessable(std::move(errs));
        const Value& state = *body.get("state");
        std::vector<NativeQuestion> qs;
        for (auto& [qid, q] : body.get("questions")->dict) qs.push_back(to_native(qid, q));
        check_native(state, qs, errs);
        if (!errs.empty()) throw unprocessable(std::move(errs));
        std::string state_text = render_state(state);
        for (auto& q : qs) (void)surrogate_error(binary_prompt("<s>", state_text, q.instructions));
    } catch (const ApiError& e) {
        (void)rendered_error(e);
    }
    return 0;
}
