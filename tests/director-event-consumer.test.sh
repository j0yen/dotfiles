#!/usr/bin/env bash
# director-event-consumer.test.sh (A1299): stubs for wm-asks, launcher, hold-gate, is-active; no real Hermes run.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
C="$HERE/.local/bin/director-event-consumer.py"
export DIRECTOR_TEST_MODE=1 DIRECTOR_LIVE_HOME_FOR_TEST="$HOME"   # test seam: the consumer treats the fixture HOME as the live home (the runner HOME is a throwaway, not the passwd home)
mkdir -p "$HOME/.cache/director-scratch"; T="$(mktemp -d "$HOME/.cache/director-scratch/t.XXXXXX")"; trap 'rm -rf "$T"' EXIT
fails=0
ok(){ echo "PASS $1"; }
bad(){ echo "FAIL $1${2:+: $2}"; fails=$((fails+1)); }
chk(){ if eval "$2"; then ok "$1"; else bad "$1" "$2"; fi; }

cat > "$T/wm-asks" <<'PY'
#!/usr/bin/env python3
import json, os, sys
S = os.environ["STUB"]
open(S + "/calls.log", "a").write(" ".join(sys.argv[1:]) + "\n")
if os.path.exists(S + "/down"): sys.stderr.write(open(S + "/down").read()); sys.exit(3)
if os.path.exists(S + "/down-ready") and "--ready" in sys.argv: sys.stderr.write(open(S + "/down-ready").read()); sys.exit(3)
if os.path.exists(S + "/garbage"): print("not json {"); sys.exit(0)
db = json.load(open(S + "/db.json"))
a = sys.argv[1:]
def save(): json.dump(db, open(S + "/db.json", "w"))
if a[:2] == ["asks", "query"]:
    rows = list(db.values())
    if "--ids" in a: rows = [db[a[a.index("--ids")+1]]] if a[a.index("--ids")+1] in db else []
    if "--status" not in a or a[a.index("--status")+1] != "all": rows = [r for r in rows if r.get("status", "open") == "open"]
    if "--ready" in a: rows = [r for r in rows if r.get("ready") and not r.get("claim") and r["owner"] == "hermes"]
    print(json.dumps(rows)); sys.exit(0)
if a[:2] == ["asks", "claim"]:
    r = db[a[2]]; w = a[a.index("--worker")+1]
    if r.get("claim") and r["claim"] != w: sys.exit(1)
    r["claim"] = w; r["rev"] += 1; save(); sys.exit(0)
if a[:2] == ["asks", "update"]:
    r = db[a[2]]; r.setdefault("notes", []).append(a[a.index("--append")+1]); r["rev"] += 1; save(); sys.exit(0)
sys.exit(2)
PY
cat > "$T/launcher" <<'SH'
#!/usr/bin/env bash
echo "$1" >> "$STUB/launch.log"; cp "$2" "$STUB/last-envelope.md"
[ -e "$STUB/launch-outage" ] && exit 75
[ -e "$STUB/launch-fail" ] && exit 1; exit 0
SH
cat > "$T/hold" <<'SH'
#!/usr/bin/env bash
echo "$1" >> "$STUB/hold.log"; [ -e "$STUB/hold" ] && { echo held >&2; exit 1; }; exit 0
SH
cat > "$T/active" <<'SH'
#!/usr/bin/env bash
[ -e "$STUB/active" ]
SH
chmod 755 "$T"/wm-asks "$T"/launcher "$T"/hold "$T"/active

fresh(){ # new stub + state world
  export STUB="$T/s$1" DIRECTOR_STATE="$T/st$1" DIRECTOR_EVENTS_LOG="$T/ev$1.log"
  rm -rf "$STUB" "$DIRECTOR_STATE"; mkdir -p "$STUB"; : > "$DIRECTOR_EVENTS_LOG"
  echo '{"A100":{"ask_id":"A100","rev":3,"owner":"hermes","status":"open","claim":null,"ready":false,"what":"w","check":"c"},
         "A200":{"ask_id":"A200","rev":1,"owner":"hermes","status":"open","claim":"someone-else@x","ready":false,"what":"w","check":"c"}}' > "$STUB/db.json"
  export WM_ASKS_CMD="$T/wm-asks" DIRECTOR_LAUNCH_CMD="$T/launcher" HOLD_GATE="$T/hold" DIRECTOR_ACTIVE_CMD="$T/active"
  export DIRECTOR_HERMES_CMD=/bin/false
}
run(){ python3 "$C" "$@" >"$T/out.txt" 2>&1; }
cnt(){ local n; n="$(grep -c -- "$1" "$STUB/$2" 2>/dev/null)"; echo "${n:-0}"; }
ev(){ echo "2026-11-08T01:00:00-08:00 | hermes | $1" >> "$DIRECTOR_EVENTS_LOG"; }
M='DIRECTOR-ACTION ask=A100 event=evt-0001'

fresh 1; ev "just chatter, no marker A100"; run
chk "known-bad control: no marker => no claim, no launch" '[ "$(cnt claim calls.log)" = 0 ] && [ ! -e "$STUB/launch.log" ] && [ "$(cat $DIRECTOR_STATE/offset)" -gt 0 ]'

fresh 2; ev "$M do the thing"; run
chk "actionable: one claim" '[ "$(cnt "asks claim A100 --worker director-evt-0001.c0 --by hermes --expect-rev 3" calls.log)" = 1 ]'
chk "actionable: one launch" '[ "$(cnt director-run-evt-0001-a1 launch.log)" = 1 ]'
chk "actionable: state launched + hold gate asked" 'grep -q "\"state\": \"launched\"" $DIRECTOR_STATE/runs/evt-0001.json && grep -q "director-consumer:A100" $STUB/hold.log'
chk "envelope: mode 600, event text only in quoted block" '[ "$(stat -c %a $DIRECTOR_STATE/runs/evt-0001.envelope.md)" = 600 ] && grep -q "^> .*do the thing" $STUB/last-envelope.md && [ "$(grep -c "do the thing" $STUB/last-envelope.md)" = "$(grep -c "^> .*do the thing" $STUB/last-envelope.md)" ]'
chk "decisions printed and appended" 'grep -q launched $T/out.txt && grep -q launched $DIRECTOR_STATE/decisions.jsonl'

run; ev "$M again"; run
chk "duplicate delivery (same event twice) => still one claim, one launch" '[ "$(cnt "asks claim" calls.log)" = 1 ] && [ "$(cnt director-run launch.log)" = 1 ]'
rm "$DIRECTOR_STATE/offset"; run
chk "offset lost then replay => still one claim, one launch" '[ "$(cnt "asks claim" calls.log)" = 1 ] && [ "$(cnt director-run launch.log)" = 1 ]'

