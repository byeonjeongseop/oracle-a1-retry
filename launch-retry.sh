#!/bin/bash
# Oracle Always Free A1 instance launch retry script (macOS)
# - Creates the network (VCN, internet gateway, public subnet) once if missing
# - Retries "oci compute instance launch" until capacity frees up
# - Stops on success, on an existing instance, or on any error that is not a capacity error
# - Keeps the Mac awake while running (caffeinate)
# Usage: ./launch-retry.sh        (Ctrl+C to stop; log: ~/.oci/a1-free/launch-retry.log)
# Needs: OCI CLI, jq (built into macOS), ~/.oci/config, $SSH_PUB_KEY (default ~/.ssh/id_ed25519.pub)

set -u

CONFIG_FILE="$HOME/.oci/config"
NAME="${A1_NAME:-a1-free}"
WORK_DIR="$HOME/.oci/$NAME"
LOG_FILE="$WORK_DIR/launch-retry.log"
SSH_PUB_KEY="${SSH_PUB_KEY:-$HOME/.ssh/id_ed25519.pub}"
SHAPE='VM.Standard.A1.Flex'
BOOT_GB=50
BASE_DELAY=90       # seconds between attempts
JITTER=30           # + random 0..30 seconds
MAX_BACKOFF=600     # cap for 429 backoff
BIG_ONLY_HOURS=2    # first N hours: only 4/24, after that alternate 4/24 and 2/12
CFG_BIG='{"ocpus":4,"memoryInGBs":24}'
CFG_SMALL='{"ocpus":2,"memoryInGBs":12}'

mkdir -p "$WORK_DIR"

log() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S')  $*"
    echo "$line"
    echo "$line" >> "$LOG_FILE"
}

die() { log "ERROR: $*"; exit 1; }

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
[ -f "$SSH_PUB_KEY" ]           || die "SSH public key not found: $SSH_PUB_KEY"

TENANCY="$(grep -E '^[[:space:]]*tenancy[[:space:]]*=' "$CONFIG_FILE" | head -1 | cut -d= -f2- | tr -d '[:space:]')"
[ -n "$TENANCY" ] || die "tenancy= not found in $CONFIG_FILE"
C="$TENANCY"   # root compartment

# Run oci once (--no-retry: the loop below owns retries and pacing).
# Sets JSON (stdout only), OUT (stdout+stderr, for messages and error matching) and CODE.
# stdout is kept apart because --wait-for-state prints progress text that would break the JSON.
ERR_FILE="$WORK_DIR/.oci-stderr"
oci_run() {
    JSON="$("$OCI" --no-retry "$@" 2>"$ERR_FILE")"
    CODE=$?
    OUT="$JSON
$(cat "$ERR_FILE")"
}

# Run oci with JSON output into J; dies on failure (call directly, not inside $(...))
oci_json() {
    oci_run "$@" --output json
    [ "$CODE" -eq 0 ] || die "oci $* failed:
$OUT"
    J="$JSON"
}

# Keep the Mac from sleeping while this script runs
caffeinate -i -w $$ &

log "=== start (pid $$) ==="

oci_json iam availability-domain list --compartment-id "$C"
AD="$(printf '%s' "$J" | jq -r '.data[0].name')"
[ -n "$AD" ] && [ "$AD" != null ] || die "no availability domain"
log "availability domain: $AD"

# First AVAILABLE item's .id from a list result (empty if none)
first_available_id() {
    jq -r '[.data[]? | select(."lifecycle-state" == "AVAILABLE")][0].id // empty' 2>/dev/null
}

# ---------- network (idempotent) ----------
oci_json network vcn list --compartment-id "$C" --display-name "$NAME-vcn"
VCN_ID="$(printf '%s' "$J" | first_available_id)"
if [ -z "$VCN_ID" ]; then
    log "creating VCN $NAME-vcn"
    oci_json network vcn create --compartment-id "$C" --cidr-block 10.0.0.0/16 --display-name "$NAME-vcn" --dns-label a1vcn --wait-for-state AVAILABLE
    VCN_ID="$(printf '%s' "$J" | jq -r '.data.id')"
fi
[ -n "$VCN_ID" ] || die "could not read VCN id"
log "VCN: $VCN_ID"

oci_json network internet-gateway list --compartment-id "$C" --vcn-id "$VCN_ID"
IGW_ID="$(printf '%s' "$J" | first_available_id)"
if [ -z "$IGW_ID" ]; then
    log "creating internet gateway"
    oci_json network internet-gateway create --compartment-id "$C" --vcn-id "$VCN_ID" --is-enabled true --display-name "$NAME-igw" --wait-for-state AVAILABLE
    IGW_ID="$(printf '%s' "$J" | jq -r '.data.id')"
fi
[ -n "$IGW_ID" ] || die "could not read internet gateway id"
log "IGW: $IGW_ID"

