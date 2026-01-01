#!/bin/sh
# shellcheck shell=sh
# POSIX-compatible script - works on bash 3+, zsh, sh, dash
set -eu

#############################################
# 3. WRAPPED - Generate GitHub Wrapped report
# Assumes repos are already synced (run sync-repos.sh first)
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

require_cmds gh git awk sort uniq wc sed jq

#############################################
# Config loading
#############################################

CONFIG_FILE="${CONFIG_FILE:-./wrapped.conf}"

if [ ! -f "$CONFIG_FILE" ]; then
  echo "ERROR: configuration file not found: $CONFIG_FILE" >&2
  echo "Usage: CONFIG_FILE=./wrapped.conf ./wrapped.sh" >&2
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
# Repo discovery
#############################################

if [ -z "${REPOS+x}" ]; then
  : "${ORG_NAME:?ORG_NAME not defined (required if REPOS is not defined)}"
  REPOS=$(gh repo list "$ORG_NAME" \
    --limit 1000 \
    --json nameWithOwner,isArchived \
    -q '.[] | select(.isArchived == false) | .nameWithOwner')
fi

: "${SINCE:?SINCE not defined}"
: "${UNTIL:?UNTIL not defined}"
: "${WORKDIR:?WORKDIR not defined}"
: "${DEFAULT_BRANCH_ONLY:=true}"
: "${TOP_N:=10}"
: "${TOP_DAYS_N:=10}"
: "${OUT_CSV:=wrapped_by_repo.csv}"
: "${OUT_SUMMARY:=wrapped_summary.txt}"
: "${OUT_JSON:=wrapped.json}"
: "${AUTHOR_ALIASES_FILE:=}"
# Accent color theme (hex without #): violet, indigo, blue, cyan, teal, green, orange, red, pink
: "${ACCENT_COLOR:=violet}"

#############################################
# Author alias loading
#############################################

TMP_ALIAS_FILE=""
if [ -n "$WORKDIR/$AUTHOR_ALIASES_FILE" ] && [ -f "$WORKDIR/$AUTHOR_ALIASES_FILE" ]; then
  echo "Loading author aliases from: $WORKDIR/$AUTHOR_ALIASES_FILE"
  TMP_ALIAS_FILE="$WORKDIR/$AUTHOR_ALIASES_FILE"
  alias_count=$(grep -v '^#' "$WORKDIR/$AUTHOR_ALIASES_FILE" | grep -c '|' || echo 0)
  echo "  Found $alias_count alias entries"
fi

# ---------- Setup ----------
if [ ! -d "$WORKDIR" ]; then
  die "Workdir not found: $WORKDIR. Run ./sync-repos.sh first."
fi
cd "$WORKDIR"

TMP_REPO_ROWS="$(mktemp)"
TMP_AUTH_COMMITS="$(mktemp)"
TMP_AUTH_LINES="$(mktemp)"
TMP_AUTH_RAW="$(mktemp)"
TMP_HOURS="$(mktemp)"
TMP_DAYS="$(mktemp)"
TMP_WEEKDAYS="$(mktemp)"

cleanup() {
  rm -f "$TMP_REPO_ROWS" "$TMP_AUTH_COMMITS" "$TMP_AUTH_LINES" "$TMP_AUTH_RAW" "$TMP_HOURS" "$TMP_DAYS" "$TMP_WEEKDAYS"
}
trap cleanup EXIT

get_default_branch() {
  full="$1"
  gh repo view "$full" --json defaultBranchRef -q '.defaultBranchRef.name'
}

# Output files init
echo "repo,branch,since,until,commits,lines_added,lines_removed,net,churn" > "$OUT_CSV"
echo "GitHub Wrapped" > "$OUT_SUMMARY"
echo "Period: $SINCE -> $UNTIL" >> "$OUT_SUMMARY"
echo "Workdir: $WORKDIR" >> "$OUT_SUMMARY"
echo "" >> "$OUT_SUMMARY"

: > "$TMP_REPO_ROWS"
: > "$TMP_AUTH_COMMITS"
: > "$TMP_AUTH_LINES"
: > "$TMP_AUTH_RAW"
: > "$TMP_HOURS"
: > "$TMP_DAYS"
: > "$TMP_WEEKDAYS"

# Defaults
GENERATE_HTML="${GENERATE_HTML:-true}"
GENERATE_NOTION_MD="${GENERATE_NOTION_MD:-true}"
OUT_HTML="${OUT_HTML:-wrapped.html}"
OUT_NOTION_MD="${OUT_NOTION_MD:-NOTION.md}"

echo ""
echo "========================================"
echo "  GITHUB WRAPPED"
echo "  Period: $SINCE -> $UNTIL"
echo "========================================"
echo ""

#############################################
# Color Theme
#############################################
get_accent_colors() {
  case "$1" in
    violet)   echo "#7c3aed #8b5cf6 #a855f7 124,58,237" ;;
    indigo)   echo "#4f46e5 #6366f1 #818cf8 79,70,229" ;;
    blue)     echo "#2563eb #3b82f6 #60a5fa 37,99,235" ;;
    cyan)     echo "#0891b2 #06b6d4 #22d3ee 8,145,178" ;;
    teal)     echo "#0d9488 #14b8a6 #2dd4bf 13,148,136" ;;
    green)    echo "#059669 #10b981 #34d399 5,150,105" ;;
    orange)   echo "#ea580c #f97316 #fb923c 234,88,12" ;;
    red)      echo "#dc2626 #ef4444 #f87171 220,38,38" ;;
    pink)     echo "#db2777 #ec4899 #f472b6 219,39,119" ;;
    *)        echo "#7c3aed #8b5cf6 #a855f7 124,58,237" ;; # default violet
  esac
}

