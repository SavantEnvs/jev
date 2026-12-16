#!/usr/bin/env bash
#
# mayhem/test.sh — runs the tests mayhem/build.sh built with normal flags (no sanitizers):
#   choice-test, score-test, plan-calls-test  upstream's model-free unit tests (tests/*_test.cpp): they
#                     print "FAIL <what>" and exit 1 on a failure, "<function>: all checks passed" and
#                     exit 0 otherwise; here each passes only on exactly that line and exit 0.
#   tokenizer         upstream's tests/tokenizer.py driving tokenizer-test (the real Vocab on tokenizer.gguf,
#                     with jev's patched MiniCPM5 splitters) over the 3,054 corpus texts, checked against
#                     upstream's tests/golden/tokens.json: one test per text.
# Emits CTRF (emit_ctrf); exit 0 iff nothing failed. Never compiles.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

T="$SRC/build-mayhem/tests"
MODEL_DIR="${JEV_MODEL_DIR:-/opt/toolchains/deps/jev-tokenizer-95575ae}"   # holds tokenizer.gguf
passed=0 failed=0
for t in choice-test:choose score-test:rate plan-calls-test:plan_calls; do
  name=${t%%:*} what=${t#*:}; t=$name
  [ -x "$T/$t" ] || { echo "missing $T/$t: run mayhem/build.sh" >&2; exit 1; }
  out=$("$T/$t" 2>&1; echo "exit=$?")
  if [ "$out" = "$what: all checks passed"$'\n'"exit=0" ]; then passed=$((passed + 1)); echo "PASS $t"
  else failed=$((failed + 1)); echo "FAIL $t:"; echo "$out"; fi
done
[ -x "$T/tokenizer-test" ] || { echo "missing $T/tokenizer-test: run mayhem/build.sh" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 missing: tests/tokenizer.py needs it" >&2; exit 1; }
# Upstream's own golden check: tokenizer_corpus.py's texts (fixed seed) against tests/golden/tokens.json
# (a SHA-256 of each text's token ids, recorded from the Python engine's tokenizer). It reads only
# $JEV_MODEL_DIR/tokenizer.gguf and prints "N/M texts give the recorded token ids": one test per text.
tok=$(JEV_MODEL_DIR="$MODEL_DIR" PYTHONDONTWRITEBYTECODE=1 python3 tests/tokenizer.py --test "$T/tokenizer-test" 2>&1); tok_rc=$?
echo "$tok" | tail -n 12
if [[ "$(tail -n 1 <<< "$tok")" =~ ^([0-9]+)/([0-9]+)\ texts\ give\ the\ recorded\ token\ ids$ ]] && [ "${BASH_REMATCH[2]}" -gt 0 ]; then
  tok_pass=${BASH_REMATCH[1]} tok_total=${BASH_REMATCH[2]}
  if [ "$tok_rc" -ne 0 ] && [ "$tok_pass" -eq "$tok_total" ]; then tok_pass=$((tok_total - 1)); fi
  passed=$((passed + tok_pass)); failed=$((failed + tok_total - tok_pass))
else
  echo "FAIL tests/tokenizer.py: no result line (exit $tok_rc)"; failed=$((failed + 1))
fi
emit_ctrf "jev-tests" "$passed" "$failed" 0