# complete
echo '{"x":1}' > "$T/effect.json"
python3 "$C" complete evt-0001 --effect "$T/nope.json" >/dev/null 2>&1; rc=$?
chk "complete refuses missing effect" '[ $rc -ne 0 ] && [ ! -e $DIRECTOR_STATE/runs/evt-0001.receipt.json ]'
: > "$T/empty.json"; python3 "$C" complete evt-0001 --effect "$T/empty.json" >/dev/null 2>&1; rc=$?
chk "complete refuses empty effect" '[ $rc -ne 0 ]'
python3 "$C" complete evt-0001 --effect "$T/effect.json" >/dev/null 2>&1; rc=$?
chk "complete writes receipt, state=completed, ask not closed" '[ $rc -eq 0 ] && grep -q "\"state\": \"completed\"" $DIRECTOR_STATE/runs/evt-0001.json && grep -q "director-evt-0001.c0" $DIRECTOR_STATE/runs/evt-0001.receipt.json && grep -q "\"ask_status\": \"open\"" $DIRECTOR_STATE/runs/evt-0001.receipt.json && [ "$(cnt "asks \(resolve\|accept\|close\)" calls.log)" = 0 ]'

# crash after launch before receipt
fresh 3; ev "$M x"; run
touch "$STUB/active"; : > "$STUB/calls.log"; run recover
chk "recover: unit active => left alone" '[ "$(cnt director-run launch.log)" = 1 ] && [ "$(cnt claim calls.log)" = 0 ]'
rm "$STUB/active"; run recover
chk "crash before receipt: single relaunch, same claim/event id" '[ "$(cnt director-run-evt-0001 launch.log)" = 2 ] && [ "$(cnt "asks claim" calls.log)" = 0 ] && grep -q "\"claim\": \"director-evt-0001.c0\"" $DIRECTOR_STATE/runs/evt-0001.json'
run recover
chk "second crash: relaunched, not stuck, same claim, no new claim" '[ "$(cnt director-run launch.log)" = 3 ] && ! grep -q "\"state\": \"stuck\"" $DIRECTOR_STATE/runs/evt-0001.json && [ "$(cnt "asks claim" calls.log)" = 0 ]'
for i in 1 2 3 4; do run recover; done
chk "seven crashes: still relaunching, never stuck, attempt count does not end the work" '[ "$(cnt director-run launch.log)" = 7 ] && ! grep -q "\"state\": \"stuck\"" $DIRECTOR_STATE/runs/evt-0001.json'
chk "visibility note: one owned note with --by hermes --expect-rev, no date change, work not ended" '[ "$(cnt "asks update A100 --by hermes --expect-rev" calls.log)" = 1 ] && ! grep -q -- "--due" $STUB/calls.log'
touch "$STUB/active"; run recover; run recover
chk "healthy live worker after many attempts: not stolen, no launch, no new note" '[ "$(cnt director-run launch.log)" = 7 ] && [ "$(cnt "asks update" calls.log)" = 1 ]'

# held
fresh 4; touch "$STUB/hold"; ev "$M x"; run
chk "held: no claim, no launch, state=held" '[ "$(cnt "asks claim" calls.log)" = 0 ] && [ ! -e $STUB/launch.log ] && grep -q "\"state\": \"held\"" $DIRECTOR_STATE/runs/evt-0001.json'
run recover; run recover
chk "held stays held across recover while gate blocks" '[ "$(cnt "asks claim" calls.log)" = 0 ] && [ "$(grep -c held $DIRECTOR_STATE/decisions.jsonl)" = 1 ]'
rm "$STUB/hold"; run recover
chk "gate passes => recover claims and launches once" '[ "$(cnt "asks claim" calls.log)" = 1 ] && [ "$(cnt director-run launch.log)" = 1 ]'

# canonical unavailable
fresh 5; touch "$STUB/down"; ev "$M x"; run
chk "canonical-unavailable: no claim, no launch, no TSV fallback" '[ ! -e $STUB/launch.log ] && grep -q "\"state\": \"canonical-unavailable\"" $DIRECTOR_STATE/runs/evt-0001.json'
# F2: the durable incident row is appended+fsynced BEFORE the dedupe mark; a failure between the two never loses it
F2D="$T/f2state"; rm -rf "$F2D"; mkdir -p "$F2D/runs"
python3 -I - "$C" "$F2D" <<'PY'
import importlib.util, json, os, sys
os.environ["DIRECTOR_STATE"] = sys.argv[2]
sp = importlib.util.spec_from_file_location("dec", sys.argv[1]); m = importlib.util.module_from_spec(sp); sp.loader.exec_module(m)
r = {"event_id": "evt-f2", "ask": "A9"}
real = m.save_run
def boom(_r): raise OSError("injected crash between incident append and dedupe save")
m.save_run = boom
try: m.incident(r, "canonical-unavailable", fault="unavailable rc=3")
except OSError: pass
f = os.path.join(m.STATE, "incidents.jsonl")
rows = [json.loads(l) for l in open(f)]
assert len(rows) == 1 and rows[0]["fault"] == "unavailable rc=3", rows
r = {"event_id": "evt-f2", "ask": "A9"}      # process restart: the dedupe mark was never persisted
m.save_run = real; m.incident(r, "canonical-unavailable", fault="unavailable rc=3")
assert len(open(f).readlines()) == 2 and r["last_incident"] == "unavailable rc=3"
m.incident(r, "canonical-unavailable", fault="unavailable rc=3")
assert len(open(f).readlines()) == 2
PY
rc=$?
chk "incident durability (F2): row on disk after injected failure before dedupe save; no loss, no TSV fallback, deduped once recorded" '[ $rc -eq 0 ] && [ ! -e $F2D/incidents.tsv ]'
rm "$STUB/down"; run recover
chk "canonical back => recover proceeds once" '[ "$(cnt director-run launch.log)" = 1 ]'

# claim conflict
fresh 6; ev "DIRECTOR-ACTION ask=A200 event=evt-0200 x"; run
chk "claim-conflict: nothing launched" '[ ! -e $STUB/launch.log ] && grep -q "\"state\": \"claim-conflict\"" $DIRECTOR_STATE/runs/evt-0200.json && [ "$(cnt "asks claim" calls.log)" = 0 ]'

# malicious text
fresh 7; X="$T/PWNED"
ev "$M \$(touch $X) \`touch $X\` ; touch $X"
printf '2026-11-08T01:00:01-08:00 | hermes | DIRECTOR-ACTION ask=A100 event=evt-0002 line1\n' >> "$DIRECTOR_EVENTS_LOG"
run
chk "malicious text never executes" '[ ! -e "$X" ]'
chk "malicious text sits inside the quoted block" '! grep -v "^> " $STUB/last-envelope.md | grep -q "touch"'

