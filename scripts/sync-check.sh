#!/usr/bin/env bash
# Checks each repo in repos.yaml against its own workflows: that it calls
# the ship workflows repos.yaml lists, which ship tag its pin is, and that
# it passes what its entry implies (the tap, the signing secrets, the
# post-release checks), and that it passes each secret under its own name.
# Also checks the `release:` blocks (the defaults and each repo's), which
# gh-hud reads to tell when a release is due. Prints a Markdown report;
# exits 1 if any repo has a problem. Reads only.
#
#   scripts/sync-check.sh                 fetch each repo's workflows with gh
#   scripts/sync-check.sh --dir <dir>     read <dir>/<owner>/<repo>/*.yml
#                                         instead (tests), with ship's tags
#                                         from <dir>/tags (<sha> <tag> lines)
#
# A warning (a check the repo could add) is reported but doesn't fail.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repos_yaml=${REPOS_YAML:-$here/../repos.yaml}
dir=""
if [ "${1:-}" = --dir ]; then dir=$2; fi

t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT

# ship's tags, <sha> <tag>, newest first.
if [ -n "$dir" ]; then
  cp "$dir/tags" "$t/tags"
else
  gh api 'repos/jflowers/ship/tags?per_page=100' --paginate -q '.[] | "\(.commit.sha) \(.name)"' > "$t/tags"
fi
latest=$(awk '{print $2}' "$t/tags" | sort -V | tail -1)

# workflows <repo>: a directory holding the repo's .github/workflows/*.yml
workflows() {
  if [ -n "$dir" ]; then echo "$dir/$1"; return; fi
  d=$t/wf/$1
  mkdir -p "$d"
  gh api "repos/$1/contents/.github/workflows" -q '.[] | select(.name | test("\\.ya?ml$")) | .name' 2>/dev/null |
    while read -r f; do
      gh api "repos/$1/contents/.github/workflows/$f" -q .content | base64 -d > "$d/$f"
    done
  echo "$d"
}

# release_issues <yq path>: what's wrong with a `release:` block there,
# one line each. It's absent, `off` (or false), or a map of max_ahead and
# min_changes (whole numbers from 1) and max_age (Nw, Nd or Nh), as gh-hud
# reads it; gh-hud can't read repos.yaml at all past a bad one.
release_issues() {
  local p=$1 k v
  case $(yq "$p | tag" "$repos_yaml") in
    '!!null') return 0 ;;
    '!!str' | '!!bool')
      v=$(yq "$p" "$repos_yaml")
      [ "$v" = off ] || [ "$v" = false ] || echo "\`release\` is '$v', not off or a map"
      return 0 ;;
    '!!map') ;;
    *) echo "\`release\` isn't off or a map"; return 0 ;;
  esac
  while IFS=$'\t' read -r k v; do
    case $k in
      max_ahead | min_changes)
        [[ "$v" =~ ^[1-9][0-9]*$ ]] || echo "\`release.$k\` is '$v', not a whole number from 1" ;;
      max_age)
        [[ "$v" =~ ^[1-9][0-9]*[wdh]$ ]] || echo "\`release.max_age\` is '$v', not Nw, Nd or Nh" ;;
      *) echo "\`release\` has an unknown key \`$k\` (max_ahead, max_age, min_changes)" ;;
    esac
  done < <(yq -r "$p | to_entries[] | .key + \"\t\" + (.value | tostring)" "$repos_yaml")
}

problems=0
echo "# Ship sync check"
echo
echo "Latest ship tag: \`$latest\`"
echo

defaults=$(release_issues .release)
if [ -n "$defaults" ]; then
  problems=$((problems + 1))
  echo "- ❌ **release defaults**"
  while IFS= read -r i; do echo "  - $i"; done <<<"$defaults"
fi

