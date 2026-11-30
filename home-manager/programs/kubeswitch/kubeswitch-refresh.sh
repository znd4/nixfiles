# Nix prepends SWITCHER, DEFAULT_MANIFEST and DEFAULT_TMUX_NOTIFY.
usage() {
  cat <<'EOF'
Usage: kubeswitch-refresh [--status | --help]

With no argument, refresh the kubeswitch search index of each cloud store, one store at a time.
The script moves the index of a store into the kubeswitch state directory only when the refresh
has no errors and no warnings.
--status  show, for each store, the age of the last successful refresh and the last result.

Environment variables (for tests):
  KUBESWITCH_REFRESH_MANIFEST   store list (JSON); default: the list that Home Manager built
  KUBESWITCH_REFRESH_LIVE_DIR   kubeswitch state directory; default: ~/.kube/switch-state
  KUBESWITCH_REFRESH_STATE_DIR  marker files, staging directory and lock; default: ~/.local/state/kubeswitch-refresh
  KUBESWITCH_REFRESH_LOG        if set, trim this log file when it is larger than 1 MiB
  KUBESWITCH_REFRESH_TMUX       1: send a tmux message about stores past their warning limit; 0: do not
  KUBESWITCH_REFRESH_TMUX_SOCKET  tmux socket name (tmux -L); default: the default socket
EOF
}

MANIFEST="${KUBESWITCH_REFRESH_MANIFEST:-$DEFAULT_MANIFEST}"
LIVE_DIR="${KUBESWITCH_REFRESH_LIVE_DIR:-$HOME/.kube/switch-state}"
STATE_DIR="${KUBESWITCH_REFRESH_STATE_DIR:-$HOME/.local/state/kubeswitch-refresh}"
TMUX_NOTIFY="${KUBESWITCH_REFRESH_TMUX:-$DEFAULT_TMUX_NOTIFY}"
LOG_FILE="${KUBESWITCH_REFRESH_LOG:-}"

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

# Prints the epoch of the last success: the newer of the index state file and the .ok marker.
last_success() {
  local id=$1 t a=0 b=0
  t=$(stat -c %Y "$LIVE_DIR/switch.$id.index.state" 2>/dev/null) && a=$t
  t=$(stat -c %Y "$STATE_DIR/$id.ok" 2>/dev/null) && b=$t
  if [ "$a" -gt "$b" ]; then echo "$a"; else echo "$b"; fi
}

age_text() {
  local last=$1
  if [ "$last" -eq 0 ]; then echo "never"; else echo "$(( ($(date +%s) - last) / 3600 ))h"; fi
}

stores() { jq -r '.stores[] | [.id, .kind, .config, (.warnAfterHours | tostring)] | @tsv' "$MANIFEST"; }

status() {
  local id kind config warn last
  printf '%-45s %-10s %-8s %s\n' STORE KIND AGE "LAST RESULT"
  while IFS=$'\t' read -r id kind config warn; do
    last=$(last_success "$id")
    printf '%-45s %-10s %-8s %s\n' "$id" "$kind" "$(age_text "$last")" \
      "$(cat "$STATE_DIR/$id.last" 2>/dev/null || echo "no attempt")"
  done < <(stores)
}

case "${1:-}" in
  -h | --help) usage; exit 0 ;;
  --status) status; exit 0 ;;
  "") ;;
  *) usage >&2; exit 2 ;;
esac

mkdir -p "$STATE_DIR" "$LIVE_DIR"

if [ -n "$LOG_FILE" ] && [ -f "$LOG_FILE" ] && [ "$(stat -c %s "$LOG_FILE")" -gt 1048576 ]; then
  tail -c 262144 "$LOG_FILE" >"$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
fi