ACCENT_COLORS=$(get_accent_colors "$ACCENT_COLOR")
ACCENT_1=$(echo "$ACCENT_COLORS" | awk '{print $1}')
ACCENT_2=$(echo "$ACCENT_COLORS" | awk '{print $2}')
ACCENT_3=$(echo "$ACCENT_COLORS" | awk '{print $3}')
ACCENT_RGB=$(echo "$ACCENT_COLORS" | awk '{print $4}')

#############################################
# Date Formatting (YYYY-MM-DD -> "Jan 1, 2025")
#############################################
format_date() {
  date_str="$1"
  # Extract year, month, day
  year=$(echo "$date_str" | cut -d'-' -f1)
  month=$(echo "$date_str" | cut -d'-' -f2)
  day=$(echo "$date_str" | cut -d'-' -f3 | sed 's/^0//')

  case "$month" in
    01) mon="Jan" ;; 02) mon="Feb" ;; 03) mon="Mar" ;; 04) mon="Apr" ;;
    05) mon="May" ;; 06) mon="Jun" ;; 07) mon="Jul" ;; 08) mon="Aug" ;;
    09) mon="Sep" ;; 10) mon="Oct" ;; 11) mon="Nov" ;; 12) mon="Dec" ;;
    *) mon="$month" ;;
  esac

  echo "$mon $day, $year"
}

