#!/usr/bin/env bash
# A meeting whose recording and transcript did not change is sent to the hub only once,
# even though the app keeps rewriting its meeting.json. Made-up data and a stand-in ssh.
set -euo pipefail

SCRIPT="${1:-$(cd "$(dirname "$0")/../.." && pwd)/scripts/personal-hub-sync-clawgate-meetings.py}"
WORK="$(mktemp -d)"
trap 'rm -r "$WORK"' EXIT
MEETING="$WORK/meetings/meeting-1"
mkdir -p "$MEETING/audio" "$WORK/bin"
printf '{"id":"meeting-1","startedAt":1000,"title":"first"}' > "$MEETING/meeting.json"
printf '[{"id":"chunk-1","source":"mic","fileName":"1.wav","startedAt":1000,"endedAt":1010}]' > "$MEETING/audio/index.json"
printf 'one' > "$MEETING/audio/1.wav"
printf '[{"text":"hello"}]' > "$MEETING/transcript.json"
cat > "$WORK/bin/ssh" <<'SSH'
#!/usr/bin/env bash
cat > "$WORK/events"
count=$(wc -l < "$WORK/events" | tr -d ' ')
echo "{\"created\": $count, \"duplicate\": 0}"
SSH
chmod +x "$WORK/bin/ssh"

sent() {
  WORK="$WORK" PATH="$WORK/bin:$PATH" python3 "$SCRIPT" --meetings-root "$WORK/meetings" \
    --checkpoint "$WORK/checkpoint.json" --remote-host example.invalid --apply |
    python3 -c 'import json,sys; print(json.load(sys.stdin).get("created", 0))'
}
expect() {
  local actual; actual="$(sent)"
  if [ "$actual" != "$2" ]; then echo "FAIL: $1: sent $actual, expected $2" >&2; exit 1; fi
  echo "ok: $1"
}

touch -t 202001010000 "$MEETING/audio/index.json" "$MEETING/meeting.json"
expect "a new meeting sends its chunk and transcript" 2
expect "nothing changed" 0
# A copied index can preserve mtime while correcting an event field.
printf '[{"id":"chunk-1","source":"system","fileName":"1.wav","startedAt":1000,"endedAt":1010}]' > "$MEETING/audio/index.json"
touch -t 202001010000 "$MEETING/audio/index.json"
expect "corrected stream with unchanged mtime" 1
python3 -c 'import json,sys; assert json.load(sys.stdin)["metadata"]["stream"] == "system"' < "$WORK/events"
touch -t 202101010000 "$MEETING/audio/index.json" "$MEETING/transcript.json"
expect "touching the index and transcript changes no events" 0
printf '{"id":"meeting-1","startedAt":1000,"title":"second"}' > "$MEETING/meeting.json"
touch -t 202201010000 "$MEETING/meeting.json"
expect "only meeting.json was rewritten" 0
printf '[{"id":"chunk-1","source":"system","fileName":"1.wav","startedAt":1000,"endedAt":1010},{"id":"chunk-2","source":"mic","fileName":"2.wav","startedAt":1010,"endedAt":1020}]' > "$MEETING/audio/index.json"
printf 'two' > "$MEETING/audio/2.wav"
expect "a new chunk sends the recording again, not the transcript" 2
printf '[{"text":"hello again"}]' > "$MEETING/transcript.json"
expect "a new transcript is sent" 3
