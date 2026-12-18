#!/bin/sh
# Process mechanics of a branch and its pull request (plan/README.md, step 6, item 5).
# Used by .githooks/pre-push and by the "PR rules" CI job.
#   pr_rules.sh branch  <name>     branch is not claude/... and not main
#   pr_rules.sh commits <range>    no attribution in commit messages
#   pr_rules.sh body    <file>     PR title+body: sections, review level, no attribution
# Exit 1 with a message on the first broken rule.
set -u

# "Claude" as a word (also "Claude." and "Claude-made"), its tools and trailers;
# ".claude/", "claude/" and "CLAUDE.md" are paths, not mentions.
ATTRIBUTION='co-?authored[- ]by|anthropic|generated with|claude code|(^|[^./a-z_-])claude([^/a-z.]|[.]([^a-z]|$)|$)'

fail() { echo "pr_rules: $*" >&2; exit 1; }

case "${1:-}" in
  branch)
    case "${2:-}" in
      claude/*) fail "rename branch '$2' before the first push: git branch -m stage-NN-... or docs-..." ;;
      main) fail "direct push to main needs the user's yes; open a pull request" ;;
    esac ;;
  commits)
    git rev-list "$2" >/dev/null 2>&1 || fail "bad commit range '$2'"
    bad=$(git log --format='%h %B' "$2" | grep -inE "$ATTRIBUTION" | head -5)
    [ -z "$bad" ] || fail "attribution in commit messages (CLAUDE.md, no mentions of Claude):
$bad" ;;
  body)
    f="$2"
    bad=$(grep -inE "$ATTRIBUTION" "$f" | head -5)
    [ -z "$bad" ] || fail "attribution in the PR title or description:
$bad"
    for s in 'Summary' 'Decisions' 'User checks' 'After merge'; do
      grep -qiE "^##+[[:space:]]*$s[[:space:]]*\$" "$f" || fail "PR description has no '## $s' section (empty one says 'none')"
    done
    grep -qiE '(review level|уровень ревью|Уровень ревью)[^A-Za-z]{0,6}(А|Б|В|A|B|V)([^A-Za-z]|$)' "$f" ||
      fail "PR description has no 'Review level: А, Б or В' line" ;;
  *) fail "usage: pr_rules.sh branch|commits|body <arg>" ;;
esac
