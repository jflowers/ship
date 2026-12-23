#!/usr/bin/env bash
# Runs bin/gh-ship's `release` against a fake gh: every check that stops a
# release before it's dispatched, and the dispatch itself.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
ghship=$here/../bin/gh-ship
fails=0
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
ok() { echo "ok   $1"; }
fail() { echo "FAIL $1"; sed 's/^/     /' "$t/out"; fails=$((fails + 1)); }

cat > "$t/repos.yaml" <<'EOF'
repos:
  acme/tool:
    workflow: go-release.yml@v0.10.0
EOF

# Fake gh: answers from $t/fix: tags; commits/<ref> ("sha parent");
# runs/<sha> ("id|name|status|conclusion" check runs); jobs/<id>
# ("runner|steps|labels"); ahead and status (compare's ahead_by and status);
# workflows/*.yml. It logs workflow runs to dispatched and ref changes to
# refs, and prints what the real call's -q would.
mkdir -p "$t/bin"
cat > "$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
fix=$FIX
case "$1 $2" in
  "api -X") echo "$3 ${4#repos/acme/tool/git/} ${*:5}" >> "$fix/refs"
    [ "$3" != POST ] || [ -z "${GH_REF_EXISTS:-}" ] || exit 1 ;;
  "api repos/acme/tool/contents/.github/workflows") ls "$fix/workflows" | grep -E '\.ya?ml$' ;;
  "api repos/acme/tool/contents/.github/workflows/"*) base64 < "$fix/workflows/${2##*/}" ;;
  "api repos/acme/tool/tags?per_page=100") cat "$fix/tags" ;;
  "api repos/acme/tool/git/ref/tags/"*) grep -qx "${2##*/}" "$fix/tags" ;;
  "api repos/acme/tool") echo main ;;
  "api repos/acme/tool/commits/"*"/check-runs?per_page=100")
    sha=${2#repos/acme/tool/commits/}; cat "$fix/runs/${sha%%/*}" 2>/dev/null || true ;;
  "api repos/acme/tool/commits/"*) cat "$fix/commits/${2##*/}" 2>/dev/null || { echo "HTTP 404" >&2; exit 1; } ;;
  "api repos/acme/tool/compare/"*) if [ "$4" = .status ]; then cat "$fix/status"; else cat "$fix/ahead"; fi ;;
  "api repos/acme/tool/actions/jobs/"*) cat "$fix/jobs/${2##*/}" 2>/dev/null || exit 1 ;;
  "workflow run")
    echo "$*" >> "$fix/dispatched"
    # Newer gh prints the run; GH_PRINTS_RUN stands in for it.
    [ -z "${GH_PRINTS_RUN:-}" ] || echo "https://github.com/acme/tool/actions/runs/$GH_PRINTS_RUN" ;;
  "run list") echo 4242 ;;
  *) echo "fake gh: unexpected: $*" >&2; exit 9 ;;
esac
EOF
chmod +x "$t/bin/gh"

caller='on:
  workflow_dispatch:
    inputs:
      tag:
        type: string
jobs:
  release:
    uses: jflowers/ship/.github/workflows/go-release.yml@abc # v0.10.0'

# The history: v1.2.0 at c0, then c1, c2 and HEAD c3 on main.
c0=0000000000aaaa c1=1111111111aaaa c2=2222222222aaaa c3=3333333333aaaa

