#!/bin/bash
# Oracle Always Free A1 instance resize retry script (macOS)
# - Retries growing the existing instance to 4 OCPU / 24GB until capacity frees up
# - Oracle checks capacity before rebooting: on "Out of host capacity" the instance keeps running as it was
# - Safety net: if the instance is ever found STOPPED, it is set back to 2 OCPU / 12GB and started
# - Stops on success, on an unexpected error, or when the instance is already 4 OCPU or more
# - Keeps the Mac awake while running (caffeinate)
# Usage: nohup ./resize-retry.sh >/dev/null 2>&1 &   (log: ~/.oci/a1-free/resize-retry.log)
# Needs: OCI CLI, jq (built into macOS), ~/.oci/config

set -u

CONFIG_FILE="$HOME/.oci/config"
NAME="${A1_NAME:-a1-free}"
WORK_DIR="$HOME/.oci/$NAME"
LOG_FILE="$WORK_DIR/resize-retry.log"
TARGET_OCPUS=4
CFG_TARGET='{"ocpus":4,"memoryInGBs":24}'
CFG_FALLBACK='{"ocpus":2,"memoryInGBs":12}'
BASE_DELAY=120      # seconds between attempts
JITTER=30           # + random 0..30 seconds
MAX_BACKOFF=600     # cap for 429 backoff
SETTLE_MAX=900      # seconds to wait for the instance to come back after an accepted resize

mkdir -p "$WORK_DIR"

log() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S')  $*"
    echo "$line"
    echo "$line" >> "$LOG_FILE"
}

die() { log "ERROR: $*"; touch "$WORK_DIR/RESIZE_FAILED"; notify "크기 변경 스크립트가 오류로 멈춤 (로그 확인)"; exit 1; }

notify() {
    osascript -e "display notification \"$1\" with title \"Oracle A1\" sound name \"Glass\"" >/dev/null 2>&1
}

# ---------- find oci ----------
OCI="${OCI_BIN:-}"
if [ -z "$OCI" ]; then
    for c in "$(command -v oci 2>/dev/null)" "$HOME/bin/oci" "$HOME/lib/oracle-cli/bin/oci" \
             /opt/homebrew/bin/oci /usr/local/bin/oci; do
        if [ -n "$c" ] && [ -x "$c" ]; then OCI="$c"; break; fi
    done
fi

# ---------- preflight ----------
[ -n "$OCI" ] && [ -x "$OCI" ] || die "oci CLI not found (install it, or set OCI_BIN=/path/to/oci)"
command -v jq >/dev/null        || die "jq not found"
[ -f "$CONFIG_FILE" ]           || die "OCI config not found: $CONFIG_FILE"

TENANCY="$(grep -E '^[[:space:]]*tenancy[[:space:]]*=' "$CONFIG_FILE" | head -1 | cut -d= -f2- | tr -d '[:space:]')"
[ -n "$TENANCY" ] || die "tenancy= not found in $CONFIG_FILE"
C="$TENANCY"

# Run oci once (--no-retry: this loop owns retries and pacing).
# Sets JSON (stdout only), OUT (stdout+stderr, for messages and error matching) and CODE.
ERR_FILE="$WORK_DIR/.oci-stderr-resize"
oci_run() {
    JSON="$("$OCI" --no-retry "$@" 2>"$ERR_FILE")"
    CODE=$?
    OUT="$JSON
$(cat "$ERR_FILE")"
}

# Read the instance into STATE / OCPUS / MEM. Returns 1 on a transient read failure.
read_instance() {
    oci_run compute instance get --instance-id "$INST_ID" --output json
    [ "$CODE" -eq 0 ] || return 1
    STATE="$(printf '%s' "$JSON" | jq -r '.data."lifecycle-state"')"
    OCPUS="$(printf '%s' "$JSON" | jq -r '.data."shape-config".ocpus | floor')"
    MEM="$(printf '%s' "$JSON" | jq -r '.data."shape-config"."memory-in-gbs" | floor')"
}

