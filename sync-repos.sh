#!/bin/sh
# shellcheck shell=sh
# POSIX-compatible script - works on any shell (bash, zsh, sh, dash)
set -eu

#############################################
# 1. SYNC REPOS - Clone and update repositories
# Compatible with: bash 3+, zsh, sh, dash
#############################################

# ---------- Dependency checks ----------
need_cmd() {
  command -v "$1" >/dev/null 2>&1 || return 1
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

require_cmds() {
  missing=""
  for c in "$@"; do
    if ! need_cmd "$c"; then
      missing="$missing $c"
    fi
  done
  if [ -n "$missing" ]; then
    echo "ERROR: missing dependencies:$missing" >&2
    echo "Suggestions:" >&2
    echo " - macOS: brew install$missing" >&2
    echo " - Linux: use apt/yum/pacman depending on your distro" >&2
    exit 1
  fi
}

require_cmds gh git

#############################################
# Config loading
#############################################

CONFIG_FILE="${CONFIG_FILE:-./wrapped.conf}"

if [ ! -f "$CONFIG_FILE" ]; then
  echo "ERROR: configuration file not found: $CONFIG_FILE" >&2
  echo "Usage: CONFIG_FILE=./wrapped.conf ./sync-repos.sh" >&2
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

#############################################
# Repo discovery (automatic if REPOS unset)
#############################################

if [ -z "${REPOS+x}" ]; then
  : "${ORG_NAME:?ORG_NAME not defined (required if REPOS is not defined)}"
  echo "Fetching repository list for organization: $ORG_NAME ..."
  REPOS=$(gh repo list "$ORG_NAME" \
    --limit 1000 \
    --json nameWithOwner,isArchived \
    -q '.[] | select(.isArchived == false) | .nameWithOwner')
fi

: "${AUTO_CLONE:=true}"

# Verify gh auth
if ! gh auth status >/dev/null 2>&1; then
  die "gh not authenticated. Run: gh auth login"
fi

# ---------- Setup ----------
mkdir -p "$WORKDIR"
cd "$WORKDIR"

clone_or_update_repo() {
  full="$1"
  name="${full##*/}"

  if [ ! -d "$name/.git" ]; then
    if [ "$AUTO_CLONE" = "true" ]; then
      echo "Cloning $full ..."
      gh repo clone "$full" "$name" >/dev/null
    else
      echo "SKIP: repo $name not present and AUTO_CLONE=false"
      return 1
    fi
  else
    echo "Updating $full ..."
    (cd "$name" && git fetch --all --prune >/dev/null)
  fi
}

# Count repos (POSIX compatible)
repo_count=$(echo "$REPOS" | grep -c . || echo 0)

echo ""
echo "========================================"
echo "  SYNC REPOS"
echo "  Found $repo_count repositories"
echo "========================================"
echo ""

# ---------- Main loop ----------
synced=0
failed=0

# Process repos (POSIX compatible - works with newline-separated string)
echo "$REPOS" | while IFS= read -r full; do
  [ -z "$full" ] && continue
  clone_or_update_repo "$full"
done

echo ""
echo "========================================"
echo "  SYNC COMPLETE"
echo "  Workdir: $WORKDIR"
echo "========================================"
echo ""
echo "Next step: CONFIG_FILE=$CONFIG_FILE ./generate-author-map.sh"
