#!/usr/bin/env bash
# Exercise each file attribute independently, keeping the chunk row fixed.
set -euo pipefail

SCRIPT="${1:-$(cd "$(dirname "$0")/../.." && pwd)/scripts/personal-hub-sync-clawgate-meetings.py}"
WORK="$(mktemp -d)"
trap 'rm -r "$WORK"' EXIT
MEETING="$WORK/meetings/meeting-1"
mkdir -p "$MEETING/audio" "$WORK/bin"
printf '{"id":"meeting-1","startedAt":1000}' > "$MEETING/meeting.json"
printf '[{"id":"chunk-1","source":"mic","fileName":"1.wav","startedAt":1000,"endedAt":1010}]' > "$MEETING/audio/index.json"
printf '[{"text":"hello"}]' > "$MEETING/transcript.json"
cat > "$WORK/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -eu
cat > "$WORK/events"
echo "{\"created\": $(wc -l < "$WORK/events"), \"duplicate\": 0}"
SSH
chmod +x "$WORK/bin/ssh"

sync_meeting() {
  : > "$WORK/events"
  WORK="$WORK" PATH="$WORK/bin:$PATH" python3 "$SCRIPT" --meetings-root "$WORK/meetings" \
    --checkpoint "$WORK/checkpoint.json" --remote-host example.invalid --apply > /dev/null
}

replace_audio() {
  printf '%s' "$1" > "$MEETING/audio/1.wav"
  touch -t "$2" "$MEETING/audio/1.wav"
  sync_meeting
  python3 - "$WORK/events" "$1" <<'PY'
import base64, json, sys
with open(sys.argv[1]) as stream:
    events = [json.loads(line) for line in stream]
kinds = [event["kind"] for event in events]
if kinds != ["selected-meeting-original"]:
    sys.exit(f"Expected one replacement audio event for {sys.argv[2]}, got {kinds}")
if base64.b64decode(events[0]["payload_base64"]) != sys.argv[2].encode():
    sys.exit("Replacement event contains stale audio")
PY
  sync_meeting
  if [ -s "$WORK/events" ]; then echo "Replacement sent twice" >&2; exit 1; fi
}

printf 'one' > "$MEETING/audio/1.wav"
touch -t 202001010000 "$MEETING/audio/1.wav"
sync_meeting
replace_audio two 202101010000
replace_audio longer 202101010000
