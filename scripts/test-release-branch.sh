#!/usr/bin/env bash
# Runs the settings job's "Check the branch" step (read out with yq, so the
# workflows stay the only copy) against a fake gh compare. The step is the
# same in tag-release.yml, npm-release.yml and cue-release.yml.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
wfs=(tag-release npm-release cue-release)
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
mkdir -p "$t/bin"
fails=0
ok() { echo "ok   $1"; }
fail() { echo "FAIL $1"; sed 's/^/     /' "$t/err" 2>/dev/null || true; fails=$((fails + 1)); }

for w in "${wfs[@]}"; do
  yq '.jobs.settings.steps[] | select(.id == "branch") | .run' "$here/../.github/workflows/$w.yml" > "$t/$w.sh"
  [ -s "$t/$w.sh" ] || { echo "no branch step in $w.yml"; exit 1; }
done
for w in "${wfs[@]}"; do
  if cmp -s "$t/tag-release.sh" "$t/$w.sh"; then ok "$w.yml has the same branch step"; else
    echo "FAIL $w.yml's branch step differs from tag-release.yml's"; fails=$((fails + 1)); fi
done
step=$(cat "$t/tag-release.sh")

# Fake gh: `gh api repos/acme/tool/compare/main...SHA -q .status` prints
# $STATUS; FAKE_GH_FAIL fails it.
cat > "$t/bin/gh" <<'EOF2'
#!/usr/bin/env bash
[ "$1 $2" = "api repos/acme/tool/compare/main...abc123" ] || { echo "fake gh: $*" >&2; exit 2; }
[ -z "${FAKE_GH_FAIL:-}" ] || { echo "HTTP 502" >&2; exit 1; }
echo "$STATUS"
EOF2
chmod +x "$t/bin/gh"

run() { (PATH="$t/bin:$PATH" GH_REPO=acme/tool REF=$1 SHA=abc123 DEFAULT_BRANCH=main STATUS=${2:-} bash -c "$step") > "$t/err" 2>&1; }

if run refs/heads/main; then ok "the default branch runs"; else fail "the default branch runs"; fi
if run refs/heads/ship/release/v1.2.3 behind && grep -qF 'Releasing abc123, a commit on main, from ship/release/v1.2.3' "$t/err"; then
  ok "a release branch at an older commit of the default branch runs"
else fail "a release branch at an older commit of the default branch runs"; fi
if run refs/heads/ship/release/v1.2.3 identical; then ok "a release branch at the default branch's HEAD runs"; else fail "a release branch at the default branch's HEAD runs"; fi
for s in ahead diverged; do
  if ! run refs/heads/ship/release/v1.2.3 $s && grep -qF "abc123 isn't on main (it's $s)" "$t/err"; then
    ok "a release branch $s of the default branch is refused"
  else fail "a release branch $s of the default branch is refused"; fi
done
if ! FAKE_GH_FAIL=1 run refs/heads/ship/release/v1.2.3 behind && grep -qF "couldn't compare abc123 with main" "$t/err"; then
  ok "a failed compare is refused"
else fail "a failed compare is refused"; fi
for r in refs/heads/feature refs/tags/v1.2.3 refs/heads/ship/other; do
  if ! run $r && grep -qF "Run the release from main or a ship/release/ branch (this run is on $r)" "$t/err"; then
    ok "$r is refused"
  else fail "$r is refused"; fi
done

if [ "$fails" -ne 0 ]; then echo "$fails failed"; exit 1; fi
echo "all passed"