#############################################
# HTML Generation Function
#############################################
generate_html_from_json() {
  input_json="$1"
  out_html="$2"

  [ -f "$input_json" ] || { echo "ERROR: JSON not found: $input_json" >&2; return 1; }

  since="$(jq -r '.period.since // "—"' "$input_json")"
  until="$(jq -r '.period.until // "—"' "$input_json")"
  since_fmt="$(format_date "$since")"
  until_fmt="$(format_date "$until")"

  total_commits="$(jq -r '.totals.commits // 0' "$input_json")"
  total_added="$(jq -r '.totals.lines_added // 0' "$input_json")"
  total_removed="$(jq -r '.totals.lines_removed // 0' "$input_json")"
  total_net="$(jq -r '.totals.net // 0' "$input_json")"
  total_churn="$(jq -r '.totals.churn // 0' "$input_json")"

  most_commits_repo="$(jq -r '.highlights.most_commits_repo // "—"' "$input_json")"
  most_active_hour="$(jq -r '.highlights.most_active_hour // "—"' "$input_json")"
  top_weekday="$(jq -r '.highlights.top_weekday // "—"' "$input_json")"

  fmt_num() {
    printf "%'d" "$1" 2>/dev/null || echo "$1"
  }

  authors_commits_rows="$(jq -r '.top_authors.by_commits // [] | .[:10] | .[] |
    "<tr><td class=\"author-name\">\(.author)</td><td class=\"num\">\(.commits)</td></tr>"' "$input_json")"

  authors_churn_rows="$(jq -r '.top_authors.by_churn // [] | .[:10] | .[] |
    "<tr><td class=\"author-name\">\(.author)</td><td class=\"num green\">+\(.lines_added)</td><td class=\"num red\">-\(.lines_removed)</td><td class=\"num\">\(.churn)</td></tr>"' "$input_json")"

  top_hours_rows="$(jq -r '.time.top_hours // [] | .[:8] | .[] |
    "<div class=\"time-item\"><span class=\"time-label\">\(.hour):00</span><span class=\"time-value\">\(.commits)</span></div>"' "$input_json")"

  weekdays_rows="$(jq -r '.time.weekdays // [] | .[] |
    "<div class=\"weekday-item\"><span class=\"weekday-name\">\(.weekday)</span><span class=\"weekday-value\">\(.commits)</span></div>"' "$input_json")"

  max_churn="$(jq -r '[.repos // [] | .[].churn] | max // 1' "$input_json")"
  repos_rows="$(jq -r --arg max "$max_churn" '.repos // [] | sort_by(.commits) | reverse | .[:15] | .[] |
    "<tr>
      <td class=\"repo-name\">\(.repo | split("/") | .[-1])</td>
      <td class=\"num\">\(.commits)</td>
      <td class=\"num green\">+\(.lines_added)</td>
      <td class=\"num red\">-\(.lines_removed)</td>
      <td><div class=\"bar-container\"><div class=\"bar-fill\" style=\"width: \(((.churn / ($max | tonumber)) * 100) | floor)%\"></div></div></td>
    </tr>"' "$input_json")"

  cat > "$out_html" <<HTML
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>GitHub Wrapped ${since%%-*}</title>
  <link rel="preconnect" href="https://fonts.googleapis.com">
  <link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
  <link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700;800;900&display=swap" rel="stylesheet">
  <style>
    * { margin: 0; padding: 0; box-sizing: border-box; }
    :root {
      --bg-dark: #0a0a0f;
      --bg-card: rgba(255,255,255,0.03);
      --bg-card-hover: rgba(255,255,255,0.06);
      --border: rgba(255,255,255,0.08);
      --text-primary: #ffffff;
      --text-secondary: rgba(255,255,255,0.6);
      --text-muted: rgba(255,255,255,0.4);
      --accent-1: ${ACCENT_1};
      --accent-2: ${ACCENT_2};
      --accent-3: ${ACCENT_3};
      --green: #10b981;
      --red: #ef4444;
      --gradient-1: linear-gradient(135deg, ${ACCENT_1} 0%, ${ACCENT_2} 50%, ${ACCENT_3} 100%);
      --gradient-hero: linear-gradient(180deg, rgba(${ACCENT_RGB},0.15) 0%, transparent 50%);
    }
    body { font-family: 'Inter', -apple-system, BlinkMacSystemFont, sans-serif; background: var(--bg-dark); color: var(--text-primary); min-height: 100vh; line-height: 1.5; }
    .container { max-width: 1200px; margin: 0 auto; padding: 0 24px; }
    .hero { padding: 80px 0 60px; text-align: center; background: var(--gradient-hero); position: relative; overflow: hidden; margin: 0 0 50px 0; border-bottom: 1px solid #333}
    .hero::before { content: ''; position: absolute; top: -50%; left: -50%; width: 200%; height: 200%; background: radial-gradient(circle at 50% 50%, rgba(${ACCENT_RGB},0.1) 0%, transparent 50%); animation: pulse 8s ease-in-out infinite; }
    @keyframes pulse { 0%, 100% { transform: scale(1); opacity: 0.5; } 50% { transform: scale(1.1); opacity: 0.8; } }
    .hero-content { position: relative; z-index: 1; }
    .hero-badge { display: inline-flex; align-items: center; gap: 8px; padding: 8px 16px; background: var(--bg-card); border: 1px solid var(--border); border-radius: 100px; font-size: 14px; color: var(--text-secondary); margin-bottom: 24px; }
    .hero-badge svg { width: 18px; height: 18px; }
    .hero h1 { font-size: clamp(48px, 8vw, 80px); font-weight: 900; letter-spacing: -0.03em; background: var(--gradient-1); -webkit-background-clip: text; -webkit-text-fill-color: transparent; background-clip: text; margin-bottom: 16px; }
    .hero-period { font-size: 20px; color: var(--text-secondary); font-weight: 500; }
    .stats-grid { display: grid; grid-template-columns: repeat(4, 1fr); gap: 16px; margin: -40px 0 60px; position: relative; z-index: 2; }
    @media (max-width: 900px) { .stats-grid { grid-template-columns: repeat(2, 1fr); } }
    @media (max-width: 500px) { .stats-grid { grid-template-columns: 1fr; } }
    .stat-card { background: var(--bg-card); border: 1px solid var(--border); border-radius: 20px; padding: 28px; transition: all 0.3s ease; position: relative; overflow: hidden; }
    .stat-card:hover { background: var(--bg-card-hover); transform: translateY(-4px); border-color: rgba(${ACCENT_RGB},0.3); }
    .stat-card.highlight { background: var(--gradient-1); border: none; }
    .stat-card.highlight .stat-label, .stat-card.highlight .stat-value { color: white; }
    .stat-label { font-size: 13px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.05em; color: var(--text-muted); margin-bottom: 12px; }
    .stat-value { font-size: 36px; font-weight: 800; letter-spacing: -0.02em; color: var(--text-primary); }
    .stat-card .stat-sub { font-size: 14px; color: var(--text-secondary); margin-top: 8px; }
    .section { margin-bottom: 60px; }
    .section-header { display: flex; align-items: center; gap: 12px; margin-bottom: 24px; }
    .section-icon { width: 40px; height: 40px; background: var(--gradient-1); border-radius: 12px; display: flex; align-items: center; justify-content: center; }
    .section-icon svg { width: 20px; height: 20px; color: white; }
    .section-title { font-size: 24px; font-weight: 700; letter-spacing: -0.02em; }
    .highlights-grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 16px; }
    @media (max-width: 768px) { .highlights-grid { grid-template-columns: 1fr; } }
    .highlight-card { background: var(--bg-card); border: 1px solid var(--border); border-radius: 16px; padding: 24px; transition: all 0.3s ease; }
    .highlight-card:hover { background: var(--bg-card-hover); border-color: var(--accent-1); }
    .highlight-label { font-size: 12px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.05em; color: var(--accent-2); margin-bottom: 8px; }
    .highlight-value { font-size: 18px; font-weight: 700; color: var(--text-primary); word-break: break-word; }
    .two-col { display: grid; grid-template-columns: 1fr 1fr; gap: 24px; }
    @media (max-width: 900px) { .two-col { grid-template-columns: 1fr; } }
    .card { background: var(--bg-card); border: 1px solid var(--border); border-radius: 20px; padding: 28px; overflow: hidden; }
    @media (max-width: 500px) { .card { padding: 16px; border-radius: 14px; } }
    .card-title { font-size: 16px; font-weight: 700; margin-bottom: 20px; display: flex; align-items: center; gap: 8px; }
    .card-title .emoji { font-size: 20px; }
    .table-wrapper { overflow-x: auto; -webkit-overflow-scrolling: touch; margin: 0 -16px; padding: 0 16px 8px; }
    @media (max-width: 500px) { .table-wrapper { margin: 0 -16px; padding: 0 16px 8px; } }
    table { width: 100%; border-collapse: collapse; min-width: 320px; }
    th { text-align: left; font-size: 11px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.05em; color: var(--text-muted); padding: 0 12px 16px; border-bottom: 1px solid var(--border); white-space: nowrap; }
    th:last-child, td:last-child { text-align: right; }
    td { padding: 14px 12px; border-bottom: 1px solid var(--border); font-size: 14px; }
    @media (max-width: 500px) { td { padding: 10px 8px; font-size: 13px; } th { padding: 0 8px 12px; font-size: 10px; } }
    tr:last-child td { border-bottom: none; }
    tr:hover td { background: rgba(255,255,255,0.02); }
    .author-name, .repo-name { font-weight: 600; color: var(--text-primary); white-space: nowrap; }
    .num { font-family: 'SF Mono', 'Fira Code', monospace; font-size: 13px; text-align: right; white-space: nowrap; }
    @media (max-width: 500px) { .num { font-size: 12px; } }
    .green { color: var(--green); }
    .red { color: var(--red); }
    .bar-container { width: 100%; height: 8px; background: rgba(255,255,255,0.1); border-radius: 100px; overflow: hidden; }
    .bar-fill { height: 100%; background: var(--gradient-1); border-radius: 100px; transition: width 0.5s ease; }
    .scroll-wrapper { overflow-x: auto; -webkit-overflow-scrolling: touch; margin: 0 -16px; padding: 0 16px 8px; }
    .time-grid { display: grid; grid-template-columns: repeat(4, 1fr); gap: 8px; min-width: 300px; }
    .time-item { background: rgba(255,255,255,0.03); border-radius: 10px; padding: 12px 8px; text-align: center; white-space: nowrap; }
    .time-label { display: block; font-size: 11px; color: var(--text-muted); margin-bottom: 4px; }
    .time-value { font-size: 16px; font-weight: 700; color: var(--text-primary); }
    .weekday-grid { display: grid; grid-template-columns: repeat(7, 1fr); gap: 6px; min-width: 350px; }
    .weekday-item { background: rgba(255,255,255,0.03); border-radius: 10px; padding: 12px 4px; text-align: center; }
    .weekday-name { display: block; font-size: 11px; font-weight: 600; color: var(--text-muted); margin-bottom: 6px; }
    .weekday-value { font-size: 14px; font-weight: 700; color: var(--text-primary); }
    .footer { text-align: center; padding: 60px 0; color: var(--text-muted); font-size: 14px; }
    .footer a { color: var(--accent-2); text-decoration: none; }
    @keyframes fadeInUp { from { opacity: 0; transform: translateY(20px); } to { opacity: 1; transform: translateY(0); } }
    .stat-card, .highlight-card, .card { animation: fadeInUp 0.6s ease backwards; }
    .stat-card:nth-child(1) { animation-delay: 0.1s; }
    .stat-card:nth-child(2) { animation-delay: 0.2s; }
    .stat-card:nth-child(3) { animation-delay: 0.3s; }
    .stat-card:nth-child(4) { animation-delay: 0.4s; }
  </style>
</head>
<body>
  <section class="hero">
    <div class="container hero-content">
      <div class="hero-badge">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M9 19c-5 1.5-5-2.5-7-3m14 6v-3.87a3.37 3.37 0 0 0-.94-2.61c3.14-.35 6.44-1.54 6.44-7A5.44 5.44 0 0 0 20 4.77 5.07 5.07 0 0 0 19.91 1S18.73.65 16 2.48a13.38 13.38 0 0 0-7 0C6.27.65 5.09 1 5.09 1A5.07 5.07 0 0 0 5 4.77a5.44 5.44 0 0 0-1.5 3.78c0 5.42 3.3 6.61 6.44 7A3.37 3.37 0 0 0 9 18.13V22"/></svg>
        GitHub Wrapped
      </div>
      <h1>${since%%-*}</h1>
      <p class="hero-period">${since_fmt} → ${until_fmt}</p>
    </div>
  </section>
  <div class="container">
    <div class="stats-grid">
      <div class="stat-card highlight">
        <div class="stat-label">Total Commits</div>
        <div class="stat-value">$(fmt_num "$total_commits")</div>
      </div>
      <div class="stat-card">
        <div class="stat-label">Lines Added</div>
        <div class="stat-value" style="color: var(--green)">+$(fmt_num "$total_added")</div>
      </div>
      <div class="stat-card">
        <div class="stat-label">Lines Removed</div>
        <div class="stat-value" style="color: var(--red)">-$(fmt_num "$total_removed")</div>
      </div>
      <div class="stat-card">
        <div class="stat-label">Total Churn</div>
        <div class="stat-value">$(fmt_num "$total_churn")</div>
        <div class="stat-sub">Net: $(fmt_num "$total_net") lines</div>
      </div>
    </div>
    <section class="section">
      <div class="section-header">
        <div class="section-icon"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polygon points="12 2 15.09 8.26 22 9.27 17 14.14 18.18 21.02 12 17.77 5.82 21.02 7 14.14 2 9.27 8.91 8.26 12 2"/></svg></div>
        <h2 class="section-title">Highlights</h2>
      </div>
      <div class="highlights-grid">
        <div class="highlight-card"><div class="highlight-label">#1 Repository</div><div class="highlight-value">${most_commits_repo##*/}</div></div>
        <div class="highlight-card"><div class="highlight-label">Most Active Hour</div><div class="highlight-value">${most_active_hour}:00</div></div>
        <div class="highlight-card"><div class="highlight-label">Top Weekday</div><div class="highlight-value">${top_weekday}</div></div>
      </div>
    </section>
    <section class="section">
      <div class="section-header">
        <div class="section-icon"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M17 21v-2a4 4 0 0 0-4-4H5a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><path d="M23 21v-2a4 4 0 0 0-3-3.87"/><path d="M16 3.13a4 4 0 0 1 0 7.75"/></svg></div>
        <h2 class="section-title">Top Contributors</h2>
      </div>
      <div class="two-col">
        <div class="card">
          <div class="card-title"><span class="emoji">🏆</span> By Commits</div>
          <div class="table-wrapper"><table><thead><tr><th>Author</th><th>Commits</th></tr></thead><tbody>${authors_commits_rows}</tbody></table></div>
        </div>
        <div class="card">
          <div class="card-title"><span class="emoji">📊</span> By Churn</div>
          <div class="table-wrapper"><table><thead><tr><th>Author</th><th style="text-align:right">Added</th><th style="text-align:right">Removed</th><th style="text-align:right">Total</th></tr></thead><tbody>${authors_churn_rows}</tbody></table></div>
        </div>
      </div>
    </section>
    <section class="section">
      <div class="section-header">
        <div class="section-icon"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="10"/><polyline points="12 6 12 12 16 14"/></svg></div>
        <h2 class="section-title">Time Wrapped</h2>
      </div>
      <div class="two-col">
        <div class="card"><div class="card-title"><span class="emoji">🕐</span> Top Hours</div><div class="scroll-wrapper"><div class="time-grid">${top_hours_rows}</div></div></div>
        <div class="card"><div class="card-title"><span class="emoji">📅</span> Weekday Activity</div><div class="scroll-wrapper"><div class="weekday-grid">${weekdays_rows}</div></div></div>
      </div>
    </section>
    <section class="section">
      <div class="section-header">
        <div class="section-icon"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z"/></svg></div>
        <h2 class="section-title">Top Repositories</h2>
      </div>
      <div class="card">
        <div class="table-wrapper"><table><thead><tr><th>Repository</th><th style="text-align:right">Commits</th><th style="text-align:right">Added</th><th style="text-align:right">Removed</th><th style="text-align:left">Activity</th></tr></thead><tbody>${repos_rows}</tbody></table></div>
      </div>
    </section>
  </div>
  <footer class="footer"><p>Generated with <a href="https://github.com/bsramin/github_wrapped">GitHub Wrapped</a></p></footer>
</body>
</html>
HTML

  echo "  HTML generated"
}

