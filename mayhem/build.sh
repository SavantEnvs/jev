#!/usr/bin/env bash
#
# mayhem/build.sh — jev's fuzz harnesses and its model-free test programs.
#
# Upstream's CMakeLists.txt needs OpenVINO (the model) and FetchContent's llama.cpp b11239 (the tokenizer)
# patched by third_party/llama-minicpm5/apply.cmake. The harnesses replace the OpenVINO model with
# mayhem/harnesses/stub_model.cpp (src/model.hpp is a pimpl), so OpenVINO is not needed; llama.cpp comes
# from the image (/opt/toolchains/deps/llama.cpp-b11239/src, the tarball upstream pins, sha256-checked),
# is copied under build-mayhem/ and patched with upstream's own apply.cmake, then built twice: with the
# fuzz flags for the harnesses (the patched MiniCPM5 splitters are jev's code and parse request text) and
# with normal flags for the tests. Air-gapped and re-runnable: nothing is fetched here.
set -euo pipefail

[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
: "${LLAMA_DEP:=/opt/toolchains/deps/llama.cpp-b11239}"
: "${JEV_TOKENIZER:=/opt/toolchains/deps/jev-tokenizer-95575ae/tokenizer.gguf}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"
B="$SRC/build-mayhem"   # gitignored by upstream's `build-*/`
mkdir -p "$B"

# 1) llama.cpp, patched as upstream's FetchContent PATCH_COMMAND does. The copy keeps the tarball's
#    timestamps, so on a re-run only the re-patched src/unicode.cpp is recompiled.
rm -rf "$B/llama-src"
cp -a "$LLAMA_DEP/src" "$B/llama-src"
chmod -R u+w "$B/llama-src"
(cd "$B/llama-src" && cmake -P "$SRC/third_party/llama-minicpm5/apply.cmake")

LLAMA_OPTS=(-G Ninja -DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TYPE=Release)
for off in GGML_CPU GGML_OPENMP GGML_METAL GGML_BLAS GGML_ACCELERATE GGML_LLAMAFILE GGML_NATIVE LLAMA_BUILD_COMMON LLAMA_BUILD_TESTS \
           LLAMA_BUILD_TOOLS LLAMA_BUILD_EXAMPLES LLAMA_BUILD_SERVER LLAMA_BUILD_APP LLAMA_BUILD_HTML LLAMA_OPENSSL LLAMA_CURL; do
  LLAMA_OPTS+=("-D$off=OFF")
done

build_llama() {  # <build dir> <C/C++ flags> [<Release config flags>]
  cmake -S "$B/llama-src" -B "$1" "${LLAMA_OPTS[@]}" -DCMAKE_C_FLAGS="$2" -DCMAKE_CXX_FLAGS="$2" \
    -DCMAKE_C_FLAGS_RELEASE="${3-}" -DCMAKE_CXX_FLAGS_RELEASE="${3-}" >/dev/null
  cmake --build "$1" -j"$MAYHEM_JOBS" --target llama
}
llama_libs() {  # <build dir>: the static libraries, llama first
  echo "$1/src/libllama.a $(find "$1/ggml/src" -maxdepth 2 -name 'libggml*.a' | sort -r | tr '\n' ' ')"
}

# The fuzz copy holds jev's patched splitters (third_party/llama-minicpm5/splitters.cpp), whose assert()s
# bound the pre-tokenizer's offsets: llama.cpp forces CMAKE_BUILD_TYPE=Release when it is empty, so the
# Release config flags (-O3 -DNDEBUG) are emptied instead and -O1 given, keeping every assert compiled in.
build_llama "$B/llama-fuzz" "$SANITIZER_FLAGS $DEBUG_FLAGS -O1 -fsanitize=fuzzer-no-link" ""
build_llama "$B/llama-plain" "-O2 $COVERAGE_FLAGS" "-O3 -DNDEBUG"

INC=(-I"$SRC/src" -I"$SRC/third_party" -I"$B/llama-src/include" -I"$B/llama-src/ggml/include")
CXXSTD=(-std=c++17 -DJEV_TOKENIZER="\"$JEV_TOKENIZER\"")

# 2) jev's sources (all but main.cpp/model.cpp), sanitized + instrumented, once for every harness.
FUZZ_CFLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS -O1"
O="$B/fuzz-obj"
mkdir -p "$O"
srcs=(src/server.cpp src/wire.cpp src/request_tokens.cpp src/vocab.cpp mayhem/harnesses/stub_model.cpp)
objs=()
pids=()
wait_all() { local p; for p in "${pids[@]}"; do wait "$p"; done; pids=(); }
for s in "${srcs[@]}"; do
  o="$O/$(basename "${s%.cpp}").o"
  $CXX "${CXXSTD[@]}" $FUZZ_CFLAGS -fsanitize=fuzzer-no-link "${INC[@]}" -c "$s" -o "$o" & pids+=($!)
  objs+=("$o")
done
$CXX $FUZZ_CFLAGS -c "$SRC/mayhem/lsan_off.cc" -o "$O/lsan_off.o" & pids+=($!)
$CC $FUZZ_CFLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$O/standalone_main.o" & pids+=($!)
wait_all
FUZZ_LIBS=$(llama_libs "$B/llama-fuzz")

for h in fuzz_systemone fuzz_validate fuzz_http; do
  $CXX "${CXXSTD[@]}" $FUZZ_CFLAGS -fsanitize=fuzzer-no-link "${INC[@]}" -c "mayhem/harnesses/$h.cpp" -o "$O/$h.o"
  $CXX $FUZZ_CFLAGS $LIB_FUZZING_ENGINE "$O/$h.o" "${objs[@]}" "$O/lsan_off.o" $FUZZ_LIBS -lpthread -ldl -lm -o "$SRC/$h"
  $CXX $FUZZ_CFLAGS "$O/standalone_main.o" "$O/$h.o" "${objs[@]}" "$O/lsan_off.o" $FUZZ_LIBS -lpthread -ldl -lm -o "$SRC/$h-standalone"
done

# 3) The tests upstream builds besides `jev` (CMakeLists.txt), with normal flags: choice-test, score-test,
#    plan-calls-test (no model), tokenizer-test (the real tokenizer on tokenizer.gguf).
T="$B/tests"
mkdir -p "$T"
TFLAGS="-O2 $COVERAGE_FLAGS"
$CXX -std=c++17 $TFLAGS -I"$SRC/src" tests/choice_test.cpp -o "$T/choice-test" & pids+=($!)
$CXX -std=c++17 $TFLAGS -I"$SRC/src" tests/score_test.cpp -o "$T/score-test" & pids+=($!)
$CXX -std=c++17 $TFLAGS -I"$SRC/src" tests/plan_calls_test.cpp -o "$T/plan-calls-test" & pids+=($!)
$CXX -std=c++17 $TFLAGS "${INC[@]}" tests/tokenizer_test.cpp src/vocab.cpp $(llama_libs "$B/llama-plain") -lpthread -ldl -lm -o "$T/tokenizer-test" & pids+=($!)
wait_all
ls -l "$SRC"/fuzz_systemone "$SRC"/fuzz_validate "$SRC"/fuzz_http "$T"/*
