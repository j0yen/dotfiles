#!/usr/bin/env python3
"""followup-eval: the one evaluator of open obligations (ledger ask A1346, repair of A1307).

  followup-eval.py eval   --seat S   every open obligation with its disposition (read-only)
  followup-eval.py new    --seat S   the actionable ones whose fingerprint was never delivered: persisted atomically, queued in the outbox
  followup-eval.py emit   --seat S --id I --rev R --kind K --fp F --detail D   persist ONE obligation through the same fingerprint file, flock and outbox as new
                           (exit 2 missing/invalid args, JSON error on stderr; exit 3 state unwritable, visible error)
  followup-eval.py suggestion --seat S --id I --rev R [--owner O --due D]   stdin = a final message; a suggestion with no owner + due is a defect: persisted as kind suggestion-only
                           through emit's store (exit 1 flagged, 0 clean; repeat of the same text is deduped)
  followup-eval.py resolve --id I --rev R --fp H --approval N [--check]   typed approval of ONE suggestion-only outbox entry: H = sha1(fp)[:12] from its bell line;
                           ok only when id + rev + fp match an entry that is the newest rev for that id and is unresolved; ok marks it resolved (exit 0 ok|already, 1 mismatch|stale)
  followup-eval.py reason            stdin obligations (jsonl) -> the one-line block text
  followup-eval.py replay            deliver queued outbox entries; mark delivered on rc 0 only

Disposition per obligation: verified | claimed | blocked | ready | overdue-ack | stale-worker.
  verified     acceptance verdict PASS on the row
  claimed      live claim: worker/session alive, lease unexpired, claim revision equals row revision
  blocked      structured blocker {owner, dependency, next_check > now}, or an open dependency ask that has an owner; an expired next_check stays
               blocked but is actionable (kind blocker-expired)
  ready        unclaimed and runnable: overdue with nothing accounting for it, or every dependency ask has left the open set
  overdue-ack  overdue with only a prose waits-on / PID / ACK (not a disposition), or an unreadable due
  stale-worker claim whose worker or session is dead, lease expired, or taken at an older revision
Actionable = ready | overdue-ack | stale-worker | expired blocker | verifier-pending. A fingerprint (id|rev|disposition|kind|next_check) is delivered once;
a new id, a changed revision, a changed disposition or a lapsed next_check is a new fingerprint. State: $FOLLOWUP_STATE_DIR/{fingerprints.json,outbox.jsonl,lock}
(one flock serialises check, outbox append, fingerprint write and replay; files are replaced by rename).
--nowait (new, suggestion, emit, replay): try the store lock once, never wait (the Stop hook's synchronous path, rv6 F6-3). new prints {"locked":true,"new":[]} and writes
nothing; the others exit 75 having written nothing, so the caller retries blocking and detached (suggestion) or leaves it to the durable consumer (replay).
Env: WM_ASKS_BIN FOLLOWUP_STATE_DIR FOLLOWUP_OUTBOX FOLLOWUP_DELIVER_CMD FOLLOWUP_WORKER_ALIVE_CMD FOLLOWUP_NOW.
"""
import argparse, base64, datetime, fcntl, hashlib, html, json, os, re, subprocess, sys, unicodedata, urllib.parse
import signal, time

KNOWN = ("rb", "r7", "ctl", "aide")
PROSE = re.compile(r"waits-on=|\bPID\b|\bACK\b", re.I)


def state_dir():
    return os.environ.get("FOLLOWUP_STATE_DIR") or os.path.expanduser("~/.local/state/followup-loop")


def now_min():
    v = os.environ.get("FOLLOWUP_NOW")
    if v:
        return datetime.datetime.fromisoformat(v.replace(" ", "T")[:16]).strftime("%Y-%m-%dT%H:%M")
    return datetime.datetime.now().strftime("%Y-%m-%dT%H:%M")


def ts(v):
    if isinstance(v, str) and re.match(r"^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}", v):
        return v[:16].replace(" ", "T")
    return ""


_ALIVE = {}


def alive(w):
    """Worker liveness, probed once per distinct handle per run (same answer for every claim the handle holds; fewer tmux/pgrep forks on a large ledger)."""
    if w not in _ALIVE:
        _ALIVE[w] = _alive(w)
    return _ALIVE[w]


def _alive(w):
    if not w:
        return False
    cmd = os.environ.get("FOLLOWUP_WORKER_ALIVE_CMD")
    if cmd:
        return subprocess.run([cmd, w], capture_output=True).returncode == 0
    # canonical handle form seat:<session-prefix> (wm-asks asks claim --worker ctl:42a49890): live when the bare token names a tmux session or a running process
    for tok in dict.fromkeys([w, w.split(":", 1)[-1]]):
        if len(tok) < 4:
            continue
        for probe in (["tmux", "has-session", "-t", tok], ["pgrep", "-f", "--", tok]):
            try:
                r = subprocess.run(probe, capture_output=True, text=True)
            except OSError:   # probe binary absent on this host (e.g. no tmux on ryzen7): treat as not live by that probe
                continue
            if r.returncode != 0:
                continue
            if probe[0] == "pgrep":
                # pgrep -f matches any argv containing the token, including this evaluator's own ancestors (a shell whose command line names the token): those never count
                pids = {int(x) for x in r.stdout.split() if x.isdigit()} - _ancestors(tok)
                if not pids:
                    continue
            return True
    return False


