// The whole request path of `jev decide` / POST /v1/systemone on one request body: pyjson::loads, then
// Api::systemone (wire validation, native validation, prompts, the real llama.cpp tokenizer with jev's
// MiniCPM5 splitters, call planning, choice/score answers), then the answer re-read and pretty-printed as
// `jev decide` writes it (write_answer). Only the OpenVINO model is a stand-in (stub_model.cpp).
//
// Kept across inputs, read-only: the vocabulary (tokenizer.gguf, loaded once), the stub model (its only
// state is a call counter that no answer depends on) and the Scheduler, as `jev decide` builds it
// (Scheduler(model, 0, 0): no warm-up, one request per call), so each answer depends only on its input.
#include <cstdint>
#include <cstdio>
#include <stdexcept>
#include <string>

#include "server.hpp"
#include "wire.hpp"

#ifndef JEV_TOKENIZER
#define JEV_TOKENIZER "/opt/toolchains/deps/jev-tokenizer-95575ae/tokenizer.gguf"
#endif

static void quiet(ggml_log_level, const char*, void*) {}

static Api& api() {
    static Vocab vocab(JEV_TOKENIZER);
    static Model model("", 1, 0, 0, 0);
    static Scheduler scheduler(model, 0, 0);
    static Api a{model, vocab, scheduler, "jevos-v4", 8192, ojson::object()};
    static bool once = [] { llama_log_set(&quiet, nullptr); return true; }();  // after Vocab set its own filter
    (void)once;
    return a;
}

extern "C" int LLVMFuzzerInitialize(int*, char***) {
    api();
    return 0;
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    Api& a = api();
    Value body;
    try {
        body = pyjson::loads(std::string(reinterpret_cast<const char*>(data), size));
    } catch (const pyjson::DecodeError&) {
        return 0;  // the server's 422 json_invalid
    } catch (const pyjson::BodyError&) {
        return 0;  // the server's 400
    }
    try {
        Timing tm;
        std::string out = a.systemone(body, tm);
        // `jev decide` writes the answer as json.dumps(loads(answer), ensure_ascii=False, indent=2)
        pyjson::DumpOptions pretty{2, false, ", ", ": ", false};
        std::string text = pyjson::dumps(pyjson::loads(out), pretty);
        if (text.empty()) __builtin_trap();
    } catch (const ApiError& e) {
        std::string rendered = rendered_error(e);  // the 422 body
        (void)rendered;
    } catch (const std::runtime_error& e) {
        // Vocab::tokenize's refusal: the server's 500, which upstream treats as an expected outcome
        if (std::string(e.what()) != "llama_tokenize failed") throw;
    }
    return 0;
}
