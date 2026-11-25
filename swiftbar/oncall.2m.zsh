#!/bin/zsh
# <swiftbar.title>On-call Critical</swiftbar.title>
# <swiftbar.hideRunInTerminal>true</swiftbar.hideRunInTerminal>
# <swiftbar.hideLastUpdated>false</swiftbar.hideLastUpdated>
# SwiftBar plugin: open Critical tickets (Engineering + Product), refreshed every 2 min.
# Menu actions call ../poll.zsh --start / --resume, which open a Ghostty tab.

export PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:$HOME/.local/bin
POLL=$HOME/drivetrain/oncall-critical/poll.zsh
source $HOME/.dtsecrets 2>/dev/null

fail() { print "⚠︎ ? | color=gray"; print -- "---"; print -r -- "$1"; print "Refresh | refresh=true"; exit 0; }
[[ -z $LINEAR_API_KEY ]] && fail "LINEAR_API_KEY not set (~/.dtsecrets)"

DAYS=14   # only tickets created in the last DAYS days
# Open Critical tickets created in the last DAYS days, plus ones completed in the last 7 days.
base='assignee: { isMe: { eq: true } }, labels: { name: { eqIgnoreCase: \"critical\" } }, team: { name: { in: [\"Engineering\", \"Product\"] } }'
fields='nodes { identifier title url createdAt completedAt state { name type } assignee { displayName } labels { nodes { name } } }'
# Two lists in one request: Linear ignored an `or:` filter and returned everything (capped at 100).
query='{"query":"{ viewer { displayName } open: issues(first: 100, filter: { '$base', state: { type: { nin: [\"completed\", \"canceled\"] } }, createdAt: { gt: \"-P'$DAYS'D\" } }) { '$fields' } done: issues(first: 100, filter: { '$base', completedAt: { gt: \"-P7D\" } }) { '$fields' } }"}'
resp=$(curl -sS --max-time 20 https://api.linear.app/graphql -H "Content-Type: application/json" \
  -H "Authorization: $LINEAR_API_KEY" -d $query) || fail "Linear request failed"

# Tickets whose Claude session was started (from the alert or this menu) → "Resume".
started=$(awk -F'\t' '$2 == "start" {print $1}' ${POLL:h}/asked.tsv 2>/dev/null | jq -R . | jq -sc .)
print -r -- $resp | jq -r --arg poll $POLL --arg days $DAYS --argjson started ${started:-[]} '
  def days($f): (now - (.[$f] | sub("\\.[0-9]+Z$"; "Z") | fromdate)) / 86400 | floor;
  def ago($f): days($f) | if . < 1 then "today" else "\(.)d ago" end;
  def clean: gsub("[|\n]"; " ");
  def cut($n): if length > $n then .[0:$n-1] + "…" else . end;
  # "T680 – Board ARR …" → tenant "T680", short "Board ARR …"
  def tenant: (.title | capture("^\\s*T?\\s*:?\\s*(?<t>[0-9]{3,4})\\b") | "T\(.t)") // "";
  def short: .title | sub("^\\s*T?\\s*:?\\s*[0-9]{3,4}\\b\\s*[-–:]?\\s*"; "") | clean;
  # Colored emoji dots: SwiftBar draws SF Symbols in menus as plain white, ignoring colors.
  def icon: {new: "🔴", progress: "🟠", waiting: "⏳", done: "✅"}[.group];
  def q: gsub("\""; "'"'"'");   # SwiftBar param values are double-quoted
  def lbl: "\(tenant | if . == "" then "" else . + "  " end)\(short | cut(48))";
  def tip: "\(.title | clean | q) — \(.identifier) · \(.state.name) · created \(ago("createdAt"))\(if .bot then " · bot commented" else "" end)";
  # Hover or click shows the submenu (details + local actions); clicking the row itself opens Linear.
  def started: (.identifier) as $id | $started | index($id) != null;
  def row:
    "\(icon)  \(lbl) | href=\(.url) tooltip=\"\(tip)\"",
    "--\(.identifier) · \(.state.name) · created \(ago("createdAt"))\(if .bot then " · bot commented" else "" end) | size=12 color=#8E8E93",
    "-----",
    "--▶️  \(if started then "Resume" else "Start" end) Claude session | bash=\($poll) param1=--open param2=\(.identifier) terminal=false",
    "--🔗  Open in Linear | href=\(.url)";
  def group($items): if ($items | length) > 0 then "---", ($items[] | row) else empty end;

  if .errors then "? | sfimage=exclamationmark.triangle", "---", "Linear error: \(.errors[0].message | clean)" else
  [ (.data.open.nodes + .data.done.nodes)[]
    | .bot = ([.labels.nodes[].name] | index("tess-oncall-bot") != null)
    | select(.state.type != "canceled" and (.state.name | test("Duplicate|Parked|Backlog|Future") | not))
    | select(if .state.type == "completed" then days("completedAt") <= 7 else days("createdAt") <= ($days | tonumber) end)
    | .group = ( if .state.type == "completed" then "done"
                 elif (.state.name | test("Verification|Handover|Handed Over")) then "waiting"
                 elif .state.type == "started" then "progress"
                 else "new" end ) ] as $all
  | [ $all[] | select(.group == "new") ] as $new
  | [ $all[] | select(.group == "progress") ] as $prog
  | [ $all[] | select(.group == "waiting") ] as $wait
  | [ $all[] | select(.group == "done") ] as $done
  | "\($new | length) new · \($prog | length) in progress · \($wait | length) waiting · \($done | length) done this week" as $sum
  # Menu bar: red ! + new count when something is untaken, else a quiet shield + active count.
  | ( if ($new | length) > 0
      then "\($new | length) | sfimage=exclamationmark.triangle.fill tooltip=\"\($sum)\""
      else "\($prog | length) | sfimage=checkmark.shield tooltip=\"\($sum)\"" end ),
    "---",
    "\($sum) | size=11 color=#8E8E93",
    group($new), group($prog), group($wait),
    (if ($done | length) > 0 then "---", "✅  Done this week (\($done | length))",
       ($done[] | "--\(lbl) | href=\(.url) tooltip=\"\(tip)\"") else empty end),
    "---",
    "Refresh | refresh=true size=12"
  end' 2>/dev/null || fail "Could not read Linear response"
