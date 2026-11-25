#!/bin/zsh
# On-call Critical poller. Run by launchd every 15 min (ai.drivetrain.oncall-critical).
# New Critical ticket assigned to me → dialog (Start / Later / Skip) → Start opens a named
# Claude session in Ghostty. Nothing starts without a click.
#   poll.zsh            normal run
#   poll.zsh --list     print what Linear returns and which IDs are new; no dialog
#   poll.zsh --dry-run  real Linear list, every ticket treated as new; dialogs shown,
#                       Ghostty command printed, nothing opened or recorded
# Off: launchctl bootout gui/$(id -u)/ai.drivetrain.oncall-critical && rm ~/Library/LaunchAgents/ai.drivetrain.oncall-critical.plist

emulate -L zsh
setopt pipefail
DIR=$HOME/drivetrain/oncall-critical
LOG=$DIR/poll.log
ASKED=$DIR/asked.tsv          # ID<TAB>start|skip<TAB>UTC
PROCESSED=$DIR/processed.tsv  # written by the /oncall-critical skill
LOCK=$DIR/.poll.lock
MODE=${1:-run}
export PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:$HOME/.local/bin

log() { print -r -- "$(date -u +%FT%TZ) $*" >> $LOG; }
trim_log() { [[ -f $LOG ]] && tail -n 500 $LOG > $LOG.tmp && mv $LOG.tmp $LOG; }

# Answer: start | later | skip. Gives up after 10 min → later.
# Native macOS alert: $1 = bold heading, $2 = detail text.
ask() {
  /usr/bin/osascript - "$1" "$2" <<'EOF' 2>/dev/null
on run argv
  set r to display alert (item 1 of argv) message (item 2 of argv) as critical buttons {"Skip", "Later", "Start"} default button "Start" cancel button "Later" giving up after 600
  if gave up of r then return "later"
  if button returned of r is "Start" then return "start"
  return "skip"
end run
EOF
  [[ $? -ne 0 ]] && print later   # Cancel (Later button) exits non-zero
}

ghostty_cmd() { print -r -- "claude -n $1 '/oncall-critical $1'"; }

# New tab in the running Ghostty's window with the most tabs (new window if none), via
# AppleScript. `open -na` started a 2nd instance that restored saved windows as blank
# duplicates. The command is typed into your normal shell.
open_ghostty() {
  /usr/bin/osascript - $HOME/drivetrain/tesseract "$1" <<'OSA'
on run argv
  tell application "Ghostty"
    set cfg to new surface configuration
    set initial working directory of cfg to item 1 of argv
    set initial input of cfg to (item 2 of argv) & linefeed
    set best to missing value
    set most to 0
    repeat with w in windows
      set n to count of tabs of w
      if n > most then
        set most to n
        set best to contents of w
      end if
    end repeat
    if best is missing value then
      new window with configuration cfg
    else
      new tab in best with configuration cfg
      activate window best
    end if
    activate
  end tell
end run
OSA
}

# From the SwiftBar menu: start or resume one ticket's session. Start also counts as answered.
case $MODE in
  --start)  [[ $2 =~ '^[A-Z]+-[0-9]+$' ]] || exit 1
            grep -q "^$2"$'\t' $ASKED 2>/dev/null || print -r -- "$2\tstart\t$(date -u +%FT%TZ)" >> $ASKED
            open_ghostty "$(ghostty_cmd $2)"; exit ;;
  --resume) [[ $2 =~ '^[A-Z]+-[0-9]+$' ]] || exit 1
            open_ghostty "claude --resume $2"; exit ;;
  --open)   [[ $2 =~ '^[A-Z]+-[0-9]+$' ]] || exit 1   # resume if started before, else start
            if grep -q "^$2"$'\t'start $ASKED 2>/dev/null; then exec $0 --resume $2; else exec $0 --start $2; fi ;;
esac

if [[ $MODE == --dry-run ]]; then PROCESSED=/dev/null ASKED=/dev/null LOG=/dev/null; fi

mkdir $LOCK 2>/dev/null || { log "skip: previous run still going"; exit 0; }
trap 'rmdir $LOCK' EXIT

source $HOME/.dtsecrets 2>/dev/null
[[ -z $LINEAR_API_KEY ]] && { log "error: LINEAR_API_KEY not set (~/.dtsecrets)"; exit 1; }

# Same filter as the skill: assigned to me, last 7 days, label Critical (Engineering) / critical (Product).
query='{"query":"{ issues(first: 50, filter: { assignee: { isMe: { eq: true } }, createdAt: { gt: \"-P7D\" }, labels: { name: { eqIgnoreCase: \"critical\" } }, team: { name: { in: [\"Engineering\", \"Product\"] } } }) { nodes { identifier title } } }"}'
resp=$(curl -sS --max-time 30 https://api.linear.app/graphql -H "Content-Type: application/json" -H "Authorization: $LINEAR_API_KEY" -d $query) \
  || { log "error: Linear request failed"; exit 1; }
rows=$(print -r -- $resp | jq -r '.data.issues.nodes[] | "\(.identifier)\t\(.title)"') \
  || { log "error: bad Linear response: ${resp[1,200]}"; exit 1; }

new=()
for line in ${(f)rows}; do
  id=${line%%$'\t'*}
  [[ $id =~ '^[A-Z]+-[0-9]+$' ]] || continue
  grep -q "^$id"$'\t' $PROCESSED $ASKED 2>/dev/null && continue
  new+=$line
done
log "checked: $(print -r -- $rows | grep -c .) critical, ${#new} new"

if [[ $MODE == --list ]]; then
  print -r -- "all:"; print -r -- $rows; print -r -- "new:"; print -rl -- $new; exit 0
fi

for line in $new; do
  id=${line%%$'\t'*}; title=${line#*$'\t'}
  ans=$(ask "Critical: $id" "$title

Start a Claude session for it?")
  log "$id: $ans"
  if [[ $MODE == --dry-run ]]; then
    print -r -- "$id: $ans"
    [[ $ans == start ]] && print -r -- "  would type in a new Ghostty window: $(ghostty_cmd $id)"
    continue
  fi
  case $ans in
    start) print -r -- "$id\tstart\t$(date -u +%FT%TZ)" >> $ASKED
           open_ghostty "$(ghostty_cmd $id)" || log "$id: Ghostty open failed" ;;
    skip)  print -r -- "$id\tskip\t$(date -u +%FT%TZ)" >> $ASKED ;;
    *)     ;;  # later: ask again next run
  esac
done
trim_log