#############################################
# Notion Markdown Generation Function
#############################################
generate_notion_md_from_json() {
  input_json="$1"
  out_md="$2"

  [ -f "$input_json" ] || { echo "ERROR: JSON not found: $input_json" >&2; return 1; }

  since="$(jq -r '.period.since // "—"' "$input_json")"
  until="$(jq -r '.period.until // "—"' "$input_json")"
  commits="$(jq -r '.totals.commits // 0' "$input_json")"
  add="$(jq -r '.totals.lines_added // 0' "$input_json")"
  del="$(jq -r '.totals.lines_removed // 0' "$input_json")"
  churn="$(jq -r '.totals.churn // ((.totals.lines_added // 0) + (.totals.lines_removed // 0))' "$input_json")"
  most_commits_repo="$(jq -r '.highlights.most_commits_repo // "—"' "$input_json")"
  most_churn_repo="$(jq -r '.highlights.most_churn_repo // "—"' "$input_json")"
  most_hour="$(jq -r '.highlights.most_active_hour // "—"' "$input_json")"
  most_day="$(jq -r '.highlights.most_active_day // "—"' "$input_json")"
  top_weekday="$(jq -r '.highlights.top_weekday // "—"' "$input_json")"

  {
    echo "# GitHub Wrapped"
    echo "**Period:** $since → $until"
    echo
    echo "## KPIs"
    echo "- **Total Commits:** $commits"
    echo "- **Lines Added:** $add"
    echo "- **Lines Removed:** $del"
    echo "- **Churn:** $churn"
    echo
    echo "## Highlights"
    echo "- **#1 Repo by commits:** \`$most_commits_repo\`"
    echo "- **#1 Repo by churn:** \`$most_churn_repo\`"
    echo "- **Most Active Hour:** \`$most_hour\`"
    echo "- **Most Active Day:** \`$most_day\`"
    echo "- **#1 Weekday:** \`$top_weekday\`"
    echo
    echo "## Top Authors by Commits"
    echo "| Author | Commits |"
    echo "| --- | ---: |"
    jq -r '.top_authors.by_commits // [] | .[:10] | .[] | "| \(.author) | \(.commits) |"' "$input_json"
    echo
    echo "## Top Authors by Churn (add+del)"
    echo "| Author | + Added | - Removed | Net | Churn |"
    echo "| --- | ---: | ---: | ---: | ---: |"
    jq -r '.top_authors.by_churn // [] | .[:10] | .[] | "| \(.author) | \(.lines_added) | \(.lines_removed) | \(.net) | \(.churn) |"' "$input_json"
    echo
    echo "## Time Wrapped"
    echo "### Top Hours"
    echo "| Hour | Commits |"
    echo "| --- | ---: |"
    jq -r '.time.top_hours // [] | .[:10] | .[] | "| \(.hour) | \(.commits) |"' "$input_json"
    echo
    echo "### Top Days"
    echo "| Date | Commits |"
    echo "| --- | ---: |"
    jq -r '.time.top_days // [] | .[:10] | .[] | "| \(.date) | \(.commits) |"' "$input_json"
    echo
    echo "### Weekdays"
    echo "| Day | Commits |"
    echo "| --- | ---: |"
    jq -r '.time.weekdays // [] | .[] | "| \(.weekday) | \(.commits) |"' "$input_json"
    echo
    echo "## Repositories (top 50 by commits)"
    echo "| Repo | Branch | Commits | + Added | - Removed | Net | Churn |"
    echo "| --- | --- | ---: | ---: | ---: | ---: | ---: |"
    jq -r '.repos // [] | sort_by(.commits) | reverse | .[:50] | .[] | "| \(.repo) | \(.branch) | \(.commits) | \(.lines_added) | \(.lines_removed) | \(.net) | \(.churn) |"' "$input_json"
  } > "$out_md"
}