# bad ids
fresh 8
ev "DIRECTOR-ACTION ask=A100 event=ab"; ev "DIRECTOR-ACTION ask=A10x event=evt-good1"; ev "DIRECTOR-ACTION ask=A100 event=bad/id/with/slash"
ev "DIRECTOR-ACTION ask=A100 event=$(printf 'e%.0s' $(seq 81))"; run
chk "bad ids rejected: no claim, no launch" '[ "$(cnt "asks claim" calls.log)" = 0 ] && [ ! -e $STUB/launch.log ]'
chk "bad ids rejected: decision recorded" '[ "$(grep -c rejected $DIRECTOR_STATE/decisions.jsonl)" -ge 3 ]'

# launch failure
fresh 9; touch "$STUB/launch-fail"; ev "$M x"; run
chk "launch-failed: claim kept, attempt counted, no note yet" 'grep -q "\"state\": \"launch-failed\"" $DIRECTOR_STATE/runs/evt-0001.json && [ "$(cnt "asks claim" calls.log)" = 1 ] && [ "$(cnt "asks update" calls.log)" = 0 ]'
run recover; run recover; run recover; run recover
chk "launch failures keep retrying: 5 launches, still launch-failed, never stuck" '[ "$(cnt director-run launch.log)" = 5 ] && grep -q "\"state\": \"launch-failed\"" $DIRECTOR_STATE/runs/evt-0001.json && ! grep -q "\"state\": \"stuck\"" $DIRECTOR_STATE/runs/evt-0001.json'
chk "launch failures: exactly one visibility note, no self-posting loop" '[ "$(cnt "asks update" calls.log)" = 1 ] && ! grep -q -- "--due" $STUB/calls.log'
rm "$STUB/launch-fail"; run recover
chk "launcher healthy again: launched on the same claim, one claim total" '[ "$(cnt director-run launch.log)" = 6 ] && grep -q "\"state\": \"launched\"" $DIRECTOR_STATE/runs/evt-0001.json && [ "$(cnt "asks claim" calls.log)" = 1 ]'

# ready source
fresh 10
python3 - <<PY
import json,os
p=os.environ["STUB"]+"/db.json"; d=json.load(open(p)); d["A100"]["ready"]=True; json.dump(d,open(p,"w"))
PY
run recover
chk "ready row => event ready-A100-3, one claim, one launch" '[ "$(cnt director-run-ready-A100-3-a1 launch.log)" = 1 ] && [ "$(cnt "asks claim" calls.log)" = 1 ]'
touch "$STUB/active"; run recover
chk "ready row claimed => not re-acted" '[ "$(cnt "asks claim" calls.log)" = 1 ] && [ "$(cnt director-run launch.log)" = 1 ]'

# provider outage stays durable and recoverable (never counted, never stuck)
fresh 12; touch "$STUB/launch-outage"; ev "$M x"; run
for i in 1 2 3 4 5; do run recover; done
chk "outage: claim kept, provider-outage state, attempts not counted, never stuck" 'grep -q "\"state\": \"provider-outage\"" $DIRECTOR_STATE/runs/evt-0001.json && grep -q "\"attempts\": 0" $DIRECTOR_STATE/runs/evt-0001.json && [ "$(cnt "asks claim" calls.log)" = 1 ] && ! grep -q stuck $DIRECTOR_STATE/runs/evt-0001.json'
rm "$STUB/launch-outage"; run recover
chk "outage over: launched, no new claim" 'grep -q "\"state\": \"launched\"" $DIRECTOR_STATE/runs/evt-0001.json && [ "$(cnt "asks claim" calls.log)" = 1 ]'

# unknown effect: BEGIN without END is never blindly replayed; an owned reconciliation gate holds it
fresh 13; ev "$M x"; run
printf 'BEGIN push-config\n' > "$DIRECTOR_STATE/runs/evt-0001.effect"
: > "$STUB/calls.log"; run recover; run recover; run recover
chk "unknown effect: reconcile-required, no relaunch across ticks, claim kept" '[ "$(cnt director-run launch.log)" = 1 ] && grep -q "\"state\": \"reconcile-required\"" $DIRECTOR_STATE/runs/evt-0001.json && [ "$(cnt "asks claim" calls.log)" = 0 ]'
chk "unknown effect: one owned note naming the step, ask not closed" '[ "$(cnt "asks update A100 --by hermes --expect-rev" calls.log)" = 1 ] && grep -q "push-config" $STUB/db.json && [ "$(cnt "asks \(resolve\|accept\|close\)" calls.log)" = 0 ]'
python3 "$C" reconcile evt-0001 --verdict bogus --by t >/dev/null 2>&1; rc=$?
chk "reconcile refuses an unknown verdict, gate stays" '[ $rc -ne 0 ] && grep -q "\"state\": \"reconcile-required\"" $DIRECTOR_STATE/runs/evt-0001.json'
python3 "$C" reconcile evt-0001 --verdict absent --by t >/dev/null 2>&1; rc=$?
chk "reconcile absent: gate released, ledger records the verdict" '[ $rc -eq 0 ] && grep -q "ABSENT push-config" $DIRECTOR_STATE/runs/evt-0001.effect'
run recover
chk "after reconcile: exactly one relaunch, envelope tells the worker the step was reconciled" '[ "$(cnt director-run launch.log)" = 2 ] && grep -qi "reconcil" $STUB/last-envelope.md'
chk "reconcile absent (F1): envelope says an ABSENT step never happened, perform again with BEGIN/END, never skip" 'grep -q "Step push-config did not happen; perform it again, bracketed BEGIN/END" $STUB/last-envelope.md && ! grep -q "already effected" $STUB/last-envelope.md && grep -q "absent push-config" $STUB/last-envelope.md'
fresh 19; ev "$M x"; run
printf 'BEGIN pay-step\n' > "$DIRECTOR_STATE/runs/evt-0001.effect"; run recover
python3 "$C" reconcile evt-0001 --verdict present --by t >/dev/null 2>&1; rc=$?
chk "reconcile present: END written, gate released, state launch-failed" '[ $rc -eq 0 ] && grep -q "^END pay-step" $DIRECTOR_STATE/runs/evt-0001.effect && grep -q "\"state\": \"launch-failed\"" $DIRECTOR_STATE/runs/evt-0001.json'
run recover
chk "reconcile present (F1): one relaunch, envelope says already effected, skip; ledger holds no ABSENT" '[ "$(cnt director-run launch.log)" = 2 ] && grep -q "Step pay-step is already effected; skip it" $STUB/last-envelope.md && ! grep -q "did not happen" $STUB/last-envelope.md && grep -q "present pay-step" $STUB/last-envelope.md && ! grep -q ABSENT $DIRECTOR_STATE/runs/evt-0001.effect'
fresh 14; ev "$M x"; run
printf 'BEGIN s1\nEND s1\n' > "$DIRECTOR_STATE/runs/evt-0001.effect"; run recover
chk "recorded steps (BEGIN/END matched): safe relaunch resumes from the ledger" '[ "$(cnt director-run launch.log)" = 2 ] && ! grep -q reconcile-required $DIRECTOR_STATE/runs/evt-0001.json'