_WORKER_COMM = "claude"   # the one ancestor a handle can name: the claimed session's claude process (exact comm, never a prefix such as claude-* or tmux-*)
_SESSION_FLAGS = ("--resume", "--session-id")


def _names_session(pid, tok):
    """True when /proc/<pid>/cmdline passes tok as its session argument: the element after --resume / --session-id, or the value of
    --resume=<v> / --session-id=<v>, starts with tok. The token in a prompt or any other argument does not count; a read failure is False."""
    try:
        argv = open("/proc/%d/cmdline" % pid, "rb").read().decode("utf-8", "replace").split("\0")
    except OSError:
        return False
    for i, a in enumerate(argv):
        flag, eq, val = a.partition("=")
        if flag in _SESSION_FLAGS and (val if eq else (argv[i + 1] if i + 1 < len(argv) else "")).startswith(tok):
            return True
    return False


def _ancestors(tok):
    """Pids of the evaluator's own invocation chain (itself, hook shells, wrappers) whose command lines may name the token: dropped from a pgrep match.
    The one ancestor kept is the claimed worker itself, comm exactly claude with tok as its session argument: when the evaluator runs inside the claimed
    session (Stop hook, owed-now, in-session eval) that process IS the live worker (A1307 rev 13: the handle ctl:<sid> read dead from inside the ctl
    session, live from any other). Every other ancestor is dropped, the tmux server included: its argv is its startup command line, stale for the
    server's whole life, and a session named by the handle is already found by tmux has-session (A1307 fix1: F1, F2)."""
    out, seen, pid = {os.getpid()}, {os.getpid()}, os.getppid()
    while pid > 1 and pid not in seen:
        seen.add(pid)
        try:
            stat = open("/proc/%d/stat" % pid).read()
            comm = stat[stat.index("(") + 1:stat.rindex(")")]
            ppid = int(stat.rsplit(")", 1)[1].split()[1])
        except (OSError, ValueError, IndexError):
            break
        if not (comm == _WORKER_COMM and _names_session(pid, tok)):
            out.add(pid)
        pid = ppid
    return out


# stderr_hint redaction: every pattern is anchored at a token/run start (lookbehind) and takes its run atomically (lookahead capture), so each character is
# scanned a bounded number of times: cost is linear in the line, with no backtracking over a shared run (F5-2). Decoding is bounded (F5-1).
_KW = r"bearer|basic|authorization|token|key|password|passwd|secret|pass|pwd|cred|auth|session|jwt"
_KW_END = r"bearer|basic|authorization|token|key|password|passwd|secret"
_VALUE = r"(?:(?:basic|bearer)\s+)?(?:\"[^\"]*\"?|'[^']*'?|\S+)"
_NAME_EQ = re.compile(r"(?i)(?<![\w-])(?=[\w-]*?(?:" + _KW + r"))(?=([\w-]+))\1\\*[\"']?\s*[=:]\s*" + _VALUE)   # \\* = JSON-in-JSON escaped quote before the separator (F6-5)
_NAME_SP = re.compile(r"(?i)(?<!\w)(?=\w*?(?:" + _KW_END + r")(?!\w))(?=(\w+))\1(?:\s+|\+)" + _VALUE)   # \+ = form-encoded space (F6-5)
_B64 = re.compile(r"(?<![A-Za-z0-9+/_=-])[A-Za-z0-9+/_-]{8,}={0,2}")
_KW_FIRST = re.compile(r"(?i)" + _KW)
_KW_END_AT = re.compile(r"(?i)(?:" + _KW_END + r")$")
_QUERY = re.compile(r"(?i)([?&])([\w.-]*)=[^&\s]*")
_QUERY_KW = re.compile(r"(?i)token|key|secret|pass|pwd|sig|auth|cred|code|session|sid|jwt|otp|ticket|nonce|bearer")
_ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b[@-Z\\-_]")   # CSI / two-byte escape sequences inside a name must not split it (F7-7); linear: the three classes are disjoint
_JPAIR = re.compile(r'(?i)("(?:name|key)"\s*:\s*"([^"]{0,200})"\s*,\s*"value"\s*:\s*)"[^"]*"')   # {"name":"api_token","value":"V"} (F7-7)
_JPAIR_R = re.compile(r'(?i)("value"\s*:\s*)"[^"]*"(\s*,\s*"(?:name|key)"\s*:\s*"([^"]{0,200})")')
# look-alike letters (Cyrillic / Greek) folded to Latin so a homoglyph-spelled credential name still matches (F7-7). A small fixed table, not a full confusables map: other scripts stay a named residual.
_CONF = str.maketrans({"\u0430": "a", "\u0441": "c", "\u0435": "e", "\u043e": "o", "\u0440": "p", "\u0445": "x", "\u0443": "y", "\u0456": "i", "\u0458": "j", "\u0455": "s",
                       "\u0501": "d", "\u051b": "q", "\u051d": "w", "\u04bb": "h", "\u04cf": "l", "\u0410": "A", "\u0412": "B", "\u0415": "E", "\u041a": "K", "\u041c": "M",
                       "\u041d": "H", "\u041e": "O", "\u0420": "P", "\u0421": "C", "\u0422": "T", "\u0425": "X", "\u03bf": "o", "\u03bd": "v", "\u03b9": "i", "\u03b1": "a",
                       "\u03c1": "p", "\u03ba": "k", "\u03c4": "t", "\u03c5": "u", "\u03c7": "x"})
