#!/usr/bin/env bash
# Runs go-release.yml's wait-ci step (read out with yq, so the workflow stays
# the only copy) against a fake gh that answers the Nth check-runs call with
# fixture poll N (or the latest one before N), and a sleep that advances
# $SECONDS instead of waiting.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
wf=$here/../.github/workflows/go-release.yml
step=$(yq '.jobs.wait-ci.steps[] | select(.id == "wait") | .run' "$wf")
[ -n "$step" ] || { echo "no wait step in $wf"; exit 1; }

t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
mkdir -p "$t/bin"
fails=0
ok() { echo "ok   $1"; }
fail() { echo "FAIL $1"; sed 's/^/     /' "$t/err" 2>/dev/null || true; fails=$((fails + 1)); }

# Fake gh: `gh api repos/R/commits/SHA/check-runs --paginate --jq '.check_runs[]'`
# prints poll N's check runs, one JSON object per line. FAKE_GH_FAIL fails it.
cat > "$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
[ "$1 $2" = "api repos/acme/tool/commits/abc123/check-runs" ] || { echo "fake gh: $*" >&2; exit 2; }
[ -z "${FAKE_GH_FAIL:-}" ] || { echo "HTTP 502" >&2; exit 1; }
n=$(($(cat "$T/calls") + 1)); echo "$n" > "$T/calls"
while [ "$n" -gt 1 ] && [ ! -f "$T/poll.$n" ]; do n=$((n - 1)); done
cat "$T/poll.$n"
EOF
chmod +x "$t/bin/gh"

# cr <name> <status> [run id]: one check run, from run 99 unless given.
cr() { printf '{"name":"%s","status":"%s","details_url":"https://github.com/acme/tool/actions/runs/%s/job/1"}\n' "$1" "$2" "${3:-99}"; }
# poll <n> <check runs...>: fixture for the nth call.
poll() { n=$1; shift; printf '%s' "$*" > "$t/poll.$n"; }

own=7 # this run's id
tests='["Unit Tests","MegaLinter"]'
# run [skip]; env CI_CHECKS as set by the caller (default: $tests)
run() {
  rm -f "$t"/poll.* && echo 0 > "$t/calls" && : > "$t/sleeps"
  for p in "${polls[@]}"; do poll "${p%%:*}" "${p#*:}"; done
  (PATH="$t/bin:$PATH" T="$t" GH_REPO=acme/tool HEAD_SHA=abc123 RUN_ID=$own \
    CI_CHECKS=${CI_CHECKS-$tests} SKIP=${1:-false} WAIT_MINUTES=30 POLL_SECONDS=30 \
    bash -c "sleep() { echo \"\$1\" >> '$t/sleeps'; SECONDS=\$((SECONDS + \$1)); }; $step") > "$t/err" 2>&1
}
sleeps() { wc -l < "$t/sleeps" | tr -d ' '; }
# $SECONDS also counts real time spent in the fake gh and jq, so a long wait
# can end a poll or two early: between <lo> and <hi> sleeps.
sleeps_between() { n=$(sleeps); [ "$n" -ge "$1" ] && [ "$n" -le "$2" ]; }

polls=("1:$(cr 'Unit Tests' completed)$(cr MegaLinter completed)")
if run && [ "$(sleeps)" -eq 0 ] && grep -q 'CI on abc123 has finished' "$t/err"; then
  ok "finished checks don't wait"
else fail "finished checks don't wait"; fi

polls=("1:$(cr 'Unit Tests' in_progress)$(cr MegaLinter completed)"
       "3:$(cr 'Unit Tests' completed)$(cr MegaLinter completed)")
if run && [ "$(sleeps)" -eq 2 ] && grep -q 'waiting 30s for: Unit Tests$' "$t/err" &&
  grep -q 'has finished' "$t/err"; then
  ok "waits for a running check to finish"
else fail "waits for a running check to finish"; fi

# Failing is preflight's call: a completed failure is finished.
polls=("1:$(cr 'Unit Tests' completed)$(cr MegaLinter completed)$(cr Other queued)")
if run && [ "$(sleeps)" -eq 0 ]; then
  ok "only the named checks are waited for"
else fail "only the named checks are waited for"; fi

polls=("1:$(cr 'Unit Tests' in_progress $own)$(cr 'Unit Tests' completed)$(cr MegaLinter completed)")
if CI_CHECKS='' run && [ "$(sleeps)" -eq 0 ]; then
  ok "this run's own jobs are ignored"
else fail "this run's own jobs are ignored"; fi

polls=("1:$(cr Lint queued)$(cr Build in_progress)"
       "2:$(cr Lint completed)$(cr Build in_progress)"
       "3:$(cr Lint completed)$(cr Build completed)")
if CI_CHECKS='' run && [ "$(sleeps)" -eq 2 ] && grep -q 'waiting 30s for: Build,Lint$' "$t/err"; then
  ok "without ci_checks, waits for every check run"
else fail "without ci_checks, waits for every check run"; fi

# A named check that never appears: waited for 5 minutes, then left to
# preflight (which fails it as not found).
polls=("1:$(cr 'Unit Tests' completed)")
if run && sleeps_between 8 10 && grep -q 'waiting 30s for: MegaLinter$' "$t/err" &&
  grep -q 'no check run on abc123 for: MegaLinter; leaving it to preflight' "$t/err"; then
  ok "a check that never starts is waited for 5 minutes"
else fail "a check that never starts is waited for 5 minutes"; fi

polls=("1:$(cr 'Unit Tests' in_progress)$(cr MegaLinter completed)")
if run && sleeps_between 55 60 &&
  grep -q 'still not finished after 30m: Unit Tests; leaving it to preflight' "$t/err"; then
  ok "gives up after 30 minutes without failing"
else fail "gives up after 30 minutes without failing"; fi

polls=("1:$(cr 'Unit Tests' in_progress)")
if FAKE_GH_FAIL=1 run && [ "$(sleeps)" -eq 0 ] && grep -q "couldn't list the check runs" "$t/err"; then
  ok "an API error doesn't fail the release"
else fail "an API error doesn't fail the release"; fi

if run true && [ "$(cat "$t/calls")" -eq 0 ] && grep -q 'not waiting for CI' "$t/err"; then
  ok "skip_ci_checks doesn't wait"
else fail "skip_ci_checks doesn't wait"; fi

if [ "$fails" -ne 0 ]; then echo "$fails failed"; exit 1; fi
echo "all passed"