#############################################
# Main processing loop
#############################################
process_single_repo() {
  full="$1"
  repo="${full##*/}"

  # Check if repo exists
  if [ ! -d "$repo/.git" ]; then
    echo "SKIP: $full (not cloned)"
    printf "%s,%s,%s,%s,0,0,0,0,0\n" "$full" "N/A" "$SINCE" "$UNTIL" >> "$OUT_CSV"
    return 0
  fi

  # Check for empty repo
  if ! git -C "$repo" rev-parse --verify HEAD >/dev/null 2>&1; then
    echo "SKIP: $full (empty repo)"
    printf "%s,%s,%s,%s,0,0,0,0,0\n" "$full" "N/A" "$SINCE" "$UNTIL" >> "$OUT_CSV"
    return 0
  fi

  branch_arg="--all"
  branch_name="ALL"

  if [ "$DEFAULT_BRANCH_ONLY" = "true" ]; then
    default_branch="$(get_default_branch "$full")"
    branch_arg="$default_branch"
    branch_name="$default_branch"
  fi

  echo "Processing $full ($branch_name) ..."

  # Commits
  if [ "$DEFAULT_BRANCH_ONLY" = "true" ]; then
    commits=$(cd "$repo" && git log "$branch_arg" --since="$SINCE" --until="$UNTIL" --oneline | wc -l | tr -d ' ')
  else
    commits=$(cd "$repo" && git log --all --since="$SINCE" --until="$UNTIL" --oneline | wc -l | tr -d ' ')
  fi

  # Lines
  if [ "$DEFAULT_BRANCH_ONLY" = "true" ]; then
    lines_result=$(cd "$repo" && git log "$branch_arg" --since="$SINCE" --until="$UNTIL" --pretty=tformat: --numstat \
      | awk '{ add+=$1; del+=$2 } END { printf "%d %d\n", add+0, del+0 }')
  else
    lines_result=$(cd "$repo" && git log --all --since="$SINCE" --until="$UNTIL" --pretty=tformat: --numstat \
      | awk '{ add+=$1; del+=$2 } END { printf "%d %d\n", add+0, del+0 }')
  fi
  added=$(echo "$lines_result" | awk '{print $1}')
  removed=$(echo "$lines_result" | awk '{print $2}')

  net=$((added - removed))
  churn=$((added + removed))

  echo "$commits $added $removed" >> "$TMP_REPO_ROWS.totals"

  # CSV
  printf "%s,%s,%s,%s,%d,%d,%d,%d,%d\n" "$full" "$branch_name" "$SINCE" "$UNTIL" "$commits" "$added" "$removed" "$net" "$churn" >> "$OUT_CSV"

  # Repo rankings
  printf "%s\t%s\t%d\t%d\t%d\t%d\t%d\n" "$full" "$branch_name" "$commits" "$added" "$removed" "$net" "$churn" >> "$TMP_REPO_ROWS"

  # Author raw data
  if [ "$DEFAULT_BRANCH_ONLY" = "true" ]; then
    (cd "$repo" && git log "$branch_arg" --since="$SINCE" --until="$UNTIL" --pretty='%aE|%aN') >> "$TMP_AUTH_RAW"
  else
    (cd "$repo" && git log --all --since="$SINCE" --until="$UNTIL" --pretty='%aE|%aN') >> "$TMP_AUTH_RAW"
  fi

  # Author lines
  if [ "$DEFAULT_BRANCH_ONLY" = "true" ]; then
    (cd "$repo" && git log "$branch_arg" --since="$SINCE" --until="$UNTIL" --pretty='--AUTHOR--%aE|%aN' --numstat) \
      | awk -F'|' '/^--AUTHOR--/ { email=substr($1,11); name=$2; author=email"|"name; next } NF>=1 && $1 !~ /^--/ { split($0, fields, "\t"); if (length(fields) >= 2) { add[author]+=fields[1]; del[author]+=fields[2] } } END { for (a in add) printf "%s\t%d\t%d\n", a, add[a], del[a] }' >> "$TMP_AUTH_LINES"
  else
    (cd "$repo" && git log --all --since="$SINCE" --until="$UNTIL" --pretty='--AUTHOR--%aE|%aN' --numstat) \
      | awk -F'|' '/^--AUTHOR--/ { email=substr($1,11); name=$2; author=email"|"name; next } NF>=1 && $1 !~ /^--/ { split($0, fields, "\t"); if (length(fields) >= 2) { add[author]+=fields[1]; del[author]+=fields[2] } } END { for (a in add) printf "%s\t%d\t%d\n", a, add[a], del[a] }' >> "$TMP_AUTH_LINES"
  fi

  # Time data
  if [ "$DEFAULT_BRANCH_ONLY" = "true" ]; then
    (cd "$repo" && git log "$branch_arg" --since="$SINCE" --until="$UNTIL" --pretty='%ad' --date=format:'%H') >> "$TMP_HOURS"
    (cd "$repo" && git log "$branch_arg" --since="$SINCE" --until="$UNTIL" --pretty='%ad' --date=format:'%Y-%m-%d') >> "$TMP_DAYS"
    (cd "$repo" && git log "$branch_arg" --since="$SINCE" --until="$UNTIL" --pretty='%ad' --date=format:'%u') >> "$TMP_WEEKDAYS"
  else
    (cd "$repo" && git log --all --since="$SINCE" --until="$UNTIL" --pretty='%ad' --date=format:'%H') >> "$TMP_HOURS"
    (cd "$repo" && git log --all --since="$SINCE" --until="$UNTIL" --pretty='%ad' --date=format:'%Y-%m-%d') >> "$TMP_DAYS"
    (cd "$repo" && git log --all --since="$SINCE" --until="$UNTIL" --pretty='%ad' --date=format:'%u') >> "$TMP_WEEKDAYS"
  fi

  printf "%-35s commits=%7d  +%10d  -%10d  churn=%10d\n" "$full" "$commits" "$added" "$removed" "$churn" >> "$OUT_SUMMARY"
}