_ESC = re.compile(r"\\u([0-9A-Fa-f]{4})|\\x([0-9A-Fa-f]{2})|\\U([0-9A-Fa-f]{8})")


def _name_eq(m):
    run = m.group(1)
    k = _KW_FIRST.search(run)
    return run[:k.end()] + "=<redacted>"


def _name_sp(m):
    run = m.group(1)
    k = _KW_END_AT.search(run)
    return run[:k.end()] + "=<redacted>"


def _query(m):
    return m.group(0) if not _QUERY_KW.search(m.group(2)) else m.group(1) + m.group(2) + "=<redacted>"


def _esc(m):
    n = int(m.group(1) or m.group(2) or m.group(3), 16)
    return chr(n) if n < 0xD800 or 0xE000 <= n <= 0x10FFFF else "\ufffd"


def _b64(m):
    """A base64 / base64url run that decodes to a credential-name assignment (token=..., password: ...) is redacted whole (F6-5); one decode and one linear search per run."""
    run = m.group(0).rstrip("=")
    try:
        t = base64.b64decode(run.replace("-", "+").replace("_", "/") + "=" * (-len(run) % 4)).decode("utf-8", "replace")
    except ValueError:
        return m.group(0)
    return "<redacted>" if (_NAME_EQ.search(t) or _NAME_SP.search(t)) else m.group(0)


def _jpair(m):
    return m.group(1) + '"<redacted>"' if _KW_FIRST.search(m.group(2)) else m.group(0)


def _jpair_r(m):
    return m.group(1) + '"<redacted>"' + m.group(2) if _KW_FIRST.search(m.group(3)) else m.group(0)


def _fold(t):
    """NFKD with combining marks dropped (e + U+0301 -> e), look-alike letters folded, recomposed (NFC, so Hangul survives). Chunked: stops once 20000 characters exist, so a
    run of characters that expand (U+FDFA = 18) costs a bounded amount whatever the line length (F7-7: the NFKC expansion control was sized below its worst case)."""
    out, n = [], 0
    for i in range(0, len(t), 1000):
        c = unicodedata.normalize("NFC", "".join(ch for ch in unicodedata.normalize("NFKD", t[i:i + 1000]) if not unicodedata.combining(ch))).translate(_CONF)
        out.append(c); n += len(c)
        if n >= 20000:
            break
    return "".join(out)


def _printable(line):
    return "".join(c if c.isprintable() else (" " if c == "\t" else "") for c in line)


def _decoded(line):
    """Bounded decoding: at most 3 passes of HTML entity / percent / \\u / \\x unescape plus NFKC (full-width letters), each pass linear and capped at 20000 chars
    (NFKC can expand). None when the text is still changing after the last pass (deeply nested encoding): the caller withholds it rather than guess."""
    def one(t):
        return _printable(_fold(_ESC.sub(_esc, urllib.parse.unquote(html.unescape(t), errors="replace"))))[:20000]
    for _ in range(3):
        d = one(line)
        if d == line:
            return line
        line = d
    d = one(line)
    return line if d == line else None