is_transient() {
    printf '%s' "$OUT" | grep -qiE 'capacity|"status":[[:space:]]*(429|500|502|503|504)|TooManyRequests|timed out|timeout|Connection'
}

# Keep the Mac from sleeping while this script runs
nohup caffeinate -i -w $$ >/dev/null 2>&1 &

log "=== start (pid $$) ==="

oci_run compute instance list --compartment-id "$C" --display-name "$NAME" --output json
[ "$CODE" -eq 0 ] || die "instance list failed:
$OUT"
INST_ID="$(printf '%s' "$JSON" | jq -r '[.data[]? | select(."lifecycle-state" != "TERMINATED" and ."lifecycle-state" != "TERMINATING")][0].id // empty')"
[ -n "$INST_ID" ] || die "no live instance named '$NAME'"
log "instance: $INST_ID"

rm -f "$WORK_DIR/RESIZE_SUCCESS" "$WORK_DIR/RESIZE_FAILED"

ATTEMPT=0
BACKOFF=$BASE_DELAY

while true; do
    if ! read_instance; then
        log "could not read instance, will retry"
        sleep $((BASE_DELAY + RANDOM % (JITTER + 1)))
        continue
    fi

    if [ "$OCPUS" -ge "$TARGET_OCPUS" ] && [ "$STATE" = RUNNING ]; then
        log "instance is RUNNING at ${OCPUS} OCPU / ${MEM}GB. done."
        touch "$WORK_DIR/RESIZE_SUCCESS"
        notify "서버가 ${OCPUS} OCPU / ${MEM}GB로 커졌어요"
        break
    fi

    # Safety net: never leave the server stopped
    if [ "$STATE" = STOPPED ]; then
        log "instance is STOPPED (${OCPUS}/${MEM}). restoring 2/12 and starting it."
        notify "서버가 꺼져 있어서 2/12로 되돌려 다시 켜는 중"
        oci_run compute instance update --instance-id "$INST_ID" --shape-config "$CFG_FALLBACK" --force --output json
        [ "$CODE" -eq 0 ] || log "set 2/12 failed: $(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-300)"
        oci_run compute instance action --instance-id "$INST_ID" --action START --output json
        [ "$CODE" -eq 0 ] || log "start failed, will retry: $(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-300)"
        sleep 60
        continue
    fi

    if [ "$STATE" != RUNNING ]; then
        log "instance is $STATE, waiting"
        sleep 30
        continue
    fi

    ATTEMPT=$((ATTEMPT + 1))
    oci_run --read-timeout 300 compute instance update --instance-id "$INST_ID" \
        --shape-config "$CFG_TARGET" --force --output json

    if [ "$CODE" -eq 0 ]; then
        log "#$ATTEMPT resize to 4/24 accepted, waiting for the instance to come back"
        WAITED=0
        while [ "$WAITED" -lt "$SETTLE_MAX" ]; do
            sleep 20; WAITED=$((WAITED + 20))
            read_instance || continue
            [ "$STATE" = RUNNING ] && [ "$OCPUS" -ge "$TARGET_OCPUS" ] && break
            [ "$STATE" = STOPPED ] && break
        done
        log "after resize: $STATE ${OCPUS} OCPU / ${MEM}GB"
        continue   # top of loop reports success or runs the safety net
    fi

    if is_transient; then
        if printf '%s' "$OUT" | grep -qE '"status":[[:space:]]*429|TooManyRequests'; then
            BACKOFF=$((BACKOFF * 2)); [ "$BACKOFF" -gt "$MAX_BACKOFF" ] && BACKOFF=$MAX_BACKOFF
            log "#$ATTEMPT 429 TooManyRequests, backoff ${BACKOFF}s"
        else
            BACKOFF=$BASE_DELAY
            log "#$ATTEMPT out of capacity (still running at ${OCPUS}/${MEM})"
        fi
    else
        die "#$ATTEMPT UNEXPECTED ERROR, stopping:
$OUT"
    fi

    sleep $((BACKOFF + RANDOM % (JITTER + 1)))
done

log "=== done ==="