# fixture: defaults (every commit's CI passed), then the caller's overrides
fixture() {
  rm -rf "$t/fix" && mkdir -p "$t/fix/workflows" "$t/fix/jobs" "$t/fix/commits" "$t/fix/runs"
  printf 'v1.2.0\nv1.1.0\nnot-semver\n' > "$t/fix/tags"
  echo 3 > "$t/fix/ahead"
  echo behind > "$t/fix/status"
  echo "$c3 $c2" > "$t/fix/commits/main"
  echo "$c0 cafe" > "$t/fix/commits/v1.2.0"
  local c p=cafe
  for c in $c0 $c1 $c2 $c3; do
    echo "$c $p" > "$t/fix/commits/$c"
    echo "9|test|completed|success" > "$t/fix/runs/$c"
    p=$c
  done
  printf '%s\n' "$caller" > "$t/fix/workflows/release.yml"
  printf 'on: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n' > "$t/fix/workflows/ci.yml"
}
# runs <sha> <check run lines...>
runs() { local c=$1; shift; printf '%s\n' "$@" > "$t/fix/runs/$c"; }
# with_checks <ci_checks> [pin]: a caller on tag-release.yml with ci_checks
with_checks() {
  printf '%s\n' "$caller" | sed "s|go-release.yml@abc # v0.10.0|tag-release.yml@abc # ${2:-v0.14.0}\n    with:\n      ci_checks: '$1'|" \
    > "$t/fix/workflows/release.yml"
}
release() { FIX=$t/fix PATH="$t/bin:$PATH" REPOS_YAML=$t/repos.yaml GH_SHIP_POLL=0 "$ghship" release "$@" > "$t/out" 2>&1 < /dev/null; }
# refused <name> <message> <args...>: stops with the message, dispatches nothing
refused() {
  local name=$1 msg=$2
  shift 2
  if ! release "$@" && grep -qF "$msg" "$t/out" && [ ! -e "$t/fix/dispatched" ] && [ ! -e "$t/fix/refs" ]; then ok "$name"; else fail "$name"; fi
}
# dispatched <ref>: the release ran on ref, at v1.3.0
dispatched() { grep -qxF "workflow run release.yml -R acme/tool --ref $1 -f tag=v1.3.0" "$t/fix/dispatched"; }
# on_branch <sha>: dispatched from ship/release/v1.3.0, pushed at sha and deleted
on_branch() {
  dispatched ship/release/v1.3.0 &&
    grep -qxF "POST refs -f ref=refs/heads/ship/release/v1.3.0 -f sha=$1" "$t/fix/refs" &&
    grep -qxF "DELETE refs/heads/ship/release/v1.3.0 " "$t/fix/refs"
}

fixture
if release acme/tool v1.3.0 --yes && dispatched main && [ ! -e "$t/fix/refs" ] &&
  grep -qF 'https://github.com/acme/tool/actions/runs/4242' "$t/out" &&
  grep -qF 'v1.3.0 (latest v1.2.0, 3 commits since), release.yml on main @ 3333333' "$t/out"; then
  ok "CI passed on HEAD: the release runs on the default branch"
else fail "CI passed on HEAD: the release runs on the default branch"; fi

fixture; refused "without --yes and no terminal, nothing runs" "pass --yes" acme/tool v1.3.0
fixture; refused "a repo not in repos.yaml is refused" "isn't in repos.yaml" acme/other v1.3.0 --yes
fixture; refused "a tag that isn't semver is refused" "isn't a semver tag" acme/tool 1.3.0 --yes
fixture; refused "an existing tag is refused" "already has v1.1.0" acme/tool v1.1.0 --yes
fixture; refused "an older tag is refused" "v1.1.5 isn't newer than v1.2.0" acme/tool v1.1.5 --yes
fixture; echo 0 > "$t/fix/ahead"
refused "no commits since the latest tag is refused" "no commits since v1.2.0" acme/tool v1.3.0 --yes
fixture; sed -i.bak 's/tag:/version:/' "$t/fix/workflows/release.yml"
refused "no workflow with a tag input is refused" "no workflow that calls ship with a tag input" acme/tool v1.3.0 --yes

# Without ci_checks: every check run finished and none failed.
fixture; runs $c3 '1|lint|completed|failure' '2|test|completed|timed_out'
if release acme/tool v1.3.0 --yes && on_branch $c2 &&
  grep -qF '3333333: check runs failed: lint,test' "$t/out" &&
  grep -qF 'release.yml on ship/release/v1.3.0 @ 2222222, 1 behind main' "$t/out"; then
  ok "failed checks on HEAD: the newest commit that passed is released from a release branch"
else fail "failed checks on HEAD: the newest commit that passed is released from a release branch"; fi
fixture; runs $c3 '1|test|in_progress|'; runs $c2 '1|test|queued|'
if release acme/tool v1.3.0 --yes && on_branch $c1 && grep -qF '2222222: check runs not finished: test' "$t/out"; then
  ok "unfinished checks are passed over"
