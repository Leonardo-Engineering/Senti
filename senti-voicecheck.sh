#!/bin/bash
# The voice check (first run, and the menu): short takes recorded and heard through Senti's own
# dictation path, names tested on the user's OWN recordings, and only what the user accepts saved.
#
#   senti-voicecheck.sh sentences        JSON: the 2 sentences to read and the sentence for a name
#   senti-voicecheck.sh start <id>       record a take (ids: r1 r2 q1 n1a n1b ... n10a n10b)
#   senti-voicecheck.sh stop <id>        stop it and print what Senti heard (or a __WF_ marker)
#   senti-voicecheck.sh suggest          JSON: names heard in the answer to the question (take q1)
#   senti-voicecheck.sh analyze          JSON on SENTI_IN -> JSON: per name, a fix, a hint, or nothing
#   senti-voicecheck.sh save             JSON on SENTI_IN -> lines appended to replacements.txt
#   senti-voicecheck.sh clear            stop any take and delete every recording
#
# Everything stays on this Mac: the takes live in ~/.cache/senti/voicecheck/<id>/ (700) only while
# the window is open; clear removes them. Typed names and speech travel in the environment or on
# stdin, never argv. English and the whisper engine only (Parakeet takes no vocabulary hint).
set -uo pipefail
source "$HOME/.config/senti/config.sh"
DICT="${SENTI_DICTATE:-$HOME/.config/senti/senti-dictate.sh}"
VC="$WF_RUN/voicecheck"
CAP="${WF_VOICECHECK_CAP:-40}"          # seconds: a take nobody stops ends here
case "$CAP" in ''|*[!0-9]*) CAP=40 ;; esac
vlog() { printf '%s %s\n' "$(date '+%F %T')" "voicecheck: $*" >>"$WF_LOG"; }

valid_id() { case "${1:-}" in r1|r2|q1|n[1-9][ab]|n10[ab]) return 0 ;; esac; return 1; }
take() {    # take <id> <dictate subcommand> [extra env...]: one take, one folder, Senti's own code
  local id="$1" sub="$2"; shift 2
  env WF_RUN="$VC/$id" WF_ENGINE=whisper WF_SOUNDS=0 "$@" /bin/bash "$DICT" "$sub"
}

case "${1:-}" in
  sentences)
    printf '%s\n' '{"read":["Senti types what I say into any app on my Mac.","Please check the numbers again before the meeting on Friday."],"name":"Next I want to talk about {name} with you."}'
    ;;
  start)
    valid_id "${2:-}" || { echo "bad take id" >&2; exit 2; }
    { mkdir -p "$VC/$2" && chmod 700 "$VC" "$VC/$2"; } 2>/dev/null || exit 1
    take "$2" start
    pid="$(cat "$VC/$2/sox.pid" 2>/dev/null || true)"
    # The hard cap: a take whose stop never comes (a closed window, a crash) still ends.
    case "$pid" in ''|*[!0-9]*) ;; *)
      { /bin/sleep "$CAP"
        case "$(ps -ww -p "$pid" -o command= 2>/dev/null)" in *"$VC/$2/capture.wav") kill -INT "$pid" 2>/dev/null ;; esac
      } >/dev/null 2>&1 & ;; esac
    vlog "take $2 started"
    ;;
  stop)
    valid_id "${2:-}" || { echo "bad take id" >&2; exit 2; }
    take "$2" stop WF_TAIL_MS="${WF_TAIL_MS:-100}"
    ;;
  suggest|analyze|save)
    [ "${WF_LANG:-en}" = "en" ] || { echo '{"error":"english-only"}'; exit 0; }
    # Temp files (a copy of replacements.txt with the typed names) live under the take folder, so
    # clear removes them even when this process is killed before its own cleanup runs.
    { mkdir -p "$VC/tmp" && chmod 700 "$VC" "$VC/tmp"; } 2>/dev/null || true
    TMPDIR="$VC/tmp" SUB="$1" VC="$VC" DICT="$DICT" REPL="$WF_REPLACEMENTS" /usr/bin/python3 -I -c '
import json, os, re, subprocess, sys, tempfile, shutil, time, atexit
SUB, VC, DICT, REPL = (os.environ[k] for k in ("SUB", "VC", "DICT", "REPL"))
WORDS = set()
if os.path.exists("/usr/share/dict/words"):
    WORDS = {w.strip().lower() for w in open("/usr/share/dict/words", errors="replace") if w.strip()}
