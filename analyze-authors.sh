#!/bin/sh
# shellcheck shell=sh
# POSIX-compatible script - works on any shell (bash, zsh, sh, dash)
set -eu

#############################################
# Author Analyzer - Extract all name/email combinations
# Helps identify duplicates and create alias mappings
# Compatible with: bash 3+, zsh, sh, dash
#############################################

CONFIG_FILE="${CONFIG_FILE:-./wrapped.conf}"

if [ ! -f "$CONFIG_FILE" ]; then
  echo "ERROR: configuration file not found: $CONFIG_FILE" >&2
  echo "Usage: CONFIG_FILE=./wrapped.conf ./analyze-authors.sh" >&2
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
echo "  AUTHOR ANALYZER"
echo "  Period: $SINCE -> $UNTIL"
echo "========================================"
echo ""

# Temp files
TMP_RAW="$(mktemp)"
TMP_PROCESSED="$(mktemp)"

cleanup() {
  rm -f "$TMP_RAW" "$TMP_PROCESSED"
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
OUT_FILE="author_analysis.txt"

# Use awk for all aggregation (POSIX compatible)
# Get current date (POSIX compatible)
CURRENT_DATE=$(date '+%Y-%m-%d %H:%M:%S')

awk -F'|' -v since="$SINCE" -v until="$UNTIL" -v total="$total_commits" -v gendate="$CURRENT_DATE" '
BEGIN {
  OFS="|"
}

# Convert to lowercase (portable)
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

  # Track names per email (use marker to avoid duplicates)
  key = email SUBSEP name
  if (!(key in email_name_seen)) {
    email_name_seen[key] = 1
    if (email in email_names) {
      email_names[email] = email_names[email] "|" name
    } else {
      email_names[email] = name
    }
  }

  # Count by name
  name_count[name]++

  # Track emails per name
  key = name SUBSEP email
  if (!(key in name_email_seen)) {
    name_email_seen[key] = 1
    if (name in name_emails) {
      name_emails[name] = name_emails[name] "|" email
    } else {
      name_emails[name] = email
    }
  }

  # Track first names for duplicate detection
  first = tolower_str(first_word(name))
  if (first != "") {
    key = first SUBSEP email
    if (!(key in first_email_seen)) {
      first_email_seen[key] = 1
      # Store: first_name -> email|longest_name|count (will update count later)
      if (!(first SUBSEP email in first_name_data)) {
        first_name_data[first SUBSEP email] = name
        first_name_list[first] = (first in first_name_list) ? first_name_list[first] "#" email : email
      } else {
        # Keep longest name
        if (length(name) > length(first_name_data[first SUBSEP email])) {
          first_name_data[first SUBSEP email] = name
        }
      }
    }
  }
}