else fail "unfinished checks are passed over"; fi
fixture; runs $c3 '1|test|waiting|' '2|lint|completed|' '5|vet|completed|success'
if release acme/tool v1.3.0 --yes && on_branch $c2 && grep -qF '3333333: check runs not finished: test,lint' "$t/out"; then
  ok "waiting checks, and finished ones with no conclusion, are passed over"
else fail "waiting checks, and finished ones with no conclusion, are passed over"; fi
fixture; runs $c1 '1|test|in_progress|'
refused "--sha with checks still running is refused" "CI on $c1 (1111111) won't pass preflight: check runs not finished: test" acme/tool v1.3.0 --sha $c1 --yes
fixture; : > "$t/fix/runs/$c1"
refused "--sha with no check runs is refused" "CI on $c1 (1111111) won't pass preflight: no check runs" acme/tool v1.3.0 --sha $c1 --yes
fixture; : > "$t/fix/runs/$c3"
if release acme/tool v1.3.0 --yes && on_branch $c2 && grep -qF '3333333: no check runs' "$t/out"; then
  ok "a commit with no check runs is passed over"
else fail "a commit with no check runs is passed over"; fi
fixture; for c in $c1 $c2 $c3; do runs "$c" '1|lint|completed|failure'; done
refused "no commit since the latest tag passed: refused" "no commit on main since v1.2.0 passed CI" acme/tool v1.3.0 --yes
fixture; for c in $c2 $c3; do runs "$c" '1|lint|completed|failure'; done
if ! GH_SHIP_DEPTH=2 release acme/tool v1.3.0 --yes && grep -qF 'none of the newest 2 commits on main passed CI' "$t/out" &&
  [ ! -e "$t/fix/dispatched" ]; then
  ok "the walk back stops at GH_SHIP_DEPTH"
else fail "the walk back stops at GH_SHIP_DEPTH"; fi

# A macOS job GitHub cancelled before any runner took it isn't a failure.
fixture; runs $c3 '3|Test (macos-latest)|completed|cancelled' '9|test|completed|success'; echo '|0|macos-latest' > "$t/fix/jobs/3"
if release acme/tool v1.3.0 --yes && dispatched main &&
  grep -qF 'Test (macos-latest) never got a hosted macOS runner' "$t/out"; then
  ok "an unacquired macOS job doesn't stop the release"
else fail "an unacquired macOS job doesn't stop the release"; fi
fixture; runs $c3 '3|Test (macos-latest)|completed|cancelled' '4|lint|completed|failure'; echo '|0|macos-latest' > "$t/fix/jobs/3"
if release acme/tool v1.3.0 --yes && on_branch $c2 && grep -qF '3333333: check runs failed: lint' "$t/out"; then
  ok "an unacquired macOS job beside a failure still fails the commit"
else fail "an unacquired macOS job beside a failure still fails the commit"; fi
fixture; runs $c3 '3|Test (macos-latest)|completed|cancelled'; echo 'GitHub Actions 7|4|macos-latest' > "$t/fix/jobs/3"
if release acme/tool v1.3.0 --yes && on_branch $c2 && grep -qF '3333333: check runs failed: Test (macos-latest)' "$t/out"; then
  ok "a macOS job cancelled while running fails the commit"
else fail "a macOS job cancelled while running fails the commit"; fi
fixture; runs $c3 '3|Test (ubuntu-latest)|completed|cancelled'; echo '|0|ubuntu-latest' > "$t/fix/jobs/3"
if release acme/tool v1.3.0 --yes && on_branch $c2 && grep -qF '3333333: check runs failed: Test (ubuntu-latest)' "$t/out"; then
  ok "an unacquired Linux job fails the commit"
else fail "an unacquired Linux job fails the commit"; fi
fixture; runs $c3 '3|deploy|completed|cancelled'
if release acme/tool v1.3.0 --yes && on_branch $c2 && grep -qF '3333333: check runs failed: deploy' "$t/out"; then
  ok "a cancelled check with no job to read fails the commit"
else fail "a cancelled check with no job to read fails the commit"; fi

# With ci_checks, what preflight checks: each named check succeeded.
fixture; with_checks '["Lint", "Test"]'
runs $c3 '1|Lint|completed|success' '2|Test|completed|success' '3|CI OK|completed|failure' '4|Test (macos)|completed|cancelled'
if release acme/tool v1.3.0 --yes && dispatched main; then
  ok "ci_checks: checks it doesn't name don't count"