# completed receipt is never repeated
fresh 15; ev "$M x"; run
printf 'BEGIN s1\nEND s1\nDONE\n' > "$DIRECTOR_STATE/runs/evt-0001.effect"
python3 "$C" complete evt-0001 --effect "$DIRECTOR_STATE/runs/evt-0001.effect" >/dev/null 2>&1
: > "$STUB/calls.log"; run recover; run recover; run recover
chk "completed receipt: no relaunch, no claim, no note across recovers" '[ "$(cnt director-run launch.log)" = 1 ] && [ "$(cnt "asks \(claim\|update\)" calls.log)" = 0 ]'

# own completed claim rerun per ready-<ask>-<rev> key (E15)
fresh 16
rdy(){ python3 - "$1" "$2" <<PY
import json,os,sys
p=os.environ["STUB"]+"/db.json"; d=json.load(open(p)); r=d["A200"]
r["claim"]=None; r["ready"]=True; r["rev"]=int(sys.argv[1]); json.dump(d,open(p,"w"))
PY
}
rdy 5 x; run recover
printf 'BEGIN s1\nEND s1\nDONE\n' > "$DIRECTOR_STATE/runs/ready-A200-5.effect"
python3 "$C" complete ready-A200-5 --effect "$DIRECTOR_STATE/runs/ready-A200-5.effect" >/dev/null 2>&1
R5="$(cat $DIRECTOR_STATE/runs/ready-A200-5.receipt.json)"; J5="$(cat $DIRECTOR_STATE/runs/ready-A200-5.json)"
chk "rerun key: ready A200 rev 5 claimed and launched once, then completed" '[ "$(cnt "asks claim A200 .* --expect-rev 5" calls.log)" = 1 ] && [ "$(cnt director-run-ready-A200-5-a1 launch.log)" = 1 ] && grep -q "\"state\": \"completed\"" $DIRECTOR_STATE/runs/ready-A200-5.json'
rdy 6 x; run recover
chk "rerun key: same row ready at rev 6 => one new claim (--expect-rev 6), one new launch for ready-A200-6" '[ "$(cnt "asks claim A200 .* --expect-rev 6" calls.log)" = 1 ] && [ "$(cnt "asks claim A200" calls.log)" = 2 ] && [ "$(cnt director-run-ready-A200-6-a1 launch.log)" = 1 ] && [ "$(cnt director-run launch.log)" = 2 ]'
chk "rerun key: rev-5 receipt and run file untouched, ready-A200-5 never relaunched" '[ "$(cat $DIRECTOR_STATE/runs/ready-A200-5.receipt.json)" = "$R5" ] && [ "$(cat $DIRECTOR_STATE/runs/ready-A200-5.json)" = "$J5" ] && [ "$(cnt director-run-ready-A200-5 launch.log)" = 1 ]'
printf 'BEGIN s1\nEND s1\nDONE\n' > "$DIRECTOR_STATE/runs/ready-A200-6.effect"
python3 "$C" complete ready-A200-6 --effect "$DIRECTOR_STATE/runs/ready-A200-6.effect" >/dev/null 2>&1
rdy 6 x; run recover; run recover
chk "rerun key: returned ready again still at rev 6 => no new claim, no new launch" '[ "$(cnt "asks claim A200" calls.log)" = 2 ] && [ "$(cnt director-run launch.log)" = 2 ]'
fresh 16; ev "$M x"; run
printf 'BEGIN s1\nEND s1\nDONE\n' > "$DIRECTOR_STATE/runs/evt-0001.effect"; run recover
chk "crash after DONE before receipt: receipt written from the ledger, no relaunch" '[ "$(cnt director-run launch.log)" = 1 ] && [ -e $DIRECTOR_STATE/runs/evt-0001.receipt.json ]'

# canonical API malformed / unavailable: explicit durable incident, no fallback, recoverable
fresh 17; touch "$STUB/garbage"; ev "$M x"; run
chk "malformed canonical output: no claim, no launch, state canonical-unavailable" '[ ! -e $STUB/launch.log ] && [ "$(cnt "asks claim" calls.log)" = 0 ] && grep -q "\"state\": \"canonical-unavailable\"" $DIRECTOR_STATE/runs/evt-0001.json'
chk "malformed canonical output: durable incident row says malformed" 'grep -q malformed $DIRECTOR_STATE/incidents.jsonl'
rm "$STUB/garbage"; touch "$STUB/down"; run recover; run recover
chk "unavailable canonical: durable incident row says unavailable, not duplicated per tick" 'grep -q unavailable $DIRECTOR_STATE/incidents.jsonl && [ "$(grep -c "\"event_id\": \"evt-0001\"" $DIRECTOR_STATE/incidents.jsonl)" -le 2 ] && [ ! -e $STUB/launch.log ]'
rm "$STUB/down"; run recover
chk "canonical back: one claim, one launch, no TSV fallback read" '[ "$(cnt director-run launch.log)" = 1 ] && [ "$(cnt "asks claim" calls.log)" = 1 ]'

# G-B: finish() reads the canonical row with --status all: a row closed during recovery still gets its receipt
fresh 20; ev "$M x"; run
python3 - <<PY
import json,os
p=os.environ["STUB"]+"/db.json"; d=json.load(open(p)); d["A100"]["status"]="closed"; json.dump(d,open(p,"w"))
PY
python3 "$C" complete evt-0001 --effect "$T/effect.json" >/dev/null 2>&1; rc=$?
chk "G-B complete on a closed ask: rc 0, receipt written with ask_status closed, state completed" '[ $rc -eq 0 ] && grep -q "\"ask_status\": \"closed\"" $DIRECTOR_STATE/runs/evt-0001.receipt.json && grep -q "\"state\": \"completed\"" $DIRECTOR_STATE/runs/evt-0001.json'
chk "G-B the finish read is exactly query --json --ids A100 --status all; no complete-read incident" 'grep -q "^asks query --json --ids A100 --status all$" $STUB/calls.log && ! grep -q complete-read $DIRECTOR_STATE/incidents.jsonl 2>/dev/null'
fresh 21; ev "$M x"; run
python3 - <<PY
import json,os
p=os.environ["STUB"]+"/db.json"; d=json.load(open(p)); d["A100"]["status"]="closed"; json.dump(d,open(p,"w"))
PY
printf 'BEGIN s1\nEND s1\nDONE\n' > "$DIRECTOR_STATE/runs/evt-0001.effect"; run recover
chk "G-B recover after DONE on a closed ask: receipt from the ledger, no relaunch, no incident" '[ "$(cnt director-run launch.log)" = 1 ] && [ -e $DIRECTOR_STATE/runs/evt-0001.receipt.json ] && [ ! -s $DIRECTOR_STATE/incidents.jsonl ]'
fresh 23; ev "$M x"; run
python3 - <<PY
import json,os
p=os.environ["STUB"]+"/db.json"; d=json.load(open(p)); d["A100"]["status"]="closed"; json.dump(d,open(p,"w"))
PY
touch "$STUB/down"; python3 "$C" complete evt-0001 --effect "$T/effect.json" >/dev/null 2>&1; rc=$?
chk "G-B complete with the API down is still refused (rc 4), no receipt, durable complete-read incident" '[ $rc -eq 4 ] && [ ! -e $DIRECTOR_STATE/runs/evt-0001.receipt.json ] && grep -q complete-read $DIRECTOR_STATE/incidents.jsonl'