oci_json network vcn get --vcn-id "$VCN_ID"
RT_ID="$(printf '%s' "$J" | jq -r '.data."default-route-table-id"')"
oci_json network route-table get --rt-id "$RT_ID"
HAS_DEFAULT="$(printf '%s' "$J" | jq -r '[.data."route-rules"[]? | select(.destination == "0.0.0.0/0")] | length')"
if [ "$HAS_DEFAULT" = "0" ]; then
    log "adding 0.0.0.0/0 -> IGW to default route table"
    oci_json network route-table update --rt-id "$RT_ID" \
        --route-rules "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW_ID\"}]" \
        --force --wait-for-state AVAILABLE >/dev/null
fi

# The VCN default security list already allows inbound TCP 22 from 0.0.0.0/0.
oci_json network subnet list --compartment-id "$C" --vcn-id "$VCN_ID" --display-name "$NAME-public-subnet"
SUBNET_ID="$(printf '%s' "$J" | first_available_id)"
if [ -z "$SUBNET_ID" ]; then
    log "creating public subnet"
    oci_json network subnet create --compartment-id "$C" --vcn-id "$VCN_ID" --cidr-block 10.0.0.0/24 --display-name "$NAME-public-subnet" --dns-label pub --prohibit-public-ip-on-vnic false --wait-for-state AVAILABLE
    SUBNET_ID="$(printf '%s' "$J" | jq -r '.data.id')"
fi
[ -n "$SUBNET_ID" ] || die "could not read subnet id"
log "subnet: $SUBNET_ID"

# ---------- image: latest Ubuntu 24.04 aarch64 (non-minimal) ----------
oci_json compute image list --compartment-id "$C" --operating-system 'Canonical Ubuntu' --operating-system-version 24.04 --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC --all
IMAGE_JSON="$(printf '%s' "$J" | jq -c '[.data[]? | select(."display-name" | test("Minimal") | not)][0] // empty')"
[ -n "$IMAGE_JSON" ] || die "no Ubuntu 24.04 image for $SHAPE"
IMAGE_ID="$(printf '%s' "$IMAGE_JSON" | jq -r '.id')"
log "image: $(printf '%s' "$IMAGE_JSON" | jq -r '."display-name"')"

rm -f "$WORK_DIR/SUCCESS" "$WORK_DIR/FAILED"

# ---------- retry loop ----------
START=$(date +%s)
ATTEMPT=0
BACKOFF=$BASE_DELAY

while true; do
    ATTEMPT=$((ATTEMPT + 1))

    # Stop if an instance with this name already exists (not terminated)
    oci_json compute instance list --compartment-id "$C" --display-name "$NAME"
    EXISTING="$(printf '%s' "$J" | jq -r '[.data[]? | select(."lifecycle-state" != "TERMINATED" and ."lifecycle-state" != "TERMINATING")][0] // empty | "\(."lifecycle-state") \(.id)"')"
    if [ -n "$EXISTING" ]; then
        log "instance '$NAME' already exists ($EXISTING). stopping."
        break
    fi

    ELAPSED=$(( $(date +%s) - START ))
    if [ "$ELAPSED" -ge $((BIG_ONLY_HOURS * 3600)) ] && [ $((ATTEMPT % 2)) -eq 0 ]; then
        CFG="$CFG_SMALL"; SIZE='2/12'
    else
        CFG="$CFG_BIG";   SIZE='4/24'
    fi

    oci_run compute instance launch \
        --availability-domain "$AD" --compartment-id "$C" \
        --shape "$SHAPE" --shape-config "$CFG" \
        --image-id "$IMAGE_ID" --subnet-id "$SUBNET_ID" \
        --assign-public-ip true --display-name "$NAME" \
        --boot-volume-size-in-gbs "$BOOT_GB" \
        --ssh-authorized-keys-file "$SSH_PUB_KEY" \
        --output json

    if [ "$CODE" -eq 0 ]; then
        INST_ID="$(printf '%s' "$JSON" | jq -r '.data.id' 2>/dev/null)"
        log "#$ATTEMPT $SIZE SUCCESS: $INST_ID"
        touch "$WORK_DIR/SUCCESS"
        notify "인스턴스 생성 성공 ($SIZE)"
        break
    fi

    if printf '%s' "$OUT" | grep -qi 'capacity'; then
        BACKOFF=$BASE_DELAY
        log "#$ATTEMPT $SIZE out of capacity"
    elif printf '%s' "$OUT" | grep -qE '"status":[[:space:]]*429|TooManyRequests'; then
        BACKOFF=$((BACKOFF * 2)); [ "$BACKOFF" -gt "$MAX_BACKOFF" ] && BACKOFF=$MAX_BACKOFF
        log "#$ATTEMPT $SIZE 429 TooManyRequests, backoff ${BACKOFF}s"
    else
        log "#$ATTEMPT $SIZE UNEXPECTED ERROR, stopping:
$OUT"
        touch "$WORK_DIR/FAILED"
        notify "예상치 못한 오류로 중단됨 (로그 확인)"
        exit 1
    fi

    sleep $((BACKOFF + RANDOM % (JITTER + 1)))
done

log "=== done ==="
