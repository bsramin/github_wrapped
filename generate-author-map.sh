#!/bin/sh
# shellcheck shell=sh
# POSIX-compatible script - works on any shell (bash, zsh, sh, dash)
set -eu

#############################################
# 2. GENERATE AUTHOR MAP - Create author_aliases.txt
# Analyzes git commits to find duplicate authors and
# generates an alias file for deduplication
# Compatible with: bash 3+, zsh, sh, dash
#############################################

CONFIG_FILE="${CONFIG_FILE:-./wrapped.conf}"

if [ ! -f "$CONFIG_FILE" ]; then
  echo "ERROR: configuration file not found: $CONFIG_FILE" >&2
  echo "Usage: CONFIG_FILE=./wrapped.conf ./generate-author-map.sh" >&2
  exit 1
fi

# shellcheck source=/dev/null
. "$CONFIG_FILE"

# Handle SCRIPT_DIR for different shells
if [ -n "${BASH_SOURCE:-}" ]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
elif [ -n "${ZSH_VERSION:-}" ]; then
  SCRIPT_DIR="$(cd "$(dirname "${(%):-%x}")" && pwd)"
else
  SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
fi

WORKDIR="${WORKDIR:-$SCRIPT_DIR}/github-wrapped"

# Get REPOS if not defined
if [ -z "${REPOS+x}" ]; then
  : "${ORG_NAME:?ORG_NAME not defined (required if REPOS is not defined)}"
  REPOS=$(gh repo list "$ORG_NAME" \
    --limit 1000 \
    --json nameWithOwner,isArchived \
    -q '.[] | select(.isArchived == false) | .nameWithOwner')
fi

: "${SINCE:?SINCE not defined}"
: "${UNTIL:?UNTIL not defined}"

cd "$WORKDIR"

echo "========================================"
echo "  GENERATE AUTHOR MAP"
echo "  Period: $SINCE -> $UNTIL"
echo "========================================"
echo ""

# Temp files
TMP_RAW="$(mktemp)"

cleanup() {
  rm -f "$TMP_RAW"
}
trap cleanup EXIT

# Collect all email|name combinations from all repos
echo "Scanning repositories..."

scan_repos() {
  echo "$REPOS" | while IFS= read -r full; do
    [ -z "$full" ] && continue
    repo="${full##*/}"
    [ ! -d "$repo/.git" ] && continue
    git -C "$repo" log --since="$SINCE" --until="$UNTIL" --pretty='%aE|%aN' 2>/dev/null || true
  done
}

scan_repos >> "$TMP_RAW"

total_commits=$(wc -l < "$TMP_RAW" | tr -d ' ')
echo "Total commits analyzed: $total_commits"
echo ""

# Output file
OUT_FILE="author_aliases.txt"

# Get current date (POSIX compatible)
CURRENT_DATE=$(date '+%Y-%m-%d %H:%M:%S')

# Use awk for all aggregation
awk -F'|' -v since="$SINCE" -v until="$UNTIL" -v total="$total_commits" -v gendate="$CURRENT_DATE" '
BEGIN {
  OFS="|"
}

# Convert to lowercase
function tolower_str(s) {
  return tolower(s)
}

# Get first word
function first_word(s) {
  split(s, words, " ")
  return words[1]
}

# Main processing
NF >= 2 && $1 != "" {
  email = tolower_str($1)
  name = $2

  # Count by email
  email_count[email]++

  # Track names per email
  key = email SUBSEP name
  if (!(key in email_name_seen)) {
    email_name_seen[key] = 1
    if (email in email_names) {
      email_names[email] = email_names[email] "|" name
    } else {
      email_names[email] = name
    }
  }

  # Track longest name per email
  if (!(email in email_longest) || length(name) > length(email_longest[email])) {
    email_longest[email] = name
  }

  # Track first names for duplicate detection
  first = tolower_str(first_word(name))
  if (first != "") {
    key = first SUBSEP email
    if (!(key in first_email_seen)) {
      first_email_seen[key] = 1
      if (!(first SUBSEP email in first_name_data)) {
        first_name_data[first SUBSEP email] = name
        first_name_list[first] = (first in first_name_list) ? first_name_list[first] "#" email : email
      } else {
        if (length(name) > length(first_name_data[first SUBSEP email])) {
          first_name_data[first SUBSEP email] = name
        }
      }
    }
  }
}