# Main loop
: > "$TMP_REPO_ROWS.totals"

echo "$REPOS" | while IFS= read -r full; do
  [ -z "$full" ] && continue
  process_single_repo "$full"
done

# Calculate totals
totals_result=$(awk '{ c+=$1; a+=$2; r+=$3 } END { print c, a, r }' "$TMP_REPO_ROWS.totals")
total_commits=$(echo "$totals_result" | awk '{print $1}')
total_added=$(echo "$totals_result" | awk '{print $2}')
total_removed=$(echo "$totals_result" | awk '{print $3}')
rm -f "$TMP_REPO_ROWS.totals"

# Repo rankings
most_commits_repo=$(sort -t'	' -k3,3nr "$TMP_REPO_ROWS" | head -n 1 | awk -F'\t' '{print $1}')
most_churn_repo=$(sort -t'	' -k7,7nr "$TMP_REPO_ROWS" | head -n 1 | awk -F'\t' '{print $1}')

#############################################
# Author normalization
#############################################
TMP_AUTH_NORMALIZED="$(mktemp)"
TMP_EMAIL_MAPPING="$(mktemp)"

awk -F'|' -v alias_file="$TMP_ALIAS_FILE" '
BEGIN {
  if (alias_file != "") {
    while ((getline line < alias_file) > 0) {
      if (line ~ /^#/ || line !~ /\|/) continue
      split(line, parts, "|")
      canonical = parts[1]
      split(parts[2], aliases, ",")
      for (i in aliases) {
        gsub(/^[ \t]+|[ \t]+$/, "", aliases[i])
        alias_map[aliases[i]] = canonical
        alias_map[tolower(aliases[i])] = canonical
      }
    }
    close(alias_file)
  }
}
$1 != "" {
  email = tolower($1)
  name = $2
  email_commits[email]++
  if (!(email in email_name) || length(name) > length(email_name[email])) {
    email_name[email] = name
  }
  key = email SUBSEP name
  if (!(key in seen_combo)) {
    seen_combo[key] = 1
    if (email in email_all_names) {
      email_all_names[email] = email_all_names[email] "," name
    } else {
      email_all_names[email] = name
    }
  }
}
END {
  for (email in email_commits) {
    name = email_name[email]
    if (email in alias_map) {
      name = alias_map[email]
    } else if (email_name[email] in alias_map) {
      name = alias_map[email_name[email]]
    }
    printf "%s|%s|%d|%s\n", email, name, email_commits[email], email_all_names[email]
  }
}
' "$TMP_AUTH_RAW" > "$TMP_EMAIL_MAPPING"

awk -F'|' '{ name=$2; commits=$3; author_commits[name]+=commits } END { for (name in author_commits) printf "%d\t%s\n", author_commits[name], name }' "$TMP_EMAIL_MAPPING" > "$TMP_AUTH_NORMALIZED"

top_auth_commits_raw=$(sort -t'	' -k1,1nr "$TMP_AUTH_NORMALIZED" | head -n "$TOP_N" | awk -F'\t' '{printf "%7d %s\n", $1, $2}')

authors_commits_json=$(sort -t'	' -k1,1nr "$TMP_AUTH_NORMALIZED" | head -n "$TOP_N" | awk -F'\t' '{c=$1; a=$2; gsub(/"/,"\\\"",a); printf "{\"author\":\"%s\",\"commits\":%d}\n", a, c }' | jq -s '.')

# Author churn
TMP_AUTH_CHURN="$(mktemp)"

awk -F'\t' -v mapping_file="$TMP_EMAIL_MAPPING" -v alias_file="$TMP_ALIAS_FILE" '
BEGIN {
  while ((getline line < mapping_file) > 0) {
    split(line, parts, "|")
    email_to_name[parts[1]] = parts[2]
  }
  close(mapping_file)
  if (alias_file != "") {
    while ((getline line < alias_file) > 0) {
      if (line ~ /^#/ || line !~ /\|/) continue
      split(line, parts, "|")
      canonical = parts[1]
      split(parts[2], aliases, ",")
      for (i in aliases) {
        gsub(/^[ \t]+|[ \t]+$/, "", aliases[i])
        alias_map[aliases[i]] = canonical
        alias_map[tolower(aliases[i])] = canonical
      }
    }
    close(alias_file)
  }
}
{
  split($1, author_parts, "|")
  email = tolower(author_parts[1])
  orig_name = author_parts[2]
  add = $2 + 0
  del = $3 + 0
  if (email in email_to_name) { name = email_to_name[email] }
  else if (email in alias_map) { name = alias_map[email] }
  else if (orig_name in alias_map) { name = alias_map[orig_name] }
  else { name = orig_name }
  author_add[name] += add
  author_del[name] += del
}
END {
  for (name in author_add) {
    add = author_add[name]
    del = author_del[name]
    net = add - del
    churn = add + del
    printf "%s\t%d\t%d\t%d\t%d\n", name, add, del, net, churn
  }
}
' "$TMP_AUTH_LINES" > "$TMP_AUTH_CHURN"

top_auth_lines_table=$(sort -t'	' -k5,5nr "$TMP_AUTH_CHURN" | head -n "$TOP_N")

authors_lines_json=$(echo "$top_auth_lines_table" | awk -F'\t' '{ a=$1; add=$2; del=$3; net=$4; churn=$5; gsub(/"/,"\\\"",a); printf "{\"author\":\"%s\",\"lines_added\":%d,\"lines_removed\":%d,\"net\":%d,\"churn\":%d}\n", a, add, del, net, churn }' | jq -s '.')

rm -f "$TMP_AUTH_NORMALIZED" "$TMP_EMAIL_MAPPING" "$TMP_AUTH_CHURN"

#############################################
# Time analytics
#############################################
top_hours_table=$(sort "$TMP_HOURS" | sed '/^$/d' | uniq -c | sort -nr | head -n "$TOP_N")
top_hours_json=$(echo "$top_hours_table" | awk '{c=$1; h=$2; printf "{\"hour\":\"%s\",\"commits\":%d}\n", h, c }' | jq -s '.')
most_active_hour=$(echo "$top_hours_table" | head -n 1 | awk '{print $2}')

top_days_table=$(sort "$TMP_DAYS" | sed '/^$/d' | uniq -c | sort -nr | head -n "$TOP_DAYS_N")
top_days_json=$(echo "$top_days_table" | awk '{c=$1; d=$2; printf "{\"date\":\"%s\",\"commits\":%d}\n", d, c }' | jq -s '.')
most_active_day=$(echo "$top_days_table" | head -n 1 | awk '{print $2}')

weekday_name() {
  case "$1" in
    1) echo "Mon";; 2) echo "Tue";; 3) echo "Wed";; 4) echo "Thu";;
    5) echo "Fri";; 6) echo "Sat";; 7) echo "Sun";; *) echo "N/A";;
  esac
}

