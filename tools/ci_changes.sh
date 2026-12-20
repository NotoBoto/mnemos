#!/bin/sh
# Does a change touch code, or documents only? Used by the "Changes" job of
# .github/workflows/ci.yml: on documents only the build and test jobs are skipped.
#   ci_changes.sh event pull_request <base branch>    the change of this CI run (HEAD)
#   ci_changes.sh event push <before sha>
#   ci_changes.sh diff <base> <head>                  the change between two commits
#   ci_changes.sh classify                            file names on stdin, one per line
# Prints "code=true" or "code=false" on stdout, the reason on stderr.
# Any doubt means code=true: an unknown event, no base commit, an empty list, a git
# error, a file name git had to quote.
# A pull request is compared with its base, but its checks belong to its head commit
# and stay on it when the base is changed later (CI does not run again). So only a
# pull request into main may skip: for any other base the head can hold code that main
# has never built.
#
# Documents: plan/**, docs/**, .claude/agents/** and *.md elsewhere. Not documents:
#   docs/*_SPEC.md   read by tools/spec_trace.dart and by tests (ops_table_test.dart,
#                    tdlib_channel_backend_test.dart);
#   app/**, web/**   whatever lies there can end up in a build;
#   **/assets/**     asset folders are bundled whole (packages/mnemos_core/assets).
set -u

is_doc() {
  case "$1" in
    docs/*_SPEC.md | app/* | web/* | assets/* | */assets/*) return 1 ;;
    plan/* | docs/* | .claude/agents/*) return 0 ;;
    *.md) return 0 ;;
  esac
  return 1
}

classify() {
  n=0
  while IFS= read -r f || [ -n "$f" ]; do
    [ -n "$f" ] || continue
    n=$((n + 1))
    if ! is_doc "$f"; then
      echo "ci_changes: code: $f" >&2
      echo "code=true"
      return 0
    fi
  done
  if [ "$n" -eq 0 ]; then
    echo "ci_changes: no changed files listed; running everything" >&2
    echo "code=true"
  else
    echo "ci_changes: documents only ($n files)" >&2
    echo "code=false"
  fi
}

all() {
  echo "ci_changes: $*; running everything" >&2
  echo "code=true"
}

# --no-renames: a file moved from code to documents is listed under both names.
diff_names() {
  git rev-parse -q --verify "$1^{commit}" >/dev/null 2>&1 || return 1
  git rev-parse -q --verify "$2^{commit}" >/dev/null 2>&1 || return 1
  git -c core.quotePath=false diff --name-only --no-renames "$1" "$2"
}

from_diff() {
  if names=$(diff_names "$1" "$2"); then
    printf '%s\n' "$names" | classify
  else
    all "cannot compare '$1' and '$2'"
  fi
}

case "${1:-}" in
  classify) classify ;;
  diff) from_diff "${2:-}" "${3:-}" ;;
  event)
    case "${2:-}" in
      pull_request)
        # HEAD is the merge of the branch into its base; the first parent is the base.
        if [ "${3:-}" != main ]; then
          all "the pull request's base is '${3:-}', not main"
        elif git rev-parse -q --verify 'HEAD^2^{commit}' >/dev/null 2>&1; then
          from_diff 'HEAD^1' HEAD
        else
          all "HEAD is not a merge commit"
        fi ;;
      push)
        # Squash merges only: the pushed commit's parent is the commit before the push.
        before="${3:-}"
        if [ -n "$before" ] && [ "$(git rev-parse -q --verify 'HEAD^1^{commit}' 2>/dev/null)" = "$before" ]; then
          from_diff "$before" HEAD
        else
          all "the push is not one commit on top of '$before'"
        fi ;;
      *) all "event '${2:-}'" ;;
    esac ;;
  *)
    echo "usage: ci_changes.sh event pull_request <base> | event push <before> | diff <base> <head> | classify" >&2
    exit 2 ;;
esac