END {
  print "# Author Aliases File"
  print "# Generated: " gendate
  print "# Period: " since " -> " until
  print "# Total commits analyzed: " total
  print "#"
  print "# Format: CanonicalName|alias1,alias2,email1,email2"
  print "#"
  print "# Instructions:"
  print "# 1. Review the entries below"
  print "# 2. Uncomment and edit the lines you want to use"
  print "# 3. Set AUTHOR_ALIASES_FILE=./author_aliases.txt in your .conf file"
  print "# 4. Run CONFIG_FILE=./your.conf ./wrapped.sh"
  print "#"
  print ""

  # ============================================
  # Generate alias entries for potential duplicates
  # ============================================

  found_duplicates = 0

  for (first in first_name_list) {
    emails_str = first_name_list[first]
    split(emails_str, emails_arr, "#")

    # Count entries
    entry_cnt = 0
    for (k in emails_arr) entry_cnt++

    if (entry_cnt > 1) {
      found_duplicates = 1

      # Build entries with counts
      delete entries
      for (k = 1; k <= entry_cnt; k++) {
        email = emails_arr[k]
        name = first_name_data[first SUBSEP email]
        cnt = email_count[email]
        entries[k] = cnt "|" email "|" name
      }

      # Sort entries by count (descending) - bubble sort
      for (i = 1; i <= entry_cnt; i++) {
        for (j = i + 1; j <= entry_cnt; j++) {
          split(entries[i], a, "|")
          split(entries[j], b, "|")
          if (a[1] + 0 < b[1] + 0) {
            tmp = entries[i]
            entries[i] = entries[j]
            entries[j] = tmp
          }
        }
      }

      # Capitalize first letter
      first_cap = toupper(substr(first, 1, 1)) substr(first, 2)

      print "# ----------------------------------------"
      print "# POTENTIAL DUPLICATE: \"" first_cap "\""
      print "# ----------------------------------------"

      all_emails = ""
      all_names = ""
      best_name = ""
      total_cnt = 0

      for (i = 1; i <= entry_cnt; i++) {
        split(entries[i], parts, "|")
        cnt = parts[1]
        email = parts[2]
        name = parts[3]
        total_cnt += cnt

        print "#   [" cnt " commits] " name " <" email ">"

        if (i == 1) best_name = name
        all_emails = (all_emails == "") ? email : all_emails "," email
        if (index(all_names, name) == 0) {
          all_names = (all_names == "") ? name : all_names "," name
        }
      }

      print "#"
      print "# Uncomment the line below if these are the SAME person:"
      print "# " best_name "|" all_emails "," all_names
      print ""
    }
  }

  if (!found_duplicates) {
    print "# No potential duplicates found!"
    print "# All authors appear to have unique identities."
    print ""
  }

  # ============================================
  # List all unique authors
  # ============================================

  print ""
  print "# ========================================"
  print "# ALL AUTHORS BY EMAIL"
  print "# ========================================"
  print ""

  # Sort emails by count
  n = 0
  for (email in email_count) {
    n++
    sorted_emails[n] = email_count[email] "|" email
  }

  for (i = 1; i <= n; i++) {
    for (j = i + 1; j <= n; j++) {
      split(sorted_emails[i], a, "|")
      split(sorted_emails[j], b, "|")
      if (a[1] + 0 < b[1] + 0) {
        tmp = sorted_emails[i]
        sorted_emails[i] = sorted_emails[j]
        sorted_emails[j] = tmp
      }
    }
  }

  for (i = 1; i <= n; i++) {
    split(sorted_emails[i], parts, "|")
    cnt = parts[1]
    email = parts[2]
    name = email_longest[email]
    all = email_names[email]

    print "# [" cnt " commits] " email
    print "#    Name: " name

    # Count how many names
    split(all, name_arr, "|")
    name_cnt = 0
    for (k in name_arr) name_cnt++

    if (name_cnt > 1) {
      print "#    All names used: " gsub(/\|/, ", ", all) + 1 " variations"
    }
    print ""
  }

  print "# ========================================"
  print "# END OF FILE"
  print "# ========================================"
}
' "$TMP_RAW" > "$OUT_FILE"

# Count stats
unique_emails=$(awk -F'|' '$1 != "" {emails[tolower($1)]=1} END {for(e in emails) n++; print n}' "$TMP_RAW")
unique_names=$(awk -F'|' '$2 != "" {names[$2]=1} END {for(n in names) cnt++; print cnt}' "$TMP_RAW")

# Count potential duplicates
dup_count=$(awk -F'|' '
$1 != "" && $2 != "" {
  email = tolower($1)
  name = $2
  split(name, words, " ")
  first = tolower(words[1])
  if (first != "" && !(first SUBSEP email in seen)) {
    seen[first SUBSEP email] = 1
    first_emails[first] = (first in first_emails) ? first_emails[first] " " email : email
  }
}
END {
  dup = 0
  for (f in first_emails) {
    n = split(first_emails[f], arr, " ")
    if (n > 1) dup++
  }
  print dup
}
' "$TMP_RAW")

echo ""
echo "========================================"
echo "  AUTHOR MAP GENERATED"
echo "========================================"
echo ""
echo "Output: $WORKDIR/$OUT_FILE"
echo ""
echo "Statistics:"
echo "  - Unique emails: $unique_emails"
echo "  - Unique names: $unique_names"
echo "  - Potential duplicates: $dup_count"
echo ""

if [ "$dup_count" -gt 0 ]; then
  echo "Next steps:"
  echo "  1. Edit $OUT_FILE"
  echo "  2. Uncomment the alias lines for authors you want to merge"
  echo "  3. Set AUTHOR_ALIASES_FILE=./$OUT_FILE in wrapped.conf"
  echo "  4. CONFIG_FILE=$CONFIG_FILE ./wrapped.sh"
else
  echo "No duplicates found!"
  echo ""
  echo "Next step: CONFIG_FILE=$CONFIG_FILE ./wrapped.sh"
fi

echo ""
