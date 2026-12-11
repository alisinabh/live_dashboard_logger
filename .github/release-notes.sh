#!/usr/bin/env bash
#
# Prints the CHANGELOG.md section of a tag: the lines between its heading
# ("## v0.1.0", optionally followed by a date) and the next "## " heading.
# Fails when the section is missing or empty.
#
#     bash .github/release-notes.sh v0.1.0 [CHANGELOG.md]

set -euo pipefail

tag="${1:?usage: release-notes.sh TAG [CHANGELOG]}"
changelog="${2:-CHANGELOG.md}"

notes="$(
  awk -v tag="$tag" '
    /^```/ { fenced = !fenced }
    !fenced && /^## / {
      if (found) exit
      if ($2 == tag) { found = 1; next }
    }
    found
  ' "$changelog" | sed '/./,$!d'
)"

if [[ -z "${notes//[[:space:]]/}" ]]; then
  echo "::error file=$changelog::$changelog has no \"## $tag\" section, or the section is empty" >&2
  exit 1
fi

printf '%s\n' "$notes"
