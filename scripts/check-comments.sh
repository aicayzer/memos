#!/usr/bin/env bash
# Fails when a line a change adds carries a comment of a kind the repository's comment rule bans.
#
#   BASE=<commit> HEAD=<commit> scripts/check-comments.sh   # in CI: the lines added from BASE to HEAD
#   scripts/check-comments.sh --all                         # every line of the checked files counts as added
#
# Banned: a `///` doc comment, our own issue or pull request numbers, the two upper-case markers for work left
# undone, and the two phrases for what the code did before. The cases are in `check-comments.test.sh`. A phrase
# such as "no longer" is not banned: it often states current behavior.
# Only whole-line comments are read (`//` in Swift, TypeScript and JavaScript, `#` in shell, Python and YAML);
# a trailing comment is not. Generated sources, Markdown and agent files are not checked.
set -euo pipefail

suffix="Put the reason in the pull request or an issue, or delete the comment."

# awk program for one file: -v kind=swift|sh|yml|js, -v path=<path>, -v added=all or ",3,4,9,".
read -r -d '' program <<'AWK' || true
function is_added(n) { return added == "all" || index(added, "," n ",") > 0 }

function report(n, reason, bare) {
  printf "::error file=%s,line=%d::%s%s\n", path, n, reason, bare ? "" : " " suffix
  found = 1
}

{
  s = $0; sub(/^[ \t]+/, "", s)
  if (kind == "swift" || kind == "js") whole = substr(s, 1, 2) == "//"
  else whole = substr(s, 1, 1) == "#" && !(NR == 1 && substr(s, 1, 2) == "#!")

  if (!whole) next

  if (is_added(NR)) {
    text = s
    sub(/^(\/+|#+)/, "", text)
    lower = tolower(text)
    if (kind == "swift" && substr(s, 1, 3) == "///")
      report(NR, "Memos has no doc comments; use // for a comment the code cannot carry.", 1)
    else if (text ~ /(^|[^A-Za-z0-9_.\/-])#[0-9][0-9]?[0-9]?[0-9]?[0-9]?([^0-9A-Za-z_]|$)/ ||
        text ~ /withmarfa\/[A-Za-z0-9._-]+#[0-9]/ ||
        text ~ /github\.com\/withmarfa\/[^ ]*\/(issues|pull)\/[0-9]/)
      report(NR, "This comment names one of our issues or pull requests.")
    else if (text ~ /(^|[^A-Za-z0-9_])(TODO|FIXME)([^A-Za-z0-9_]|$)/)
      report(NR, "This comment holds a TODO or FIXME.")
    else if (lower ~ /(^|[^a-z])(previously|used to be)([^a-z]|$)/)
      report(NR, "This comment says what the code did before.")
  }
}

END { exit found ? 1 : 0 }
AWK

kind_of() {
  case "$1" in
    *.swift) echo swift ;;
    *.sh | *.bash | *.py) echo sh ;;
    *.yml | *.yaml) echo yml ;;
    *.ts | *.tsx | *.mjs | *.js | *.cjs) echo js ;;
    *) return 1 ;;
  esac
}

checked() {
  case "$1" in
    Memos.xcodeproj/* | editor/pnpm-lock.yaml | editor/dist/*) return 1 ;;
    *.md | .claude/* | .codex/*) return 1 ;;
  esac
  kind_of "$1" >/dev/null
}

# Prints the unified diff from base to head, or stops the check: an unreadable diff must not pass.
added_lines() {
  git -c core.quotePath=false diff -U0 --no-color "$1...$2" -- 2>/dev/null ||
    git -c core.quotePath=false diff -U0 --no-color "$1" "$2" -- 2>/dev/null || {
    echo "check-comments: cannot read the diff from $1 to $2, so no added line was checked." >&2
    return 2
  }
}

group_added() {
  awk '
    function flush() { if (path != "" && lines != "") print path "\t," lines; lines = "" }
    !hunk && /^\+\+\+ / && prev ~ /^--- / {
      flush()
      path = $0; sub(/^\+\+\+ /, "", path); sub(/\t.*$/, "", path)
      if (path == "/dev/null") path = ""; else sub(/^b\//, "", path)
      prev = $0; next
    }
    !hunk && /^@@ / {
      split($2, o, ","); split($3, a, ",")
      oldn = o[2] == "" ? 1 : o[2] + 0; newn = a[2] == "" ? 1 : a[2] + 0
      start = substr(a[1], 2) + 0
      for (i = 0; i < newn && path != ""; i++) lines = lines (start + i) ","
      hunk = oldn + newn > 0
      prev = $0; next
    }
    hunk {
      if (/^-/) oldn--; else if (/^\+/) newn--
      if (oldn <= 0 && newn <= 0) hunk = 0
    }
    { prev = $0 }
    END { flush() }'
}

status=0
scan() {
  local path="$1" added="$2" kind
  kind="$(kind_of "${path}")"
  git show "${head}:${path}" |
    awk -v kind="${kind}" -v path="${path}" -v added="${added}" -v suffix="${suffix}" "${program}" || status=1
}

head="${HEAD:-HEAD}"

if [[ "${1:-}" == "--all" ]]; then
  paths="$(git -c core.quotePath=false ls-tree -r --name-only "${head}")"
  while IFS= read -r path; do
    [[ -n "${path}" ]] && checked "${path}" && scan "${path}" all
  done <<<"${paths}"
else
  base="${BASE:-}"
  if [[ -z "${base}" || "${base}" =~ ^0+$ ]]; then
    echo "check-comments: no base commit, so no added line was checked."
    exit 0
  fi
  if ! git cat-file -e "${base}^{commit}" 2>/dev/null; then
    git fetch --quiet --no-tags --depth=1 origin "${base}" 2>/dev/null || true
  fi
  if ! git cat-file -e "${base}^{commit}" 2>/dev/null; then
    echo "check-comments: the base commit ${base} is not available, so no added line was checked."
    exit 0
  fi
  diff="$(added_lines "${base}" "${head}")" || exit 2
  grouped="$(group_added <<<"${diff}")"
  while IFS=$'\t' read -r path added; do
    [[ -n "${path}" ]] && checked "${path}" && scan "${path}" "${added}"
  done <<<"${grouped}"
fi

exit "${status}"