weekday_counts=$(sort "$TMP_WEEKDAYS" | sed '/^$/d' | uniq -c | sort -nr)
top_weekday_num=$(echo "$weekday_counts" | head -n 1 | awk '{print $2}')
top_weekday_name=$(weekday_name "$top_weekday_num")

weekday_json=$(echo "$weekday_counts" | awk '{num=$2; cnt=$1; printf "%d %d\n", num, cnt }' | while read -r num cnt; do
  name=$(weekday_name "$num")
  printf "{\"weekday\":\"%s\",\"weekday_num\":%d,\"commits\":%d}\n" "$name" "$num" "$cnt"
done | jq -s '.')

#############################################
# Summary
#############################################
echo "" >> "$OUT_SUMMARY"
echo "=== TOTALS ===" >> "$OUT_SUMMARY"
echo "Total commits:       $total_commits" >> "$OUT_SUMMARY"
echo "Lines added:         $total_added" >> "$OUT_SUMMARY"
echo "Lines removed:       $total_removed" >> "$OUT_SUMMARY"
echo "Net delta:           $(( total_added - total_removed ))" >> "$OUT_SUMMARY"
echo "Total churn:         $(( total_added + total_removed ))" >> "$OUT_SUMMARY"

echo "" >> "$OUT_SUMMARY"
echo "=== MOST ACTIVE REPOS ===" >> "$OUT_SUMMARY"
echo "#1 Repo by commits:  $most_commits_repo" >> "$OUT_SUMMARY"
echo "#1 Repo by churn:    $most_churn_repo" >> "$OUT_SUMMARY"