def stderr_hint(text):
    """Advisory first stderr line of a failed ledger query: control chars dropped, percent/\\u-escaped names decoded (bounded), secret-shaped runs redacted by
    linear-time patterns, 160 chars max. Text only: never changes the fail-closed verdict."""
    for line in (text or "").splitlines():
        line = _printable(_ANSI.sub("", line)).strip()[:20000]
        if not line:
            continue
        line = _decoded(line)
        if line is None:
            return "<encoded text withheld>"
        line = re.sub(r"://[^/@\s]+@", "://<redacted>@", line)
        line = _QUERY.sub(_query, line)
        line = re.sub(r"(?i)\b(set-cookie|cookie)\s*[=:].*$", r"\1=<redacted>", line)
        line = re.sub(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*$", "-----BEGIN PRIVATE KEY-----<redacted>", line)
        line = re.sub(r"(?<![\w-])(ssh-[a-z0-9]+|ecdsa-sha2-[\w-]+)\s+\S+", r"\1 <redacted>", line)
        line = _JPAIR.sub(_jpair, line)
        line = _JPAIR_R.sub(_jpair_r, line)
        line = _NAME_EQ.sub(_name_eq, line)
        line = _NAME_SP.sub(_name_sp, line)
        line = re.sub(r"(?<![\w-])eyJ[\w-]*\.[\w-]+(?:\.[\w-]*)?", "<redacted>", line)
        line = _B64.sub(_b64, line)
        line = re.sub(r"(?<!\S)(-u|--user|--proxy-user)(?:\s+|=)[^\s:]*:\S*", r"\1 <redacted>", line)
        line = re.sub(r"(?<!\S)-p(?=\S)\S+", "-p<redacted>", line)
        line = re.sub(r"(?<![\w.+-])[\w.+-]+@[\w-]+(?:\.[\w-]+)+", "<redacted-email>", line)
        line = re.sub(r"\b(sk-|ghp_|gho_|xox)[A-Za-z0-9_-]+|\b[A-Za-z0-9+/_=-]{32,}", "<redacted>", line)
        return line[:160]
    return ""


def read_ledger():
    bin_ = os.environ.get("WM_ASKS_BIN", "wm-asks")
    try:
        p = subprocess.run([bin_, "asks", "query", "--status", "open", "--json"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=20)
    except (OSError, subprocess.TimeoutExpired) as e:
        return None, "ledger command failed: %s" % type(e).__name__
    if p.returncode != 0:
        hint = stderr_hint(p.stderr)
        return None, "ledger query exit %d%s" % (p.returncode, ": " + hint if hint else "")
    try:
        rows = json.loads(p.stdout)
    except ValueError:
        return None, "malformed ledger output"
    if not isinstance(rows, list) or not all(isinstance(r, dict) and isinstance(r.get("ask_id"), str) for r in rows):
        return None, "malformed ledger output"
    return rows, ""


def evaluate(seat, rows, now):
    owners = ("ctl", "aide") if seat in ("ctl", "aide") else (seat,)
    catchall = seat in ("ctl", "aide")
    open_ids = {r["ask_id"]: r for r in rows}
    out = []
    for r in rows:
        owner = str(r.get("owner") or "")
        if not (owner in owners or (catchall and owner not in KNOWN)):
            continue
        rid, rev = r["ask_id"], r.get("rev", 0)
        due = ts(r.get("due"))
        note = " (owner empty: assign an owner)" if not owner else ("" if owner in KNOWN else " (owner %s is not a known seat: reassign)" % owner)
        cw, _, stamp = str(r.get("claim") or "").partition("@")
        lease = str(r.get("claim_lease") or "")  # the @stamp in claim is the claim time, never a lease expiry
        ck = str(r.get("claim_session") or "") or cw
        acc = r.get("acceptance") if isinstance(r.get("acceptance"), dict) else {}
        verdict = str(acc.get("verdict") or "")
        if not verdict and str(r.get("accept_result") or "") == "PASS" and r.get("accept_current") is True and r.get("verdict_row"):
            verdict = "PASS"  # flat canonical shape: current PASS backed by a verifier verdict row; file-only PASS (no verdict_row) or a stale accept_current=false never counts
        waits = r.get("waits_on") if isinstance(r.get("waits_on"), list) else []
        live_nc, lapsed = [], ""
        for w in waits:
            if isinstance(w, dict):
                nc = ts(w.get("next_check"))
                if str(w.get("owner") or "") and str(w.get("dependency") or "") and nc:
                    (live_nc if nc > now else []).append(nc)
                    if nc <= now:
                        lapsed = max(lapsed, nc)
            elif isinstance(w, str) and w in open_ids:
                d = open_ids[w]
                if str(d.get("owner") or "") and ts(d.get("due")) > now:
                    live_nc.append(ts(d.get("due")))
        dep_ids = [w for w in waits if isinstance(w, str)]
        deps_cleared = bool(dep_ids) and not any(w in open_ids for w in dep_ids)

        def mk(disp, kind, detail, actionable, nc=""):
            return {"id": rid, "rev": rev, "disposition": disp, "kind": kind, "owner": owner, "next_check": nc, "due": due,
                    "detail": detail, "actionable": actionable, "fp": "%s|%s|%s|%s|%s" % (rid, rev, disp, kind, nc)}

        if r.get("verifier_required") is True and r.get("ending") is True and verdict != "PASS":
            out.append(mk("blocked", "verifier-pending", "ending action on a verifier-required row without a PASS acceptance (verdict: %s)" % (verdict or "none"), True)); continue
        if verdict == "PASS":
            out.append(mk("verified", "accepted", "PASS acceptance recorded", False)); continue
        if cw:
            if ck and not alive(ck):
                out.append(mk("stale-worker", "dead-worker", "claim by %s is stale (worker or session dead or gone)" % ck, True)); continue
            if ts(lease) and ts(lease) <= now:
                out.append(mk("stale-worker", "lease-expired", "claim lease %s expired" % ts(lease), True)); continue
            if r.get("claim_rev") is not None and r.get("claim_rev") != rev:
                out.append(mk("stale-worker", "stale-revision", "claim taken at task revision %s, row is at revision %s" % (r.get("claim_rev"), rev), True)); continue
            out.append(mk("claimed", "live-claim", "live claim by %s" % ck, False)); continue
        if not due:
            out.append(mk("overdue-ack", "bad-due", "due unreadable" + note, True)); continue
        if live_nc:
            out.append(mk("blocked", "structured-blocker", "blocked until %s" % min(live_nc), False, min(live_nc))); continue
        if lapsed:
            out.append(mk("blocked", "blocker-expired", "structured blocker next_check %s passed" % lapsed, True, lapsed)); continue
        if deps_cleared:
            out.append(mk("ready", "dependency-cleared", "every dependency (%s) left the open set; dispatch it" % ",".join(dep_ids), True)); continue
        if dep_ids:
            out.append(mk("blocked", "dependency-open", "waiting on open dependency %s" % ",".join(dep_ids), False)); continue
        if due > now:
            continue
        if PROSE.search(str(r.get("what") or "")):
            out.append(mk("overdue-ack", "prose-waits-on", "overdue since %s with only a prose waits-on / PID / ACK; record a live claim (wm-asks asks claim) or append waits-on=row:<open-ask-id> naming an open dependency ask (wm-asks asks update %s --by ctl --expect-rev %s --append waits-on=row:<id>)%s" % (due, rid, rev, note), True)); continue
        out.append(mk("ready", "overdue", "overdue since %s, no live claim and no open dependency; claim it, or append waits-on=row:<open-ask-id> (wm-asks asks update %s --by ctl --expect-rev %s --append waits-on=row:<id>)%s" % (due, rid, rev, note), True))
    return out


def read_followups(seat):
    """Overdue or escalated wm-decide follow-up ids owed by the seat, as correction-owed obligations. A missing binary, timeout or bad JSON yields none."""
    bin_ = os.environ.get("WM_DECIDE_BIN", "wm-decide")
    try:
        p = subprocess.run(["timeout", os.environ.get("WM_FOLLOWUPS_TIMEOUT", "8"), bin_, "followups", "--json", "--agent", seat],
                           capture_output=True, text=True, timeout=30)
        if p.returncode != 0:
            return []
        ids = json.loads(p.stdout).get("ids")
    except (OSError, subprocess.TimeoutExpired, ValueError, AttributeError):
        return []
    out = []
    for i in ids if isinstance(ids, list) else []:
        if not isinstance(i, dict) or i.get("state") not in ("overdue", "escalated") or not isinstance(i.get("id"), str):
            continue
        age = i.get("age_h")
        out.append({"id": i["id"], "rev": 0, "disposition": "overdue-ack", "kind": "correction-owed", "owner": seat, "next_check": "", "due": "",
                    "detail": "correction owed on verdict row %s (%s, %s h)" % (i["id"], i["state"], age if age is not None else "?"),
                    "actionable": True, "fp": "%s|wmdecide|%s" % (i["id"], i["state"])})
    return out


def read_nodest_unowned():
    """nodest_unowned outbox markers (followup-deliver.sh: wm-asks asks query / asks add failed) with no later nodest_owned / nodest_settled for the same key, older than NODEST_UNOWNED_MIN minutes."""
    recs, done = [], set()
    try:
        for line in open(outbox_path(state_dir()), encoding="utf-8", errors="replace"):
            try:
                r = json.loads(line)
            except ValueError:
                continue
            if isinstance(r, dict) and r.get("key"):
                if r.get("nodest_unowned") is True:
                    recs.append(r)
                elif r.get("nodest_owned") is True or r.get("nodest_settled") is True:
                    done.add(r["key"])
    except OSError:
        return []
    out, lim = [], int(os.environ.get("NODEST_UNOWNED_MIN", "10"))
    for r in recs:
        try:
            age = (datetime.datetime.now().astimezone() - datetime.datetime.fromisoformat(r["ts"])).total_seconds() / 60
        except (KeyError, ValueError, TypeError):
            age = lim
        if r["key"] in done or age < lim:
            continue
        out.append({"id": str(r.get("id")), "rev": r.get("rev", 0), "disposition": "blocked", "kind": "nodest-unowned", "owner": r.get("seat", ""), "next_check": "", "due": "",
                    "detail": "seat bell failed and wm-asks could not create the owning row (key %s); restore wm-asks, then replay" % r["key"], "actionable": True,
                    "fp": "%s|nodest-unowned|%s" % (r["key"], r.get("ts"))})
    return out


NEXT = {
    "correction-owed": "record the applying row for the verdict (wm-decide record/verdict) or a MOOT row naming why",
    "dead-worker": "re-dispatch the work, then re-claim with a live worker handle (wm-asks asks claim <id> --worker <tmux-session|pid-token>)",
    "lease-expired": "re-dispatch the work, then re-claim with a live worker handle (wm-asks asks claim <id> --worker <tmux-session|pid-token>)",
    "stale-revision": "re-claim at the current revision (wm-asks asks claim <id> --worker <live worker>)",
    "verifier-pending": "run the required verifier and record a PASS acceptance before the ending action",
    "nodest-unowned": "restore wm-asks (wm-asks asks query --json works), then run followup-eval.py replay so the owning row is created",
    "ledger-unreadable": "repair the canonical ledger query (wm-asks asks query --status open --json)",
    "dependency-cleared": "dispatch it to a worker now (wm-asks asks claim <id> --worker <live worker>)",
}


def reason(new):
    parts = ["%s [%s/%s] %s -> next: %s" % (n["id"], n["disposition"], n["kind"], n["detail"],
             NEXT.get(n["kind"], "claim it with a live worker, append waits-on=row:<open-ask-id> for an open dependency ask, or resolve it with a PASS acceptance")) for n in new[:5]]
    return "FOLLOW-UP ACTION REQUIRED (escalated once, queued in the outbox; an unchanged id is not recited): " + "; ".join(parts) + (" and %d more" % (len(new) - 5) if len(new) > 5 else "")


def atomic_write(path, text):
    tmp = "%s.tmp.%d" % (path, os.getpid())
    with open(tmp, "w") as f:
        f.write(text); f.flush(); os.fsync(f.fileno())
    os.replace(tmp, path)


class StoreBusy(Exception):
    """--nowait and another process holds the store lock (rv6 F6-3): the caller reports contention instead of waiting."""


NOWAIT = False


def locked(sd):
    os.makedirs(sd, exist_ok=True)
    fh = open(os.path.join(sd, "lock"), "w")
    try:
        fcntl.flock(fh, fcntl.LOCK_EX | (fcntl.LOCK_NB if NOWAIT else 0))   # a try, not a timeout: nothing is written when the lock is busy
    except BlockingIOError:
        fh.close(); raise StoreBusy()
    return fh


def outbox_path(sd):
    return os.environ.get("FOLLOWUP_OUTBOX") or os.path.join(sd, "outbox.jsonl")


def superseded_ids(ob):
    """Exact (id, rev, fp, entry ts) identities recorded in the reviewed sidecar next to the outbox (followup-outbox-reconcile.py --apply); replay never delivers these."""
    side = (ob[:-6] if ob.endswith(".jsonl") else ob) + ".superseded.jsonl"
    out = set()
    try:
        for line in open(side, encoding="utf-8", errors="replace"):
            try:
                r = json.loads(line)
                out.add((str(r["id"]), str(r.get("rev", 0)), str(r["fp"]), str(r.get("entry_ts"))))
            except (ValueError, KeyError, TypeError):
                pass
    except OSError:
        pass
    return out


def cmd_new(seat):
    sd = state_dir(); fh = locked(sd)
    rows, why = read_ledger()
    if rows is None:
        obl = [{"id": "LEDGER", "rev": 0, "disposition": "blocked", "kind": "ledger-unreadable", "owner": "", "next_check": "", "due": "",
                "detail": "ledger malformed or unreadable: " + why, "actionable": True, "fp": "LEDGER|0|ledger-unreadable|" + why}]
    else:
        obl = [d for d in evaluate(seat, rows, now_min()) if d["actionable"]]
    obl += read_followups(seat)
    fp_path = os.path.join(sd, "fingerprints.json")
    try:
        seen = json.load(open(fp_path))
        if not isinstance(seen, dict):
            seen = {}
    except (OSError, ValueError):
        seen = {}
    new, stamp, lines = [], datetime.datetime.now().astimezone().isoformat(timespec="seconds"), []
    for o in obl:
        if o["fp"] in seen:
            continue
        seen[o["fp"]] = stamp   # recorded in memory only: the file is written once after the outbox (F7-5: one rewrite per run, not one per obligation = quadratic at 1,000 rows)
        lines.append(json.dumps(dict(o, seat=seat, ts=stamp, delivered=False), separators=(",", ":")) + "\n")
        new.append(o)
    if new:
        with open(outbox_path(sd), "a") as ob:   # outbox first: a failed write leaves the fingerprints unrecorded, so the next run re-escalates
            ob.write("".join(lines))
        atomic_write(fp_path, json.dumps(seen, sort_keys=True))
    fh.close()
    print(json.dumps({"new": new, "reason": reason(new) if new else "", "error": why or None}))


def die(code, msg):
    print(json.dumps({"error": msg}), file=sys.stderr)
    sys.exit(code)


def cmd_emit(a):
    missing = [n for n in ("seat", "id", "rev", "kind", "fp", "detail") if getattr(a, n) in (None, "")]
    if missing:
        die(2, "emit missing required args: " + ",".join("--" + m for m in missing))
    try:
        rev = int(a.rev)
    except ValueError:
        die(2, "emit --rev must be an integer")
    o = {"id": a.id, "rev": rev, "disposition": "ready", "kind": a.kind, "owner": a.seat, "next_check": "", "due": "",
         "detail": a.detail, "actionable": True, "fp": a.fp}
    emitted, deduped = persist(o, a.seat)
    print(json.dumps({"emitted": emitted, "deduped": deduped}))


def persist(o, seat):
    """Write one obligation through the shared fingerprint file, flock and outbox. Returns (emitted, deduped); exit 3 when the state is unwritable."""
    try:
        sd = state_dir(); fh = locked(sd)
        fp_path = os.path.join(sd, "fingerprints.json")
        try:
            seen = json.load(open(fp_path))
            if not isinstance(seen, dict):
                seen = {}
        except (OSError, ValueError):
            seen = {}
        if o["fp"] in seen:
            fh.close()
            return False, True
        stamp = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
        with open(outbox_path(sd), "a") as ob:   # outbox first, as in new
            ob.write(json.dumps(dict(o, seat=seat, ts=stamp, delivered=False), separators=(",", ":")) + "\n")
        seen[o["fp"]] = stamp
        atomic_write(fp_path, json.dumps(seen, sort_keys=True))
        fh.close()
    except OSError as e:
        die(3, "emit state unwritable: %s" % (e.strerror or type(e).__name__))
    return True, False


SUGGEST = re.compile(r"\b(i\s+(would\s+)?(recommend|suggest|propose)|we\s+should|you\s+should|should\s+(probably\s+)?be|next\s+step\s+(would|is|should)|consider\s+(adding|moving|making|using)|worth\s+(adding|doing|fixing))", re.I)


def cmd_suggestion(a):
    """Adapter over emit: a final message (stdin) that suggests work with no owned next action (--owner and a readable --due) is a defect.
    The defect is persisted as kind suggestion-only through persist(), fingerprint = id|rev|kind|sha1(normalised text). Exit 1 = flagged, 0 = clean."""
    missing = [n for n in ("seat", "id", "rev") if getattr(a, n) in (None, "")]
    if missing:
        die(2, "suggestion missing required args: " + ",".join("--" + m for m in missing))
    text = " ".join(sys.stdin.read().split())
    owned = bool(a.owner) and bool(ts(a.due))
    if not SUGGEST.search(text) or owned:
        print(json.dumps({"flagged": False})); return
    fp = "%s|%s|suggestion-only|%s" % (a.id, a.rev, hashlib.sha1(text.lower().encode()).hexdigest()[:12])
    act = None
    if getattr(a, "action", None):   # typed action spec (verbs are allow-listed by the runner); its canonical digest is part of the fp, so an approval of the key covers exactly this spec
        try:
            act = json.loads(a.action)
        except ValueError:
            die(2, "suggestion --action is not JSON")
        if not isinstance(act, dict) or not isinstance(act.get("verb"), str):
            die(2, "suggestion --action must be an object with a string verb")
        fp += "|" + hashlib.sha1(json.dumps(act, sort_keys=True, separators=(",", ":")).encode()).hexdigest()[:12]
    o = {"id": a.id, "rev": a.rev, "disposition": "ready", "kind": "suggestion-only", "owner": a.seat, "next_check": "", "due": "",
         "detail": "final message suggests work with no owned next action (owner + due): " + text[:120], "actionable": True, "fp": fp}
    if act is not None:
        o["action"] = act
    emitted, deduped = persist(o, a.seat)
    print(json.dumps({"flagged": True, "emitted": emitted, "deduped": deduped}))
    sys.exit(1)


def fph(fp):
    return hashlib.sha1(str(fp).encode()).hexdigest()[:12]


def cmd_resolve(a):
    """The one authorization check for an approved continuation. Exact key (id + rev + fp digest) or nothing; a newer rev of the id makes the key stale."""
    missing = [n for n in ("id", "rev", "fp", "approval") if getattr(a, n) in (None, "")]
    if missing:
        die(2, "resolve missing required args: " + ",".join("--" + m for m in missing))
    sd = state_dir(); ob = outbox_path(sd); fh = locked(sd)
    lines = open(ob).read().splitlines() if os.path.exists(ob) else []
    ents = []
    for i, line in enumerate(lines):
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if isinstance(e, dict) and e.get("kind") == "suggestion-only" and e.get("id") == a.id:
            ents.append((i, e))
    hit = [(i, e) for i, e in ents if str(e.get("rev")) == str(a.rev) and fph(e.get("fp")) == a.fp]
    def verdict(status, code):
        fh.close(); print(json.dumps({"status": status})); sys.exit(code)
    if not hit:
        verdict("mismatch", 1)
    revs = []
    for _, e in ents:
        try:
            revs.append(int(e.get("rev")))
        except (TypeError, ValueError):
            pass
    try:
        if revs and int(a.rev) < max(revs):
            verdict("stale", 1)
    except ValueError:
        verdict("mismatch", 1)
    i, e = hit[-1]
    if e.get("resolved"):
        verdict("already", 0)
    if not a.check:
        e["resolved"] = {"approval": a.approval, "ts": datetime.datetime.now().astimezone().isoformat(timespec="seconds")}
        lines[i] = json.dumps(e, separators=(",", ":"))
        atomic_write(ob, "\n".join(lines) + "\n")
    verdict("ok", 0)


def cmd_action(a):
    """Print the typed action spec of the newest-rev suggestion-only entry matching id + rev + fp digest ({} when none or untyped). Read-only."""
    sd = state_dir(); ob = outbox_path(sd)
    out = {}
    for line in (open(ob).read().splitlines() if os.path.exists(ob) else []):
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if isinstance(e, dict) and e.get("kind") == "suggestion-only" and e.get("id") == a.id and str(e.get("rev")) == str(a.rev) and fph(e.get("fp")) == a.fp:
            out = e.get("action") if isinstance(e.get("action"), dict) else {}
    print(json.dumps(out))


def _replay_num(name, default):
    try:
        v = float(os.environ.get(name) or default)
    except ValueError:
        v = float(default)
    return v if v > 0 else float(default)


def cmd_replay():
    # A1307 (2026-11-14): bounded and signal-safe. The unit runs under TimeoutStartSec=300 s and a run wrote the outbox
    # only at its end, so the SIGTERM at 300 s discarded every delivery of the run and the same leading entries rang
    # again every 5 minutes (3,502 undelivered since 11-08). Now deliveries stop at FOLLOWUP_REPLAY_BUDGET_S (default
    # 240 s) or on SIGTERM/SIGINT/SIGHUP, the entries not reached are carried unchanged, and the file is written in every
    # exit path (also after an exception), so each run makes durable progress and no entry is lost or duplicated.
    # The run summary goes to stderr and to <state_dir>/replay.last.json.
    sd = state_dir(); ob = outbox_path(sd)
    if not os.path.exists(ob):
        return
    dc = os.environ.get("FOLLOWUP_DELIVER_CMD")
    if not dc:
        here = os.path.dirname(os.path.abspath(__file__))
        for c in (os.path.join(here, "followup-deliver.sh"), os.path.expanduser("~/.local/bin/followup-deliver.sh")):
            if os.access(c, os.X_OK):
                dc = c; break
    if not dc:
        return
    budget = _replay_num("FOLLOWUP_REPLAY_BUDGET_S", 240); per = _replay_num("FOLLOWUP_REPLAY_PER_S", 60)
    t0 = time.monotonic(); stop = {"sig": None}

    def _stop(signum, frame):
        stop["sig"] = signum
    prev = {}
    for sg in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        try:
            prev[sg] = signal.signal(sg, _stop)
        except (ValueError, OSError):
            pass
    n = {"pending": 0, "delivered": 0, "failed": 0, "carried": 0, "budget_s": budget, "signal": None, "elapsed_s": None, "ts": None}
    fh = locked(sd); lines = []
    raw = open(ob, "rb").read(); n0 = len(raw)   # deliver.sh appends sent-part records to this file while we hold the lock: keep whatever lands after n0
    env = dict(os.environ, FOLLOWUP_LOCK_HELD="1"); sup = superseded_ids(ob)
    src = raw.decode("utf-8", "replace").splitlines(); i = 0
    try:
        while i < len(src):
            line = src[i].strip()
            if not line:
                i += 1; continue
            try:
                e = json.loads(line)
            except ValueError:
                lines.append(line); i += 1; continue
            if e.get("delivered") is False and not e.get("resolved") and (str(e.get("id")), str(e.get("rev", 0)), str(e.get("fp")), str(e.get("ts"))) not in sup:
                n["pending"] += 1
                left = budget - (time.monotonic() - t0)
                if stop["sig"] is not None or left <= 0:
                    n["carried"] += 1   # not reached this run: carried unchanged, delivered by a later run
                else:
                    try:
                        if subprocess.run([dc], input=line, text=True, capture_output=True, timeout=max(1.0, min(per, left)), env=env).returncode == 0:
                            e["delivered"] = True; n["delivered"] += 1
                        else:
                            n["failed"] += 1
                    except (OSError, subprocess.TimeoutExpired):
                        n["failed"] += 1
            lines.append(json.dumps(e, separators=(",", ":"))); i += 1
    finally:
        for rest in src[i:]:   # non-empty only when the loop raised: the entries it did not finish are carried verbatim
            rest = rest.strip()
            if rest:
                lines.append(rest)
        tail = open(ob, "rb").read()[n0:].decode("utf-8", "replace")
        atomic_write(ob, "\n".join(lines) + ("\n" if lines else "") + tail)
        fh.close()
        for sg, h in prev.items():
            try:
                signal.signal(sg, h)
            except (ValueError, OSError):
                pass
        n["signal"] = stop["sig"]; n["elapsed_s"] = round(time.monotonic() - t0, 1); n["ts"] = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
        summary = json.dumps({"replay": n}, separators=(",", ":"))
        try:
            atomic_write(os.path.join(sd, "replay.last.json"), summary + "\n")
        except OSError:
            pass
        print(summary, file=sys.stderr)

def main():
    ap = argparse.ArgumentParser(); ap.add_argument("cmd", choices=("eval", "new", "emit", "replay", "reason", "suggestion", "resolve", "action")); ap.add_argument("--seat")
    for n in ("id", "rev", "kind", "fp", "detail", "owner", "due", "approval", "action"):
        ap.add_argument("--" + n)
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--nowait", action="store_true", help="try the store lock without waiting; new prints {locked:true}, the others exit 75 having written nothing")
    a = ap.parse_args()
    global NOWAIT
    NOWAIT = a.nowait
    if a.cmd not in ("emit", "suggestion", "resolve", "action"):
        a.seat = a.seat or os.environ.get("WM_SEAT", "ctl")
    if a.seat == "ops":   # ops = preferred name of ctl (A1296 rev181): one seat row, one owner set, one ledger query; INTENDED widening: ops now sees the whole ctl set incl. the ctl/aide/unknown-owner catch-all (review F6), no new seat
        a.seat = "ctl"
    try:
        dispatch(a)
    except StoreBusy:
        if a.cmd == "new":
            print(json.dumps({"new": [], "reason": "", "error": None, "locked": True}))
        else:
            sys.exit(75)


def dispatch(a):
    if a.cmd == "eval":
        rows, why = read_ledger()
        print(json.dumps({"dispositions": (evaluate(a.seat, rows, now_min()) if rows is not None else []) + read_followups(a.seat) + read_nodest_unowned(), "error": why or None}))
    elif a.cmd == "new":
        cmd_new(a.seat)
    elif a.cmd == "emit":
        cmd_emit(a)
    elif a.cmd == "suggestion":
        cmd_suggestion(a)
    elif a.cmd == "resolve":
        cmd_resolve(a)
    elif a.cmd == "action":
        cmd_action(a)
    elif a.cmd == "reason":   # stdin: one obligation JSON per line -> the one-line machine-actionable block text
        print(reason([json.loads(l) for l in sys.stdin if l.strip()]))
    else:
        cmd_replay()


if __name__ == "__main__":
    main()