TMP = tempfile.mkdtemp(prefix="vc-"); os.chmod(TMP, 0o700)
atexit.register(shutil.rmtree, TMP, True)
DEADLINE = time.time() + float(os.environ.get("WF_VOICECHECK_DEADLINE", "300"))
IDS = re.compile(r"^(r1|r2|q1|n([1-9]|10)[ab])$")
NAME_OK = re.compile(r"^[A-Za-z0-9][A-Za-z0-9 .\x27-]{0,39}$")
norm = lambda s: re.findall(r"[a-z0-9\x27]+", (s or "").lower())

def name_ok(n):
    return isinstance(n, str) and NAME_OK.match(n) and len(n.split()) <= 4

def hear(cid, repl):
    env = dict(os.environ, WF_RUN=os.path.join(VC, cid), WF_ENGINE="whisper", WF_SOUNDS="0", WF_REPLACEMENTS=repl)
    try:
        out = subprocess.run(["/bin/bash", DICT, "transcribe"], env=env, capture_output=True, text=True,
                             timeout=max(5, min(45, DEADLINE - time.time()))).stdout.strip()
    except subprocess.TimeoutExpired:
        return None
    return None if out.startswith("__WF_") or not out else out

def repeats(t):
    w = norm(t)
    if len(w) >= 2 and len(w) % 2 == 0 and w[:len(w) // 2] == w[len(w) // 2:]: return True
    s = [norm(x) for x in re.split(r"(?<=[.!?])\s+", t or "") if len(norm(x)) >= 2]
    if any(a == b for a, b in zip(s, s[1:])): return True
    seen = {}
    for i in range(len(w) - 4):
        g = tuple(w[i:i + 5])
        if g in seen and i - seen[g] >= 5: return True
        seen.setdefault(g, i)
    return False

def errors(ref, hyp):
    import difflib
    r, h = norm(ref), norm(hyp)
    return sum(max(i2 - i1, j2 - j1) for op, i1, i2, j1, j2 in difflib.SequenceMatcher(None, r, h, autojunk=False).get_opcodes() if op != "equal")

def right(text, name):     # the name, spelled exactly, as whole words
    return text is not None and re.search(r"(?<![\w-])" + re.escape(name) + r"(?![\w-])", text) is not None

def heard_as(ref, hyp, name):
    import difflib
    pre, suf = ref.split(name, 1)
    P, S = norm(pre), norm(suf)
    O = re.findall(r"\S+", hyp or ""); On = [(norm(w) or [""])[0] for w in O]
    lo, hi = 0, len(O)
    for op, i1, i2, j1, j2 in difflib.SequenceMatcher(None, P + S, On, autojunk=False).get_opcodes():
        if op != "equal": continue
        if i2 <= len(P): lo = j2
        elif i1 < len(P) < i2: lo = j1 + (len(P) - i1)
        if i1 >= len(P) and hi == len(O): hi = j1
        elif i1 < len(P) < i2: hi = lo
    return " ".join(w.strip(".,!?;:") for w in O[lo:hi]).strip()

def is_word(w):     # a dictionary word, or a plain plural / verb form of one ("clouds", "liked")
    w = w.strip("\x27").lower()
    if w in WORDS: return True
    for suf, back in (("s", ""), ("es", ""), ("ed", ""), ("ed", "e"), ("ing", ""), ("ing", "e"), ("ies", "y"), ("\x27s", "")):
        if w.endswith(suf) and len(w) > len(suf) + 2 and (w[: -len(suf)] + back) in WORDS: return True
    return False

# The 1934 word list misses modern words (email, Google, repo, okay) and every digit, so a name heard as
# "email" twice would save email|Emil and rewrite every later "email". macOS\x27s own spell checker knows
# them (and any word the user taught it); it answers in-process through osascript with the words in the
# environment, never argv. No answer means no fix (fail closed), as without a dictionary.
OSA = os.environ.get("SENTI_OSASCRIPT") or "/usr/bin/osascript"
SPELL_JS = ("ObjC.import(\"AppKit\"); var ws = ObjC.unwrap($.NSProcessInfo.processInfo.environment.objectForKey(\"SENTI_WORDS\")).split(\"\\n\"); "
            "var sc = $.NSSpellChecker.sharedSpellChecker; ws.map(function (w) { return sc.checkSpellingOfStringStartingAt($(w), 0).location > 1e9 ? \"1\" : \"0\"; }).join(\"\\n\")")
KNOWN = {}
def spell_known(words):
    # A word counts as known when any of its casings is ("github" is unknown, "Github" is not): saved rules
    # match case-insensitively, so a fix for the lower-case form would rewrite the brand too.
    def forms(w): return list(dict.fromkeys([w, w.lower(), w[:1].upper() + w[1:].lower()]))
    flat = [f for w in words for f in forms(w)]
    got = spell_raw(flat)
    if got is None: return None
    return {w: any(got[f] for f in forms(w)) for w in words}

def spell_raw(words):
    todo = [w for w in dict.fromkeys(words) if w not in KNOWN]
    if todo:
        try:
            r = subprocess.run([OSA, "-l", "JavaScript", "-e", SPELL_JS], env=dict(os.environ, SENTI_WORDS="\n".join(todo)),
                               capture_output=True, text=True, timeout=10)
            got = r.stdout.split() if r.returncode == 0 else []
        except (OSError, subprocess.SubprocessError):
            got = []
        if len(got) != len(todo) or any(g not in ("0", "1") for g in got): return None
        for w, g in zip(todo, got): KNOWN[w] = (g == "1")
    return {w: KNOWN[w] for w in words}

def safe_fix(form, name):
    if not WORDS: return False           # no dictionary to check against: hints only, never a fix
    if not isinstance(form, str) or not form or len(form) > 40 or not form.isascii() or any(c in form for c in "|#\n"): return False
    if re.search(r"[0-9]", form): return False   # "4" for Kilo would rewrite every 4
    f = form.lower(); parts = form.split()
    known = spell_known(parts)
    if known is None: return False
    def word(p): return is_word(p) or known[p]
    if f == name.lower(): return name != form and not all(word(p) for p in parts)   # capitals only
    if len(parts) == 1: return not word(parts[0])
    return not all(word(p) for p in parts)

def user_lines():
    try: return open(REPL, encoding="utf-8", errors="replace").read()
    except OSError: return ""

def repl_with(lines):
    p = tempfile.mkstemp(prefix="r-", suffix=".txt", dir=TMP)[1]; body = user_lines()
    open(p, "w", encoding="utf-8").write(body + ("" if body.endswith("\n") or not body else "\n") + "".join(l + "\n" for l in lines))
    return p, None

def in_budget(name, lines):   # build_bias keeps 12 targets and 220 characters, after a project and a branch
    tg = []
    for l in (user_lines().splitlines() + lines):
        if "|" in l and not l.lstrip().startswith("#"):
            t = l.split("|", 1)[1].strip()
            if t and t not in tg: tg.append(t)
    # The worst case Senti sends: a 40-character project and a 40-character branch (build_bias caps both)
    # before the names, cut at 220 characters on a whole name. A name that fits only in a short window is
    # reported as no-room, never as a hint that some windows would cut off.
    hint = ", ".join(["p" * 40, "b" * 40] + tg[:12])
    if len(hint) > 220: hint = hint[:220].rsplit(", ", 1)[0]
    return re.search(r"(?:^|, )" + re.escape(name) + r"(?:,|$)", hint) is not None

def entry(name, fix):
    return (fix + "|" + name) if fix else ("|" + name)

spec = json.loads(os.environ.get("SENTI_IN") or "{}")
if SUB == "suggest":
    t = hear("q1", REPL) if os.path.isdir(os.path.join(VC, "q1")) else None
    known = set()   # names Senti already writes: the user file and the built-in vocabulary
    for f in (REPL, os.path.join(os.path.dirname(DICT), "vocabulary.txt")):
        try:
            for l in open(f, encoding="utf-8"):
                if "|" in l and not l.lstrip().startswith("#"): known.add(l.split("|", 1)[1].strip().lower())
        except OSError: pass
    # Runs of capitalised words are one name ("Golden Gate Bridge"), but a comma, semicolon or colon
    # ends one ("Zorvex, Vercel and Supabase" is three names, not "Zorvex Vercel"); an ordinary word
    # that only opens a sentence ("Please") is not a name; "I" never is.
    toks = re.findall(r"[A-Za-z][A-Za-z0-9\x27-]*[A-Za-z0-9]|[A-Za-z]|[.!?,;:]", t or "")
    # A contraction (I\x27m, We\x27re, Don\x27t, It\x27s) is never a name; a possessive is its stem ("Maro\x27s" is Maro).
    def unclitic(w):
        m = re.match(r"^([A-Za-z][A-Za-z0-9-]*)\x27([A-Za-z]+)$", w)
        if not m: return w
        stem, tail = m.group(1), m.group(2).lower()
        if tail in ("m", "re", "ve", "ll", "d", "t"): return ","   # I\x27m, we\x27re, they\x27ve, I\x27ll, I\x27d, don\x27t
        if tail != "s": return w                                       # O\x27Brien, D\x27Angelo: a name with an apostrophe
        if stem.lower() in ("i", "it", "that", "there", "here", "what", "who", "he", "she", "let", "where", "how", "when", "this"): return ","
        return stem
    toks = [unclitic(w) for w in toks]
    out, run, run_start, start = [], [], False, True
    for w in toks + ["."]:
        if w in ".!?,;:" or not (w[0].isupper() and w != "I"):
            if run:
                phrase = " ".join(run)
                opener = len(run) == 1 and run_start and is_word(run[0])
                if not opener and name_ok(phrase) and phrase.lower() not in known and phrase.lower() not in {x.lower() for x in out}:
                    out.append(phrase)
                run = []
            start = w in ".!?"
            continue
        if not run: run_start = start
        run.append(w); start = False
    print(json.dumps({"heard": t, "suggestions": out[:10]})); sys.exit(0)

if SUB == "save":
    acc = [a for a in spec.get("accept", []) if isinstance(a, dict) and name_ok(a.get("name"))][:10]
    have = user_lines(); have_pat = {l.split("|", 1)[0].strip().lower() for l in have.splitlines() if "|" in l and not l.lstrip().startswith("#")}
    have_tgt = {l.split("|", 1)[1].strip() for l in have.splitlines() if "|" in l and not l.lstrip().startswith("#")}
    lines = []
    for a in acc:
        fix = a.get("fix")
        if fix is not None and not safe_fix(fix, a["name"]): continue
        if fix and fix.lower() in have_pat: continue
        if not fix and a["name"] in have_tgt: continue
        lines.append(entry(a["name"], fix)); have_tgt.add(a["name"])
        if fix: have_pat.add(fix.lower())
    if lines:
        with open(REPL, "a", encoding="utf-8") as f:
            f.write(("" if have.endswith("\n") or not have else "\n") + "# Voice check, " + time.strftime("%Y-%m-%d") + "\n" + "".join(l + "\n" for l in lines))
    print(json.dumps({"saved": len(lines)})); sys.exit(0)

# analyze: {"clips":[{"id":..,"ref":..,"name":..}], "names":[..]}
clips = [c for c in spec.get("clips", []) if isinstance(c, dict) and IDS.match(str(c.get("id", ""))) and os.path.isdir(os.path.join(VC, c["id"]))]
names = [n for n in spec.get("names", []) if name_ok(n)][:10]
base = {}
for c in clips:   # past the deadline a take is not heard: its name ends as no-take, never as a guess
    base[c["id"]] = hear(c["id"], REPL) if time.time() < DEADLINE else None
res, accepted = {}, []
for n in names:
    if time.time() >= DEADLINE:
        res[n] = {"status": "not-checked"}; continue
    mine = [c for c in clips if c.get("name") == n and isinstance(c.get("ref"), str) and n in c["ref"]]
    if not mine or any(base[c["id"]] is None for c in mine):
        res[n] = {"status": "no-take"}; continue
    if all(right(base[c["id"]], n) for c in mine):
        res[n] = {"status": "heard"}; continue
    forms = [heard_as(c["ref"], base[c["id"]], n) for c in mine]
    # Written two ways: the name stands in the answer to the question exactly as given (where a
    # suggestion comes from), but its own takes spell it with other letters. Which spelling is right is
    # unknown: a kept suggestion "Verzil" read aloud as Vercel would save vercel|Verzil, and even a
    # hint-only |Verzil makes whisper write Verzil (seen 3 Dec 2026), so nothing is saved. Capitals
    # alone ("linear" for Linear) are not another spelling.
    other = [f for f in forms if f and f.lower() != n.lower()]
    if other and base.get("q1") is not None and right(base["q1"], n):
        res[n] = {"status": "spelling", "heard": other[0]}; continue
    if not in_budget(n, [entry(m, res[m]["fix"]) for m in accepted] + [entry(n, None)]):
        res[n] = {"status": "no-room", "heard": forms[0] if forms else ""}; continue
    same = len(forms) >= 2 and all(f and f.lower() == forms[0].lower() for f in forms)
    fix = forms[0] if same and safe_fix(forms[0], n) else None
    p, _ = repl_with([entry(n, fix)])
    ok = all(right(hear(c["id"], p), n) for c in mine)
    res[n] = {"status": ("fix" if fix else "hint") if ok else "not-helped", "heard": forms[0] if forms else "", "fix": fix}
    if ok: accepted.append(n)
# The final set is checked on every other take: a name stays only if nothing else gets worse.
TIMEOUT = "out of time"   # damage() could not finish: neither clean nor a culprit
def damage(names_on):
    if not names_on: return None
    p, _ = repl_with([entry(n, res[n]["fix"]) for n in names_on])
    for c in clips:
        if time.time() >= DEADLINE: return TIMEOUT
        b = base[c["id"]]
        if b is None: continue
        t = hear(c["id"], p)
        if t is None: t = hear(c["id"], p)          # one retry for a passing server hiccup
        if t is None: return "a take lost its text"
        if repeats(t) and not repeats(b): return "a repeated sentence"
        for n in names_on:
            # The answer to the question (q1) has no reference text: a name the fix now spells right there is
            # most likely one the user said, so only the takes with a reference can show an inserted name.
            if c.get("ref") and c.get("name") != n and right(t, n) and not right(b, n) and n not in c["ref"]: return "the name written where it was not said"
        if c.get("ref") and c.get("name") not in names_on and errors(c["ref"], t) > errors(c["ref"], b): return "a new mistake in another take"
    return None
# A set that passed its last check stays, even if that check ended after the deadline; only a set that
# was never shown clean is "not-checked". Every check, the leave-one-out ones too, stops at the deadline.
dropped, verified = [], False
while accepted:
    worse = damage(accepted)
    if worse == TIMEOUT: break
    if not worse: verified = True; break
    culprit, timed_out = accepted[-1], False
    for n in accepted:                            # leave one out: the name whose removal clears the damage
        w = damage([m for m in accepted if m != n])
        if w == TIMEOUT: timed_out = True; break
        if not w: culprit = n; break
    if timed_out: break
    accepted.remove(culprit); res[culprit]["status"] = "dropped"; res[culprit]["why"] = worse; dropped.append(culprit)
if accepted and not verified:
    for n in accepted: res[n]["status"] = "not-checked"
    dropped += accepted; accepted = []
print(json.dumps({"names": res, "accepted": accepted, "dropped": dropped}))
'
    ;;
  clear)
    if [ -d "$VC" ]; then
      for d in "$VC"/*/; do [ -d "$d" ] && env WF_RUN="${d%/}" /bin/bash "$DICT" cancel >/dev/null 2>&1; done
      rm -rf "$VC"
      vlog "recordings deleted"
    fi
    # A take whose sox started just after the loop above (a window closed while a take was
    # starting) records into a deleted file with the microphone open. Stop any sox still writing
    # under the folder, gone or not (keyed on the path, like senti-dictate.sh's reap_orphans).
    for p in $(ps -ww -U "$(id -u)" -o pid=,command= 2>/dev/null \
               | PAT="$WF_SOX -d " DIR="$VC/" /usr/bin/awk '{
                   pid = $1; cmd = $0; sub(/^[ \t]*[0-9]+[ \t]+/, "", cmd)
                   i = index(cmd, ENVIRON["PAT"]); j = index(cmd, ENVIRON["DIR"])
                   if (i > 0 && j > i && substr(cmd, length(cmd) - 11) == "/capture.wav") print pid }'); do
      kill -INT "$p" 2>/dev/null; /bin/sleep 0.3; kill -0 "$p" 2>/dev/null && kill -INT "$p" 2>/dev/null
      /bin/sleep 0.3; kill -KILL "$p" 2>/dev/null
      vlog "stopped a take recorder left after clear"
    done
    ;;
  *) echo "usage: senti-voicecheck.sh {sentences|start ID|stop ID|suggest|analyze|save|clear}" >&2; exit 1 ;;
esac