for repo in $(yq '.repos | keys | .[]' "$repos_yaml"); do
  e=".repos[\"$repo\"]"
  rel=$(release_issues "$e.release")
  wf=$(yq "$e.workflow // \"\"" "$repos_yaml")
  case "$wf" in
    "" | own* | none*)
      # Not on ship, but gh-hud still reads its release block.
      if [ -n "$rel" ]; then
        problems=$((problems + 1))
        echo "- ❌ **$repo** (not on ship)"
        while IFS= read -r i; do echo "  - $i"; done <<<"$rel"
      fi
      continue ;;
  esac

  issues=() warns=()
  while IFS= read -r i; do issues+=("$i"); done < <(grep . <<<"$rel" || true)
  d=$(workflows "$repo")
  # The ship workflows repos.yaml names, and the version it records.
  want=$(grep -oE '[a-z-]+-release\.yml|[a-z-]+-image\.yml' <<<"$wf" | sort -u)
  recorded=$(grep -oE '@v[0-9]+\.[0-9]+\.[0-9]+' <<<"$wf" | tr -d @ || true)
  # Every job, in every workflow file, that calls a ship workflow:
  # <file> <job> <workflow> <sha>
  : > "$t/calls"
  for f in "$d"/*.yml "$d"/*.yaml; do
    [ -f "$f" ] || continue
    yq -r '.jobs // {} | to_entries | .[] | select(.value.uses // "" | test("^jflowers/ship/\\.github/workflows/")) | .key + " " + .value.uses' "$f" |
      while read -r job uses; do
        w=${uses#jflowers/ship/.github/workflows/}
        echo "$f $job ${w%@*} ${w#*@}"
      done >> "$t/calls"
  done

  pins=""
  for w in $want; do
    if ! awk -v w="$w" '$3 == w' "$t/calls" | grep -q .; then
      issues+=("doesn't call \`$w\`")
      continue
    fi
    while read -r sha; do
      tag=$(awk -v s="$sha" '$1 == s {print $2}' "$t/tags" | head -1)
      if [ -z "$tag" ]; then
        issues+=("\`$w\` is pinned to \`${sha:0:12}\`, which is no ship tag")
        continue
      fi
      pins="$pins $tag"
      # Dependabot's ship group moves pins on its own, so repos.yaml lags.
      if [ -n "$recorded" ] && [ "$tag" != "$recorded" ]; then
        warns+=("\`$w\` is pinned to $tag; repos.yaml says $recorded")
      fi
      if [ "$tag" != "$latest" ]; then
        warns+=("\`$w\` is on $tag (latest is $latest)")
      fi
    done < <(awk -v w="$w" '$3 == w {print $4}' "$t/calls" | sort -u)
  done

  # with <workflow> <input>: the input's value in the first job calling it
  with() {
    read -r f job _ < <(awk -v w="$1" '$3 == w' "$t/calls") || return 0
    yq -r ".jobs[\"$job\"].with[\"$2\"] // \"\"" "$f"
  }
  secret() {
    read -r f job _ < <(awk -v w="$1" '$3 == w' "$t/calls") || return 0
    yq -r ".jobs[\"$job\"].secrets[\"$2\"] // \"\"" "$f"
  }

  tap=$(yq "$e.tap // \"\"" "$repos_yaml")
  kinds=$(yq "$e.kinds // [] | join(\" \")" "$repos_yaml")
  mise=$(yq "$e.mise // \"\"" "$repos_yaml")
  if grep -qx go-release.yml <<<"$want"; then
    if [ -n "$tap" ]; then
      got=$(with go-release.yml tap)
      [ "$got" = "$tap" ] || issues+=("go-release.yml's \`tap\` is '$got', not $tap")
      [ -n "$(secret go-release.yml HOMEBREW_TAP_TOKEN)" ] || issues+=("doesn't pass HOMEBREW_TAP_TOKEN")
      if [[ " $kinds " == *" cask "* ]] && [ -z "$(with go-release.yml tap_install_check)" ]; then
        warns+=("no \`tap_install_check\`")
      fi
    fi
    if [[ "$mise" == go:* ]]; then
      got=$(with go-release.yml go_install)
      if [ -z "$got" ]; then warns+=("no \`go_install\` (mise installs ${mise#go:})")
      elif [ "$got" != "${mise#go:}" ]; then issues+=("\`go_install\` is $got; mise installs ${mise#go:}"); fi
    fi
  fi
  # Every repo hands ship the same secrets the same way: each under its
  # own name, and no MACOS_SIGN_IDENTITY (ship finds it in the .p12). One
  # name per secret is what lets one org secret, or one secrets-sync run,
  # serve every repo.
  for w in go-release.yml mac-app-release.yml; do
    while read -r f job; do
      while IFS=$'\t' read -r k v; do
        if [ "$k" = MACOS_SIGN_IDENTITY ]; then
          issues+=("passes MACOS_SIGN_IDENTITY to $w; ship finds the identity in the .p12")
        elif [ "${v// /}" != "\${{secrets.$k}}" ]; then
          issues+=("passes $w's $k from \`$v\`, not \`secrets.$k\`")
        fi
      done < <(yq -r ".jobs[\"$job\"].secrets | select(tag == \"!!map\") | to_entries[] | .key + \"\t\" + .value" "$f")
    done < <(awk -v w="$w" '$3 == w {print $1, $2}' "$t/calls" | sort -u)
  done

  # A secret set is used if its secrets are read anywhere in the repo's
  # workflows: passed to ship, or used in the caller's own jobs.
  for set in $(yq "$e.secrets // [] | .[]" "$repos_yaml"); do
    for name in $(yq ".secrets.sets[\"$set\"] | keys | .[]" "$repos_yaml"); do
      grep -qE "secrets\.$name([^A-Z0-9_]|$)" "$d"/*.y*ml 2>/dev/null || issues+=("doesn't use secret $name ($set)")
    done
  done

  pins=$(tr ' ' '\n' <<<"$pins" | grep . | sort -uV | paste -sd, - || true)
  if [ ${#issues[@]} -eq 0 ]; then
    echo "- ✅ **$repo** ($pins)"
  else
    problems=$((problems + 1))
    echo "- ❌ **$repo** (${pins:-no pin})"
    for i in "${issues[@]}"; do echo "  - $i"; done
  fi
  if [ ${#warns[@]} -ne 0 ]; then
    for w in "${warns[@]}"; do echo "  - ⚠️ $w"; done
  fi
done

echo
if [ "$problems" -ne 0 ]; then
  echo "$problems repo(s) out of sync."
  exit 1
fi
echo "All repos in sync."