# Only one run at a time. The script removes a lock that is older than 15 minutes
# or that belongs to a process that stopped.
LOCK_DIR="$STATE_DIR/lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  holder=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
  lock_age=$(( $(date +%s) - $(stat -c %Y "$LOCK_DIR" 2>/dev/null || date +%s) ))
  if { [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; } || [ "$lock_age" -gt 900 ]; then
    log "removing an abandoned lock (pid ${holder:-unknown}, ${lock_age}s old)"
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null || { log "another run holds $LOCK_DIR; this run stops"; exit 0; }
  else
    log "another run holds $LOCK_DIR; this run stops"
    exit 0
  fi
fi
trap 'rm -rf "$LOCK_DIR"' EXIT
echo $$ >"$LOCK_DIR/pid"

# Without valid Google application default credentials (ADC), the GKE store
# runs `gcloud auth application-default login`, which opens a browser.
adc_file="${GOOGLE_APPLICATION_CREDENTIALS:-${CLOUDSDK_CONFIG:-$HOME/.config/gcloud}/application_default_credentials.json}"
adc_ok=0
if jq -e '.type' "$adc_file" >/dev/null 2>&1; then adc_ok=1; fi

record_fail() {
  local id=$1 msg=$2
  printf '%s fail %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$msg" >"$STATE_DIR/$id.last"
  log "$id: FAIL: $msg"
}

ok_count=0
fail_count=0
while IFS=$'\t' read -r id kind config warn; do
  if [ "$kind" = gke ] && [ "$adc_ok" -ne 1 ]; then
    record_fail "$id" "skipped: no valid Google application default credentials at $adc_file. Run: gcloud auth application-default login"
    fail_count=$((fail_count + 1))
    continue
  fi

  stage="$STATE_DIR/stage/$id"
  rm -rf "$stage"
  mkdir -p "$stage"
  rc=0
  env -u KUBECONFIG timeout 90 "$SWITCHER" list-contexts --no-index \
    --config-path "$config" --state-directory "$stage" --kubeconfig-path /dev/null \
    >/dev/null 2>"$stage/stderr" </dev/null || rc=$?
  problem=$(grep -m1 -E 'level=(warning|error|fatal)' "$stage/stderr" | sed -E 's/.*msg="?//; s/"$//; s/\\"/"/g' | cut -c1-300 || true)

  if [ "$rc" -ne 0 ] || [ -n "$problem" ]; then
    if [ -z "$problem" ]; then
      problem="switcher exited with code $rc"
      if [ "$rc" -eq 124 ]; then problem="$problem (time limit of 90 seconds)"; fi
    fi
    record_fail "$id" "$problem"
    fail_count=$((fail_count + 1))
    continue
  fi

  if [ -f "$stage/switch.$id.index.state" ] && [ -f "$stage/switch.$id.index" ]; then
    mv -f "$stage/switch.$id.index" "$LIVE_DIR/switch.$id.index"
    mv -f "$stage/switch.$id.index.state" "$LIVE_DIR/switch.$id.index.state"
  fi
  touch "$STATE_DIR/$id.ok"
  printf '%s ok\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$STATE_DIR/$id.last"
  ok_count=$((ok_count + 1))
  rm -rf "$stage"
done < <(stores)
log "done: $ok_count stores refreshed, $fail_count failed"

# Stores past their warning limit, grouped by kind: "<kind> <count> <limit>".
now=$(date +%s)
stale=$(while IFS=$'\t' read -r id kind config warn; do
  last=$(last_success "$id")
  if [ $(( now - last )) -gt $(( warn * 3600 )) ]; then printf '%s %s\n' "$kind" "$warn"; fi
done < <(stores) | sort | uniq -c | awk '{print $2, $1, $3}')

# tmux shows one message at a time, so the job sends one message for all kinds.
notify=""
notified_kinds=()
for kind in $(jq -r '[.stores[].kind] | unique | .[]' "$MANIFEST"); do
  marker="$STATE_DIR/tmux-notified.$kind"
  line=$(printf '%s\n' "$stale" | awk -v k="$kind" '$1 == k')
  if [ -z "$line" ]; then
    rm -f "$marker"
    continue
  fi
  read -r _ count limit <<<"$line"
  hint=$(jq -r --arg k "$kind" '.hints[$k] // ""' "$MANIFEST")
  msg="kubeswitch: $count $kind stores have no successful refresh in the last ${limit}h.${hint:+ Fix: $hint.} Details: kubeswitch-refresh --status"
  log "$msg"
  if [ -f "$marker" ] && [ $(( now - $(stat -c %Y "$marker") )) -lt 86400 ]; then continue; fi
  notify="${notify:+$notify | }$msg"
  notified_kinds+=("$kind")
done

if [ "$TMUX_NOTIFY" = 1 ] && [ -n "$notify" ]; then
  tmux_cmd=(tmux)
  [ -z "${KUBESWITCH_REFRESH_TMUX_SOCKET:-}" ] || tmux_cmd+=(-L "$KUBESWITCH_REFRESH_TMUX_SOCKET")
  clients=$("${tmux_cmd[@]}" list-clients -F '#{client_name}' 2>/dev/null || true)
  if [ -n "$clients" ]; then
    while IFS= read -r client; do
      "${tmux_cmd[@]}" display-message -d 15000 -c "$client" "$notify" 2>/dev/null || true
    done <<<"$clients"
    for kind in "${notified_kinds[@]}"; do touch "$STATE_DIR/tmux-notified.$kind"; done
  fi
fi
