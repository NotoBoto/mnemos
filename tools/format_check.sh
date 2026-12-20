#!/bin/sh
# Formatting of the Dart files a branch changes, before the push (CI's "Format" step
# checks the whole tree with the same command; 5 of 14 failed PR runs were formatting).
# Used by .githooks/pre-push; by hand:  sh tools/format_check.sh [<commit>]   (default HEAD)
#
# Checks the .dart files added or changed between the merge base with origin/main and
# <commit>, as they are in <commit>: a file that is the same in the working tree is read
# from disk (one dart run for all of them), any other one from git, one by one.
# Exit 1 only if dart format would change a file. No Dart files changed: nothing runs.
# The local dart is used; a note is printed when the local Flutter is not the version of
# .flutter-version that CI formats with.
# No dart in PATH, no origin/main, dart itself failing: a warning and exit 0, since the
# push is still checked by CI and a machine without Flutter must be able to push.
set -u

sha="${1:-HEAD}"
warn() { echo "format_check: warning: $*; formatting is NOT checked (CI will check it)." >&2; exit 0; }

cd "$(git rev-parse --show-toplevel)" || exit 0
base=$(git merge-base origin/main "$sha" 2>/dev/null) || warn "no merge base of origin/main and $sha"
files=$(git -c core.quotePath=false diff --name-only --no-renames --diff-filter=AM "$base" "$sha" -- '*.dart') ||
  warn "git diff $base $sha failed"
[ -n "$files" ] || exit 0
command -v dart >/dev/null 2>&1 || warn "dart is not in PATH"
# CI formats with the Flutter of .flutter-version; another local version can disagree.
local_version=$(sed -n 's/.*"frameworkVersion": *"\([^"]*\)".*/\1/p' \
  "$(dirname "$(command -v dart)")/cache/flutter.version.json" 2>/dev/null) || local_version=
if [ -n "$local_version" ] && [ -f .flutter-version ] && [ "$local_version" != "$(cat .flutter-version)" ]; then
  echo "format_check: note: local Flutter is $local_version, CI uses $(cat .flutter-version); their formatting can differ." >&2
fi

tmp=$(mktemp -d 2>/dev/null) || warn "mktemp failed"
trap 'rm -rf "$tmp"' EXIT
: >"$tmp/disk"
: >"$tmp/out"
status=0

printf '%s\n' "$files" | while IFS= read -r f; do
  case "$f" in '"'*) continue ;; esac # a name git had to quote: left to CI
  if git diff --quiet "$sha" -- "$f" 2>/dev/null; then
    printf '%s\0' "$f" >>"$tmp/disk"
  else
    # The working tree differs from the pushed commit (uncommitted edits, another branch).
    git show "$sha:$f" 2>/dev/null |
      dart format --output=none --set-exit-if-changed --stdin-name="$f" >>"$tmp/out" 2>&1 ||
      echo "$f" >>"$tmp/failed"
  fi
done
if [ -s "$tmp/disk" ]; then
  xargs -0 dart format --output=none --set-exit-if-changed <"$tmp/disk" >>"$tmp/out" 2>&1 || status=$?
fi

changed=$(sed -n 's/^Changed //p' "$tmp/out" | tr '\\' '/' | sort -u)
if [ -n "$changed" ]; then
  n=$(printf '%s\n' "$changed" | wc -l | tr -d ' ')
  echo "format_check: dart format would change $n file(s) of commit $(git rev-parse --short "$sha"):" >&2
  printf '%s\n' "$changed" | sed 's/^/  /' >&2
  echo "Fix:  dart format $(printf '%s\n' "$changed" | tr '\n' ' ')" >&2
  echo "then commit and push again." >&2
  exit 1
fi
if [ "$status" -ne 0 ] || [ -s "$tmp/failed" ]; then
  tail -n 15 "$tmp/out" >&2
  warn "dart format failed without naming a file to change (see above)"
fi
exit 0
