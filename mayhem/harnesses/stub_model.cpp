// A stand-in for src/model.cpp (the OpenVINO model) for the fuzz harnesses: the real model needs the
// 630 MB INT8 weights and the OpenVINO runtime, tens of ms and ~1 GB per call. Model is a pimpl
// (src/model.hpp), so this file replaces model.cpp at link time without touching upstream code.
//
// score_batch plans each request's calls (calls.hpp plan_calls) and builds each call's prefix tree
// (tree.hpp prompt_tree) exactly as model.cpp's score_one/run do, so that request-dependent logic is
// exercised; the answer per job is a deterministic P(yes) in [0, 1] derived from its tokens (the real
// model's outputs are sigmoids, always in [0, 1], so choose()/rate() see only values they can get).
#include <cstdint>
#include <stdexcept>

#include "calls.hpp"
#include "model.hpp"
#include "tree.hpp"

struct Model::Impl {
    size_t calls = 0;
};

Model::Model(const std::filesystem::path&, int, size_t, size_t, size_t) : impl_(std::make_unique<Impl>()) {}
Model::~Model() = default;

static double p_of(const Tokens& t) {
    uint64_t h = 1469598103934665603ULL;  // FNV-1a over the token ids
    for (int32_t id : t) {
        h ^= static_cast<uint32_t>(id);
        h *= 1099511628211ULL;
    }
    return static_cast<double>(h >> 11) / static_cast<double>(1ULL << 53);
}

std::vector<std::vector<double>> Model::score_batch(const std::vector<const ScoreRequest*>& reqs) {
    std::vector<std::vector<double>> out;
    for (const ScoreRequest* r : reqs) {
        std::vector<double> ps(r->jobs.size());
        std::vector<const Tokens*> prompts;
        for (auto& j : r->jobs) prompts.push_back(&j.tokens);
        if (r->prefix.empty()) {
            for (size_t i = 0; i < r->jobs.size(); ++i) ps[i] = p_of(r->jobs[i].tokens);
        } else {
            const size_t P = r->prefix.size();
            for (const Call& call : plan_calls(0, P, prompts, PIECE_TOKENS, CALL_TOKENS, r->jobs.size())) {
                if (call.state_from > call.state_to || call.state_to > P) throw std::logic_error("plan_calls: a state piece out of the prefix");
                std::vector<const Tokens*> pieces;
                for (size_t q : call.questions) pieces.push_back(&r->jobs.at(q).tokens);
                if (!pieces.empty()) {
                    PromptTree t = prompt_tree(pieces, P);
                    if (t.leaf.size() != pieces.size()) throw std::logic_error("prompt_tree: not one leaf per prompt");
                }
                for (size_t q : call.questions) ps.at(q) = p_of(r->jobs[q].tokens);
                ++impl_->calls;
            }
        }
        out.push_back(std::move(ps));
    }
    return out;
}

bool Model::is_warm(size_t) const { return true; }
void Model::warm_length(size_t) {}
void Model::warmup() {}
ojson Model::describe() const { return ojson{{"device", "stub"}}; }
std::string Model::openvino_version() { return "stub"; }