# G-C: ready-poll outage leaves a durable, deduped incident (never launches from stale data), recovered when the API resumes
fresh 22
python3 - <<PY
import json,os
p=os.environ["STUB"]+"/db.json"; d=json.load(open(p)); d["A100"]["ready"]=True; json.dump(d,open(p,"w"))
PY
echo 'wm-asks: db locked token=SECRET123 Authorization: Bearer abcdef0123456789' > "$STUB/down-ready"
python3 "$C" consume >"$T/out.txt" 2>&1; rc=$?
chk "G-C consume with the ready query failing: rc 0, nothing claimed or launched from stale data" '[ $rc -eq 0 ] && [ ! -e $STUB/launch.log ] && [ "$(cnt "asks claim" calls.log)" = 0 ]'
chk "G-C one durable incident row with ts, command, rc and a scrubbed stderr tail" '[ "$(grep -c canonical-ready-poll $DIRECTOR_STATE/incidents.jsonl)" = 1 ] && python3 -I -c "
import json,sys
r=[json.loads(l) for l in open(sys.argv[1])][0]
assert r[\"kind\"]==\"canonical-ready-poll\" and r[\"state\"]==\"open\" and r[\"ts\"] and r[\"rc\"]==3, r
assert \"--ready\" in r[\"command\"] and \"db locked\" in r[\"stderr\"], r
assert \"SECRET123\" not in r[\"stderr\"] and \"abcdef0123456789\" not in r[\"stderr\"], r
" $DIRECTOR_STATE/incidents.jsonl'
run recover; run recover; run consume
chk "G-C repeated outage polls dedupe to one open incident row" '[ "$(grep -c canonical-ready-poll $DIRECTOR_STATE/incidents.jsonl)" = 1 ] && [ ! -e $STUB/launch.log ]'
rm "$STUB/down-ready"; run recover
chk "G-C API back: consume proceeds (one claim, one launch) and the incident is marked recovered" '[ "$(cnt director-run-ready-A100-3-a1 launch.log)" = 1 ] && [ "$(cnt "asks claim" calls.log)" = 1 ] && grep -q "\"state\": \"recovered\"" $DIRECTOR_STATE/incidents.jsonl'
run recover
chk "G-C recovered once: further healthy polls write no more incident rows" '[ "$(grep -c canonical-ready-poll $DIRECTOR_STATE/incidents.jsonl)" = 2 ]'
echo 'again' > "$STUB/down-ready"; run recover
chk "G-C a later outage opens a new incident (fresh incident id)" '[ "$(grep -c "\"state\": \"open\"" $DIRECTOR_STATE/incidents.jsonl)" = 2 ] && [ "$(sed -n "s/.*\"incident_id\": \"\([^\"]*\)\".*/\1/p" $DIRECTOR_STATE/incidents.jsonl | sort -u | wc -l)" = 2 ]'
# G-C durability: the incident row is appended+fsynced BEFORE the dedupe mark; a failure between the two never loses it
G2D="$T/g2state"; rm -rf "$G2D"; mkdir -p "$G2D/runs" "$G2D/locks"
python3 -I - "$C" "$G2D" >/dev/null <<'PY'
import importlib.util, json, os, sys
os.environ["DIRECTOR_STATE"] = sys.argv[2]
sp = importlib.util.spec_from_file_location("dec", sys.argv[1]); m = importlib.util.module_from_spec(sp); sp.loader.exec_module(m)
m._ASKS_FAULT[:] = ["unavailable rc=3"]
real = m.atomic_write
def boom(*a, **k): raise OSError("injected crash between incident append and dedupe mark")
m.atomic_write = boom
try: m.ready_poll_outage()
except OSError: pass
f = os.path.join(m.STATE, "incidents.jsonl")
assert len(open(f).readlines()) == 1, "row lost"
m.atomic_write = real; m.ready_poll_outage()       # restart: mark never persisted, row re-logged, never lost
assert len(open(f).readlines()) == 2
m.ready_poll_outage()
assert len(open(f).readlines()) == 2
PY
rc=$?
chk "G-C incident durability: row on disk after injected failure before the dedupe mark; deduped once recorded" '[ $rc -eq 0 ]'

# exact task-revision mismatch still blocks
fresh 18
python3 - <<PY
import json,os
p=os.environ["STUB"]+"/db.json"; d=json.load(open(p)); d["A100"]["ready"]=True; json.dump(d,open(p,"w"))
PY
touch "$STUB/hold"; run recover
python3 - <<PY
import json,os
p=os.environ["STUB"]+"/db.json"; d=json.load(open(p)); d["A100"]["rev"]=4; d["A100"]["ready"]=False; json.dump(d,open(p,"w"))
PY
rm "$STUB/hold"; run recover
chk "revision changed and ask no longer ready: superseded, no claim, no launch" 'grep -q "\"state\": \"superseded\"" $DIRECTOR_STATE/runs/ready-A100-3.json && [ "$(cnt "asks claim" calls.log)" = 0 ] && [ ! -e $STUB/launch.log ]'

# unchanged state
fresh 11; run recover
chk "recover on empty state dir: exit 0" 'python3 "$C" recover >/dev/null 2>&1'
before="$(cd $DIRECTOR_STATE && find . -type f ! -name '*.lock' ! -name '*.flock' -exec md5sum {} + | sort | md5sum)"
: > "$STUB/calls.log"; run recover
after="$(cd $DIRECTOR_STATE && find . -type f ! -name '*.lock' ! -name '*.flock' -exec md5sum {} + | sort | md5sum)"
chk "unchanged recover: no writes, no launches, no ledger writes" '[ "$before" = "$after" ] && [ ! -e $STUB/launch.log ] && [ "$(cnt "asks \(claim\|update\)" calls.log)" = 0 ]'

# R3/R3b (A1299 durable launch intent): unit/attempt is saved in the run state BEFORE the launcher is called, and any recorded
# unit is probed for liveness. A consumer killed after the worker started and before the post-launch save leaves no second worker,
# whether or not the launcher refuses a same-named unit (this launcher does not).
cat > "$T/launcher-live" <<'SH'
#!/usr/bin/env bash
# spy launcher with a real worker set: logs the unit, notes whether the run state already named it, starts a worker; no unit-name uniqueness
grep -q "$1" "$DIRECTOR_STATE"/runs/*.json 2>/dev/null && echo "INTENT-SAVED $1" >> "$STUB/launch.log"
echo "$1" >> "$STUB/launch.log"; echo "$1" >> "$STUB/actives"
[ -e "$STUB/killparent" ] && kill -9 "$PPID"
exit 0
SH
cat > "$T/active-set" <<'SH'
#!/usr/bin/env bash
# tri-state probe: 0 = live, 1 = dead, anything else = probe error (UNKNOWN)
[ -e "$STUB/blind" ] && exit "$(cat "$STUB/blind")"
grep -qx "$1" "$STUB/actives" 2>/dev/null
SH
chmod 755 "$T/launcher-live" "$T/active-set"
ready_a100(){ python3 - <<PY
import json,os
p=os.environ["STUB"]+"/db.json"; d=json.load(open(p)); d["A100"]["ready"]=True; json.dump(d,open(p,"w"))
PY
}
fresh 24; export DIRECTOR_LAUNCH_CMD="$T/launcher-live" DIRECTOR_ACTIVE_CMD="$T/active-set"; ready_a100
run recover
chk "R3 intent: the run state names the unit before the launcher is called" '[ "$(cnt "INTENT-SAVED director-run-ready-A100-3-a1" launch.log)" = 1 ]'
fresh 25; export DIRECTOR_LAUNCH_CMD="$T/launcher-live" DIRECTOR_ACTIVE_CMD="$T/active-set"; ready_a100
touch "$STUB/killparent"; run recover; rm "$STUB/killparent"; run recover; run recover
chk "R3/R3b crash after worker start, before the post-launch save: recovery finds the recorded unit live, one launch, one live worker" '[ "$(cnt "^director-run-ready-A100-3-a1$" launch.log)" = 1 ] && [ "$(wc -l < $STUB/actives)" = 1 ]'

# R3f: a probe error is UNKNOWN, never dead: no relaunch, no steal, and the run resumes normally once the probe answers
fresh 26; export DIRECTOR_LAUNCH_CMD="$T/launcher-live" DIRECTOR_ACTIVE_CMD="$T/active-set"; ready_a100
run recover; echo 4 > "$STUB/blind"; run recover; run recover
chk "R3f probe error (exit 4) with a healthy worker: no relaunch, one visibility decision, run state still launched" '[ "$(cnt "^director-run-ready-A100-3" launch.log)" = 1 ] && [ "$(grep -c liveness-unknown $DIRECTOR_STATE/decisions.jsonl)" = 1 ] && grep -q "\"state\": \"launched\"" $DIRECTOR_STATE/runs/ready-A100-3.json'
echo 127 > "$STUB/blind"; run recover
chk "R3f probe command missing (exit 127): still UNKNOWN, no relaunch" '[ "$(cnt "^director-run-ready-A100-3" launch.log)" = 1 ]'
rm "$STUB/blind"; run recover
chk "R3f probe answers live again: no relaunch, unknown mark cleared" '[ "$(cnt "^director-run-ready-A100-3" launch.log)" = 1 ] && ! grep -q liveness_unknown $DIRECTOR_STATE/runs/ready-A100-3.json'
: > "$STUB/actives"; run recover
chk "R3f definite dead (exit 1) after the unknown spell: relaunched once" '[ "$(cnt "^director-run-ready-A100-3" launch.log)" = 2 ]'

# real systemctl path of the same tri-state: ActiveState inactive = dead; a failing systemctl = UNKNOWN
mkdir -p "$T/fakebin"; cat > "$T/fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
[ "$2" = show ] || exit 0
[ -e "$STUB/sysfail" ] && { echo "Failed to connect to bus" >&2; exit 1; }
cat "$STUB/sysstate"
SH
chmod +x "$T/fakebin/systemctl"
fresh 27; export DIRECTOR_LAUNCH_CMD="$T/launcher-live"; unset DIRECTOR_ACTIVE_CMD; ready_a100
export PATH="$T/fakebin:$PATH"; echo active > "$STUB/sysstate"; run recover; touch "$STUB/sysfail"; run recover
chk "systemctl show failing (bus error): UNKNOWN, no relaunch" '[ "$(cnt "^director-run-ready-A100-3" launch.log)" = 1 ]'
rm "$STUB/sysfail"; echo inactive > "$STUB/sysstate"; run recover
chk "systemctl ActiveState inactive: dead, relaunched once" '[ "$(cnt "^director-run-ready-A100-3" launch.log)" = 2 ]'
PATH="${PATH#$T/fakebin:}"


# A1303 item 1: _process reads the ask with --status all, so an ask closed while the event was held ends `superseded`
# (a decision row naming status + rev) instead of looking absent. Controls: reopen, revision, unavailable, missing.
setask(){ python3 - "$@" <<'PY'
import json,os,sys
p=os.environ["STUB"]+"/db.json"; d=json.load(open(p)); a=sys.argv[1]
for kv in sys.argv[2:]:
    k,v=kv.split("=",1); d[a][k]=json.loads(v)
json.dump(d,open(p,"w"))
PY
}
export DIRECTOR_ACTIVE_CMD="$T/active"
fresh 30; ev "$M held"; touch "$STUB/hold"; run
setask A100 'status="closed"'; rm "$STUB/hold"; run; run
chk "S3 closed while held: state superseded (not canonical-unavailable)" 'grep -q "\"state\": \"superseded\"" $DIRECTOR_STATE/runs/evt-0001.json'
chk "S3 closed while held: no claim, no launch, no incident row" '[ "$(cnt "asks claim" calls.log)" = 0 ] && [ ! -e "$STUB/launch.log" ] && [ ! -s $DIRECTOR_STATE/incidents.jsonl ]'
chk "S3 closed while held: one ask-closed decision naming the status and rev; read was --status all" '[ "$(grep -c ask-closed $DIRECTOR_STATE/decisions.jsonl)" = 1 ] && grep ask-closed $DIRECTOR_STATE/decisions.jsonl | grep -q "\"status\": \"closed\"" && grep -q "^asks query --json --ids A100 --status all$" $STUB/calls.log'
fresh 31; ev "$M closed first"; setask A100 'status="closed"' 'rev=4'; run
chk "S3 closed before the first look: superseded, no claim, no launch" 'grep -q "\"state\": \"superseded\"" $DIRECTOR_STATE/runs/evt-0001.json && [ "$(cnt "asks claim" calls.log)" = 0 ] && [ ! -e "$STUB/launch.log" ]'
fresh 32; ev "$M reopen"; touch "$STUB/hold"; run
setask A100 'status="closed"'; setask A100 'status="open"' 'rev=4'; rm "$STUB/hold"; run
chk "S3 control reopened ask (closed then open, rev 4): not superseded, claimed at the new rev, launched once" '! grep -q superseded $DIRECTOR_STATE/runs/evt-0001.json && [ "$(cnt "asks claim A100 --worker director-evt-0001.c0 --by hermes --expect-rev 4" calls.log)" = 1 ] && [ "$(cnt director-run-evt-0001-a1 launch.log)" = 1 ]'
fresh 33; ev "$M revised"; touch "$STUB/hold"; run
setask A100 'rev=7' 'what="revised"'; rm "$STUB/hold"; run
chk "S3 control revised open ask (new rev): not silently superseded; claimed at the new rev" '! grep -q superseded $DIRECTOR_STATE/runs/evt-0001.json && [ "$(cnt "expect-rev 7" calls.log)" = 1 ] && [ "$(cnt director-run-evt-0001-a1 launch.log)" = 1 ]'
fresh 34; ev "$M revised and closed"; touch "$STUB/hold"; run
setask A100 'rev=9' 'status="closed"'; rm "$STUB/hold"; run
chk "S3 revised AND closed: superseded loudly (decision row carries rev 9), no launch" 'grep -q "\"state\": \"superseded\"" $DIRECTOR_STATE/runs/evt-0001.json && grep ask-closed $DIRECTOR_STATE/decisions.jsonl | grep -q "\"rev\": 9" && [ ! -e "$STUB/launch.log" ]'
fresh 35; ev "$M ledger down"; echo "bus down" > "$STUB/down"; run; run
chk "S3 control genuinely unavailable: canonical-unavailable + one incident row, no claim, no launch, never superseded" 'grep -q "\"state\": \"canonical-unavailable\"" $DIRECTOR_STATE/runs/evt-0001.json && [ "$(grep -c "\"kind\": \"canonical-read\"" $DIRECTOR_STATE/incidents.jsonl)" = 1 ] && [ "$(cnt "asks claim" calls.log)" = 0 ] && [ ! -e "$STUB/launch.log" ]'
fresh 36; ev 'DIRECTOR-ACTION ask=A777 event=evt-0777 missing'; run
chk "S3 control ask not in the ledger at all: canonical-unavailable + incident, not superseded" 'grep -q "\"state\": \"canonical-unavailable\"" $DIRECTOR_STATE/runs/evt-0777.json && grep -q "ask not found" $DIRECTOR_STATE/incidents.jsonl && [ ! -e "$STUB/launch.log" ]'

# A1303 item 2: UNKNOWN liveness is a durable, owned, actionable state in the existing incident ledger (incidents.jsonl).
# One open row per spell (run, unit, first_seen, probe error, recovery action), a changed probe error updates the same incident,
# a recovered row closes it. Nothing relaunches on unknown and no timer or cap is involved.
incq(){ python3 - "$1" <<'PY'
import json,os,sys
f=os.environ["DIRECTOR_STATE"]+"/incidents.jsonl"
rows=[json.loads(l) for l in open(f)] if os.path.exists(f) else []
r=[x for x in rows if x.get("kind")=="liveness-unknown"]
sys.exit(0 if eval(sys.argv[1]) else 1)
PY
}
fresh 40; export DIRECTOR_LAUNCH_CMD="$T/launcher-live" DIRECTOR_ACTIVE_CMD="$T/active-set"; ready_a100
run recover; echo 4 > "$STUB/blind"; run recover; run recover; run recover
chk "U unknown: exactly one open incident row for the spell (not one per tick)" 'incq "len(r)==1 and r[0][\"state\"]==\"open\""'
chk "U row names the run, unit, first-seen time, probe error, owner and recovery action" 'incq "r and r[0][\"event_id\"]==\"ready-A100-3\" and r[0][\"unit\"]==\"director-run-ready-A100-3-a1\" and r[0][\"first_seen\"] and r[0][\"rc\"]==4 and r[0][\"fault\"] and r[0][\"owner\"] and r[0][\"action\"] and r[0][\"incident_id\"]"'
chk "U unknown still never relaunches (one launch)" '[ "$(cnt "^director-run-ready-A100-3" launch.log)" = 1 ]'
echo 127 > "$STUB/blind"; run recover; run recover
chk "U probe error changes: the same incident is updated (same incident_id, new rc), not a second incident" 'incq "len(set(x[\"incident_id\"] for x in r))==1 and r[-1][\"rc\"]==127 and len(r)==2"'
rm "$STUB/blind"; run recover
chk "U probe answers: incident closed by a recovered row (same incident_id), run mark cleared" 'incq "r[-1][\"state\"]==\"recovered\" and r[-1][\"incident_id\"]==r[0][\"incident_id\"]" && ! grep -q liveness_unknown $DIRECTOR_STATE/runs/ready-A100-3.json'
run recover
chk "U recovered stays recovered: no new row on later healthy ticks" 'incq "len(r)==3"'
echo 4 > "$STUB/blind"; run recover
chk "U a second spell opens a NEW incident id" 'incq "len(set(x[\"incident_id\"] for x in r))==2 and r[-1][\"state\"]==\"open\""'
rm "$STUB/blind"; : > "$STUB/actives"; run recover
chk "U probe answers DEAD: spell closed by a recovered row, then relaunched once" 'incq "r[-1][\"state\"]==\"recovered\"" && [ "$(cnt "^director-run-ready-A100-3" launch.log)" = 2 ]'
fresh 41; export DIRECTOR_LAUNCH_CMD="$T/launcher-live"; unset DIRECTOR_ACTIVE_CMD; ready_a100
export PATH="$T/fakebin:$PATH"; echo active > "$STUB/sysstate"; run recover; touch "$STUB/sysfail"; run recover; run recover
chk "U systemctl bus error: incident row carries the scrubbed probe stderr" 'incq "len(r)==1 and \"Failed to connect to bus\" in r[0][\"stderr\"] and \"systemctl\" in r[0][\"command\"]"'
PATH="${PATH#$T/fakebin:}"

# DIRECTOR_LIVE_HOME_FOR_TEST controls (round 3): the seam is ADDITIVE (only where the scratch root lives) and never moves the protections off the real passwd home.
# Each scenario loads the consumer with a simulated passwd home (writable W or read-only R) and prints PW_HOME / forbidden_paths / scratch_root / sandbox_props / check_overrides.
cat > "$T/seamprobe.py" <<'PY'
import importlib.machinery as m, importlib.util as u, json, os, pwd, sys
pw = sys.argv[2]
class E: pass
def fake(uid):
    e = E(); e.pw_dir = pw; return e
pwd.getpwuid = fake
l = m.SourceFileLoader("dec", sys.argv[1]); sp = u.spec_from_loader("dec", l); x = u.module_from_spec(sp); l.exec_module(x)
v = {"DIRECTOR_ISOLATION": "1", "DIRECTOR_SCRATCH": os.path.join(x.scratch_root(), "u"), "DIRECTOR_STATE": os.path.join(x.scratch_root(), "u", "st"), "HOME": os.path.join(x.scratch_root(), "u", "h")}
print(json.dumps({"pw": x.PW_HOME, "forbidden": x.forbidden_paths(), "root": x.scratch_root(), "props": x.sandbox_props(v), "bad": x.check_overrides(), "seam": x.SEAM_HOME}, sort_keys=True))
PY
sd="$T/seam"; mkdir -p "$sd/W" "$sd/R" "$sd/F/home/.cache/director-scratch/ok" "$sd/F/tmp" "$sd/G/tmp" "$sd/other"; chmod 555 "$sd/R"
printf '#!/bin/sh\nexit 0\n' > "$sd/F/home/outside.sh"; printf '#!/bin/sh\nexit 0\n' > "$sd/F/home/.cache/director-scratch/ok/in.sh"; chmod 755 "$sd/F/home" "$sd/F/home/.cache/director-scratch/ok" "$sd/F/home/outside.sh" "$sd/F/home/.cache/director-scratch/ok/in.sh"
sp() { local pw=$1; shift; env -i PATH="$PATH" "$@" python3 -I "$T/seamprobe.py" "$C" "$pw" 2>"$T/sp.err"; }
SEAMV="HOME=$sd/F/home TMPDIR=$sd/F/tmp DIRECTOR_TEST_MODE=1 DIRECTOR_LIVE_HOME_FOR_TEST=$sd/F/home"
unsetv="$(sp "$sd/W" HOME="$sd/F/home" TMPDIR="$sd/F/tmp")"
chk "V1 (a) writable passwd home + HOME=fixture + MODE=1 + seam set: ignored, PW_HOME/forbidden/scratch/props/check_overrides identical to unset" '[ -n "$unsetv" ] && [ "$(sp "$sd/W" $SEAMV)" = "$unsetv" ]'
unsetR="$(sp "$sd/R" HOME="$sd/F/home" TMPDIR="$sd/F/tmp")"
seamR="$(sp "$sd/R" $SEAMV)"
chk "V2 read-only passwd home + all four conditions: seam active (scratch root under the fixture HOME) and PW_HOME unchanged" 'python3 -I -c "import json,sys,os;a=json.loads(sys.argv[1]);b=json.loads(sys.argv[2]);r=os.path.realpath(sys.argv[3]);assert a[\"seam\"]==None and b[\"seam\"]==os.path.realpath(sys.argv[4]);assert a[\"pw\"]==b[\"pw\"]==r and b[\"root\"]==os.path.join(os.path.realpath(sys.argv[4]),\".cache/director-scratch\")" "$unsetR" "$seamR" "$sd/R" "$sd/F/home"'
chk "V3 (b) the real passwd home and its credential dirs stay in forbidden_paths, and the sandbox masks it, with the seam active and inactive" 'python3 -I -c "import json,sys,os;r=os.path.realpath(sys.argv[3]);f=os.path.realpath(sys.argv[4])
for j in (sys.argv[1],sys.argv[2]):
    d=json.loads(j);assert r in d[\"forbidden\"] and os.path.join(r,\".ssh\") in d[\"forbidden\"] and os.path.join(r,\".config\") in d[\"forbidden\"]
    assert any(p.startswith(\"TemporaryFileSystem=\"+r+\":\") for p in d[\"props\"]) and f not in d[\"forbidden\"]" "$unsetR" "$seamR" "$sd/R" "$sd/F/home"'
inert() {  # inert <label> <baseline vars> <seam vars>: with the seam variables set the output must equal the same environment without them
  local lbl=$1 base=$2 vars=$3
  chk "V4 known-bad ($lbl): seam inert, output identical to unset" '[ -n "$(sp "$sd/R" $base)" ] && [ "$(sp "$sd/R" $vars)" = "$(sp "$sd/R" $base)" ]'
}
F=$sd/F
inert "no marker" "HOME=$F/home TMPDIR=$F/tmp" "HOME=$F/home TMPDIR=$F/tmp DIRECTOR_LIVE_HOME_FOR_TEST=$F/home"
inert "seam != HOME" "HOME=$F/home TMPDIR=$F/tmp" "HOME=$F/home TMPDIR=$F/tmp DIRECTOR_TEST_MODE=1 DIRECTOR_LIVE_HOME_FOR_TEST=$sd/other"
inert "TMPDIR=/tmp" "HOME=$F/home TMPDIR=/tmp" "HOME=$F/home TMPDIR=/tmp DIRECTOR_TEST_MODE=1 DIRECTOR_LIVE_HOME_FOR_TEST=$F/home"
inert "HOME outside the runner scratch" "HOME=$F/home TMPDIR=$sd/G/tmp" "HOME=$F/home TMPDIR=$sd/G/tmp DIRECTOR_TEST_MODE=1 DIRECTOR_LIVE_HOME_FOR_TEST=$F/home"
inert "no TMPDIR" "HOME=$F/home" "HOME=$F/home DIRECTOR_TEST_MODE=1 DIRECTOR_LIVE_HOME_FOR_TEST=$F/home"
chk "V5 (c) a launcher outside the authorized scratch is refused with the seam active; one under it is not flagged" 'python3 -I -c "import json,sys;d=json.loads(sys.argv[1]);assert d[\"bad\"]==[]" "$(sp "$sd/R" $SEAMV DIRECTOR_ISOLATION=1 DIRECTOR_LAUNCH_CMD="$sd/F/home/.cache/director-scratch/ok/in.sh")" && python3 -I -c "import json,sys;d=json.loads(sys.argv[1]);assert d[\"bad\"]==[\"DIRECTOR_LAUNCH_CMD\"],d" "$(sp "$sd/R" $SEAMV DIRECTOR_ISOLATION=1 DIRECTOR_LAUNCH_CMD="$sd/F/home/outside.sh")"'
chk "V6 (c) the same outside launcher is refused when the seam is inert (writable passwd home)" 'python3 -I -c "import json,sys;d=json.loads(sys.argv[1]);assert d[\"bad\"]==[\"DIRECTOR_LAUNCH_CMD\"],d" "$(sp "$sd/W" $SEAMV DIRECTOR_ISOLATION=1 DIRECTOR_LAUNCH_CMD="$sd/F/home/.cache/director-scratch/ok/in.sh")"'

[ "$fails" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES: $fails"; exit 1; }
