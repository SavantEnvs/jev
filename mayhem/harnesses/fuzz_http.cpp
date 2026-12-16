// `jev serve` (src/server.cpp serve()) over loopback: each input is sent as raw bytes on a new TCP
// connection to the real server (cpp-httplib's request parser, the routes POST /v1/systemone,
// GET /v1/models and /health, the 404/405 handlers, the Bearer check, FastAPI's content-type rule, the
// raw-body and json_invalid paths), the write side is closed, and the answer read until the server closes.
// The server and its Api are the ones fuzz_systemone builds (real tokenizer, stub model); it runs in
// this process, on a thread, so a crash in a request handler is this process's crash.
//
// Kept across inputs: the listening server (stateless per connection: a closed write side ends the
// connection after one exchange), the vocabulary, the stub model and the scheduler (read-only for the
// answers). The API key is fixed ("fuzz"): requests with `Authorization: Bearer fuzz` get past the check.
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <cstdint>
#include <string>
#include <thread>

#include "server.hpp"

#ifndef JEV_TOKENIZER
#define JEV_TOKENIZER "/opt/toolchains/deps/jev-tokenizer-95575ae/tokenizer.gguf"
#endif

static void quiet(ggml_log_level, const char*, void*) {}

static int port_ = 0;

static int connect_to(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    sockaddr_in a{};
    a.sin_family = AF_INET;
    a.sin_port = htons(static_cast<uint16_t>(port));
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, reinterpret_cast<sockaddr*>(&a), sizeof a) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

extern "C" int LLVMFuzzerInitialize(int*, char***) {
    static Vocab vocab(JEV_TOKENIZER);
    llama_log_set(&quiet, nullptr);
    static Model model("", 1, 0, 0, 0);
    static Scheduler scheduler(model, 0, 0);
    static Api api{model, vocab, scheduler, "jevos-v4", 8192, ojson{{"model_files", ojson::object()}, {"fingerprint", ""}}};
    // A port of our own: several fuzzer processes may run on one machine; a taken port makes serve()
    // return false and the next one is tried.
    for (int base = 20000 + static_cast<int>(getpid() % 20000), k = 0;; ++k) {
        int port = 1024 + (base + k * 7919) % 64000;
        auto failed = std::make_shared<std::atomic<bool>>(false);
        std::thread([port, failed] {
            if (!serve(api, {"127.0.0.1", "fuzz", port})) failed->store(true);
        }).detach();
        for (;;) {
            if (failed->load()) break;
            int fd = connect_to(port);
            if (fd >= 0) {
                close(fd);
                port_ = port;
                return 0;
            }
            std::this_thread::yield();
        }
    }
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    int fd = connect_to(port_);
    if (fd < 0) __builtin_trap();  // the server stopped listening
    size_t sent = 0;
    while (sent < size) {
        ssize_t n = send(fd, data + sent, size - sent, MSG_NOSIGNAL);
        if (n <= 0) break;  // the server closed early (a refused request)
        sent += static_cast<size_t>(n);
    }
    shutdown(fd, SHUT_WR);
    char buf[65536];
    while (recv(fd, buf, sizeof buf, 0) > 0) {
    }
    close(fd);
    return 0;
}