echo "" >> "$OUT_SUMMARY"
echo "=== TOP $TOP_N AUTHORS BY COMMITS ===" >> "$OUT_SUMMARY"
echo "$top_auth_commits_raw" >> "$OUT_SUMMARY"

echo "" >> "$OUT_SUMMARY"
echo "=== TOP $TOP_N AUTHORS BY CHURN ===" >> "$OUT_SUMMARY"
echo "$top_auth_lines_table" | awk -F'\t' '{ printf "%-25s +%10d  -%10d  net=%10d  churn=%10d\n", $1,$2,$3,$4,$5 }' >> "$OUT_SUMMARY"

echo "" >> "$OUT_SUMMARY"
echo "=== TIME WRAPPED ===" >> "$OUT_SUMMARY"
echo "Most active hour:    $most_active_hour" >> "$OUT_SUMMARY"
echo "Most active day:     $most_active_day" >> "$OUT_SUMMARY"
echo "#1 Weekday:          $top_weekday_name" >> "$OUT_SUMMARY"

#############################################
# JSON output
#############################################
repos_json=$(awk -F'\t' '{ repo=$1; branch=$2; commits=$3; add=$4; del=$5; net=$6; churn=$7; gsub(/"/,"\\\"",repo); gsub(/"/,"\\\"",branch); printf "{\"repo\":\"%s\",\"branch\":\"%s\",\"since\":\"%s\",\"until\":\"%s\",\"commits\":%d,\"lines_added\":%d,\"lines_removed\":%d,\"net\":%d,\"churn\":%d}\n", repo, branch, "'"$SINCE"'", "'"$UNTIL"'", commits, add, del, net, churn }' "$TMP_REPO_ROWS" | jq -s '.')

jq -n \
  --arg since "$SINCE" \
  --arg until "$UNTIL" \
  --argjson totals "{\"commits\":$total_commits,\"lines_added\":$total_added,\"lines_removed\":$total_removed,\"net\":$(( total_added-total_removed )),\"churn\":$(( total_added+total_removed ))}" \
  --arg mostCommitsRepo "$most_commits_repo" \
  --arg mostChurnRepo "$most_churn_repo" \
  --arg mostActiveHour "$most_active_hour" \
  --arg mostActiveDay "$most_active_day" \
  --arg topWeekday "$top_weekday_name" \
  --argjson repos "$repos_json" \
  --argjson topAuthorsCommits "$authors_commits_json" \
  --argjson topAuthorsLines "$authors_lines_json" \
  --argjson topHours "$top_hours_json" \
  --argjson topDays "$top_days_json" \
  --argjson weekdays "$weekday_json" \
  '{
    period: { since: $since, until: $until },
    totals: $totals,
    highlights: {
      most_commits_repo: $mostCommitsRepo,
      most_churn_repo: $mostChurnRepo,
      most_active_hour: $mostActiveHour,
      most_active_day: $mostActiveDay,
      top_weekday: $topWeekday
    },
    repos: $repos,
    top_authors: {
      by_commits: $topAuthorsCommits,
      by_churn: $topAuthorsLines
    },
    time: {
      top_hours: $topHours,
      top_days: $topDays,
      weekdays: $weekdays
    }
  }' > "$OUT_JSON"

#############################################
# Generate outputs
#############################################
if [ "$GENERATE_HTML" = "true" ]; then
  echo "Generating HTML: $OUT_HTML"
  generate_html_from_json "$OUT_JSON" "$OUT_HTML"
fi

if [ "$GENERATE_NOTION_MD" = "true" ]; then
  echo "Generating Notion Markdown: $OUT_NOTION_MD"
  generate_notion_md_from_json "$OUT_JSON" "$OUT_NOTION_MD"
fi

echo ""
echo "========================================"
echo "  WRAPPED COMPLETE"
echo "========================================"
echo ""
echo "Output files:"
echo " - $WORKDIR/$OUT_CSV"
echo " - $WORKDIR/$OUT_SUMMARY"
echo " - $WORKDIR/$OUT_JSON"
[ "$GENERATE_HTML" = "true" ] && echo " - $WORKDIR/$OUT_HTML"
[ "$GENERATE_NOTION_MD" = "true" ] && echo " - $WORKDIR/$OUT_NOTION_MD"
echo ""