else fail "ci_checks: checks it doesn't name don't count"; fi
fixture; with_checks '["Lint", "Test"]'
runs $c3 '1|Lint|completed|success' '2|Test|in_progress|'
runs $c2 '1|Lint|completed|success' '2|Test|completed|skipped'
runs $c1 '1|Lint|completed|success' '2|Test|completed|success'
if release acme/tool v1.3.0 --yes && on_branch $c1 &&
  grep -qF '3333333: Test in_progress' "$t/out" && grep -qF '2222222: Test skipped' "$t/out"; then
  ok "ci_checks: a named check running or skipped is passed over"
else fail "ci_checks: a named check running or skipped is passed over"; fi
fixture; with_checks '["Lint", "Test"]'; runs $c3 '1|Lint|completed|success'
runs $c2 '1|Lint|completed|success' '2|Test|completed|success'
if release acme/tool v1.3.0 --yes && on_branch $c2 && grep -qF '3333333: Test not run' "$t/out"; then
  ok "ci_checks: a named check that never ran is passed over"
else fail "ci_checks: a named check that never ran is passed over"; fi
fixture; with_checks '["Lint"]' v0.13.0; runs $c3 '1|Lint|completed|failure'; runs $c2 '1|Lint|completed|success'
refused "a caller pinned before release branches is refused for an older commit" \
  "release.yml pins ship v0.13.0, which releases only main's HEAD (3333333)" acme/tool v1.3.0 --yes
fixture; with_checks '["Lint"]' v0.13.0; runs $c3 '1|Lint|completed|success'
if release acme/tool v1.3.0 --yes && dispatched main; then
  ok "a caller pinned before release branches still releases HEAD"
else fail "a caller pinned before release branches still releases HEAD"; fi

# --sha picks the commit.
fixture; cp "$t/fix/commits/$c1" "$t/fix/commits/1111111"
if release acme/tool v1.3.0 --sha 1111111 --yes && on_branch $c1; then
  ok "--sha releases that commit from a release branch"
else fail "--sha releases that commit from a release branch"; fi
fixture; refused "--sha with a commit that isn't there is refused" "no commit nope in acme/tool" acme/tool v1.3.0 --sha nope --yes
fixture; echo ahead > "$t/fix/status"
refused "--sha off the default branch is refused" "$c1 isn't on main" acme/tool v1.3.0 --sha $c1 --yes
fixture; runs $c1 '1|lint|completed|failure'
refused "--sha with failed CI is refused" "CI on $c1 (1111111) won't pass preflight: check runs failed: lint" acme/tool v1.3.0 --sha $c1 --yes
fixture
if release acme/tool v1.3.0 --sha $c3 --yes && dispatched main && [ ! -e "$t/fix/refs" ]; then
  ok "--sha at HEAD runs on the default branch"
else fail "--sha at HEAD runs on the default branch"; fi

# A leftover release branch is moved to the commit.
fixture; runs $c3 '1|lint|completed|failure'
if GH_REF_EXISTS=1 release acme/tool v1.3.0 --yes && dispatched ship/release/v1.3.0 &&
  grep -qxF "PATCH refs/heads/ship/release/v1.3.0 -f sha=$c2 -F force=true" "$t/fix/refs"; then
  ok "a leftover release branch is moved to the commit"
else fail "a leftover release branch is moved to the commit"; fi

fixture
if release acme/tool v1.3.0-rc.1 --yes && grep -q 'tag=v1.3.0-rc.1' "$t/fix/dispatched"; then
  ok "a prerelease tag dispatches"
else fail "a prerelease tag dispatches"; fi

# A gh that prints the run's URL: it's used once, without looking it up.
fixture
if GH_PRINTS_RUN=777 release acme/tool v1.3.0 --yes && [ "$(grep -c 'actions/runs/' "$t/out")" -eq 1 ] &&
  grep -qF 'https://github.com/acme/tool/actions/runs/777' "$t/out"; then
  ok "the run gh prints is shown once"
else fail "the run gh prints is shown once"; fi

if [ "$fails" -ne 0 ]; then echo "$fails failed"; exit 1; fi
echo "all passed"