END {
  print "# AUTHOR ANALYSIS REPORT"
  print "# Generated: " gendate
  print "# Period: " since " -> " until
  print "# Total commits: " total
  print "#"
  print ""

  # ============================================
  # SECTION 1: All unique emails with their names
  # ============================================
  print "========================================"
  print "SECTION 1: ALL EMAILS (sorted by commits)"
  print "========================================"
  print ""
  print "Each email with all names used and commit count."
  print "Same person may have multiple emails - check Section 3 for potential matches."
  print ""

  # Sort by count (collect into array, then sort)
  n = 0
  for (email in email_count) {
    n++
    sorted_emails[n] = email_count[email] "|" email "|" email_names[email]
  }

  # Simple bubble sort by count (descending)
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
    # Reconstruct names (may contain |)
    names = ""
    for (j = 3; j <= length(parts); j++) {
      names = (names == "") ? parts[j] : names "|" parts[j]
    }

    print "[" cnt " commits] " email
    split(names, name_arr, "|")
    for (k = 1; k <= length(name_arr); k++) {
      if (name_arr[k] != "") print "    └─ " name_arr[k]
    }
    print ""
  }

  # ============================================
  # SECTION 2: All unique names with their emails
  # ============================================
  print ""
  print "========================================"
  print "SECTION 2: ALL NAMES (sorted by commits)"
  print "========================================"
  print ""
  print "Each name with all emails used."
  print "⚠️  Names used by MULTIPLE emails might be different people!"
  print ""

  # Sort names by count
  n = 0
  for (name in name_count) {
    n++
    sorted_names[n] = name_count[name] "|" name "|" name_emails[name]
  }

  for (i = 1; i <= n; i++) {
    for (j = i + 1; j <= n; j++) {
      split(sorted_names[i], a, "|")
      split(sorted_names[j], b, "|")
      if (a[1] + 0 < b[1] + 0) {
        tmp = sorted_names[i]
        sorted_names[i] = sorted_names[j]
        sorted_names[j] = tmp
      }
    }
  }

  for (i = 1; i <= n; i++) {
    split(sorted_names[i], parts, "|")
    cnt = parts[1]
    name = parts[2]
    emails = parts[3]

    # Count emails
    split(emails, email_arr, "|")
    email_cnt = 0
    for (k in email_arr) email_cnt++

    if (email_cnt > 1) {
      print "⚠️  [" cnt " commits] " name "  (MULTIPLE EMAILS!)"
    } else {
      print "[" cnt " commits] " name
    }

    for (k = 1; k <= email_cnt; k++) {
      if (email_arr[k] != "") print "    └─ " email_arr[k]
    }
    print ""
  }

  # ============================================
  # SECTION 3: Potential duplicates
  # ============================================
  print ""
  print "========================================"
  print "SECTION 3: POTENTIAL DUPLICATES"
  print "========================================"
  print ""
  print "People who might be the same based on similar names."
  print "⚠️  Review carefully - similar names might be DIFFERENT people!"
  print ""

  # Process first name groups
  for (first in first_name_list) {
    emails_str = first_name_list[first]
    split(emails_str, emails_arr, "#")

    # Count entries
    entry_cnt = 0
    for (k in emails_arr) entry_cnt++

    if (entry_cnt > 1) {
      # Build entries with counts
      delete entries
      for (k = 1; k <= entry_cnt; k++) {
        email = emails_arr[k]
        name = first_name_data[first SUBSEP email]
        cnt = email_count[email]
        entries[k] = cnt "|" email "|" name
      }

      # Sort entries by count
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

      print "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
      print "FIRST NAME: \"" first_cap "\" (" entry_cnt " entries)"
      print "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
      print ""

      all_emails = ""
      all_names = ""
      best_name = ""

      for (i = 1; i <= entry_cnt; i++) {
        split(entries[i], parts, "|")
        cnt = parts[1]
        email = parts[2]
        name = parts[3]

        print "  [" cnt " commits] " name
        print "                   <" email ">"

        if (i == 1) best_name = name
        all_emails = (all_emails == "") ? email : all_emails "," email
        # Add name if not already present
        if (index(all_names, name) == 0) {
          all_names = (all_names == "") ? name : all_names "," name
        }
      }

      print ""
      print "  → If same person, add to author_aliases.txt:"
      print "  " best_name "|" all_emails "," all_names
      print ""
    }
  }

  # ============================================
  # SECTION 4: Ready-to-use alias template
  # ============================================
  print ""
  print "========================================"
  print "SECTION 4: ALIAS FILE TEMPLATE"
  print "========================================"
  print ""
  print "# Copy lines below to author_aliases.txt and edit as needed"
  print "# Format: CanonicalName|alias1,alias2,email1,email2"
  print "#"
  print "# Instructions:"
  print "# 1. Uncomment lines for people you want to merge"
  print "# 2. Edit the canonical name (first field) as desired"
  print "# 3. Save as author_aliases.txt"
  print "# 4. Run wrapped.sh with AUTHOR_ALIASES_FILE=./author_aliases.txt"
  print ""

  for (first in first_name_list) {
    emails_str = first_name_list[first]
    split(emails_str, emails_arr, "#")

    entry_cnt = 0
    for (k in emails_arr) entry_cnt++

    if (entry_cnt > 1) {
      delete entries
      for (k = 1; k <= entry_cnt; k++) {
        email = emails_arr[k]
        name = first_name_data[first SUBSEP email]
        cnt = email_count[email]
        entries[k] = cnt "|" email "|" name
      }

      # Sort by count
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

      all_emails = ""
      all_names = ""
      best_name = ""

      for (i = 1; i <= entry_cnt; i++) {
        split(entries[i], parts, "|")
        email = parts[2]
        name = parts[3]

        if (i == 1) best_name = name
        all_emails = (all_emails == "") ? email : all_emails "," email
        if (index(all_names, name) == 0) {
          all_names = (all_names == "") ? name : all_names "," name
        }
      }

      print "# " best_name "|" all_emails "," all_names
    }
  }

  print ""
  print "# ========================================"
  print "# END OF REPORT"
  print "# ========================================"
}
' "$TMP_RAW" > "$OUT_FILE"

# Count stats using awk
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
echo "Analysis complete!"
echo ""
echo "Output saved to: $WORKDIR/$OUT_FILE"
echo ""
echo "Quick stats:"
echo "  - Unique emails: $unique_emails"
echo "  - Unique names: $unique_names"
echo ""

if [ "$dup_count" -gt 0 ]; then
  echo "⚠️  Found $dup_count potential duplicate groups to review!"
  echo ""
  echo "Next steps:"
  echo "  1. Review: cat $WORKDIR/$OUT_FILE"
  echo "  2. Look at Section 3 for potential duplicates"
  echo "  3. Copy relevant lines from Section 4 to author_aliases.txt"
  echo "  4. Edit and uncomment the lines you want to merge"
  echo "  5. Re-run wrapped.sh with AUTHOR_ALIASES_FILE=./author_aliases.txt"
fi

echo ""
