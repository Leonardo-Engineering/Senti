#!/usr/bin/env python3
"""Check vocabulary.txt (the built-in vocabulary) before it ships. No network.

Each rule is `misheard|Term`. A rule fails the check when:
  - a part is empty, or the rule changes nothing (pattern equals Term exactly);
  - the same misheard form appears twice (case-insensitive);
  - the form is also a pattern in the shipped replacements.txt (the user's file wins anyway);
  - the form is ONE word that is in the system dictionary (/usr/share/dict/words), unless it is
    listed on an `# allow-words:` line with the reason beside it. A one-word fix that is a real
    word would rewrite people's ordinary sentences ("cloud" is not a safe fix for Claude).
Usage: python3 -B tools/vocab-check.py [vocabulary.txt]   (prints "ok ..." or the failures)"""
import os, re, sys

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, "vocabulary.txt")
dict_path = "/usr/share/dict/words"
words = set()
if os.path.exists(dict_path):
    with open(dict_path, encoding="utf-8", errors="replace") as f:
        words = {w.strip().lower() for w in f if w.strip()}

def patterns(p):
    out = []
    if not os.path.exists(p):
        return out
    for line in open(p, encoding="utf-8"):
        s = line.strip()
        if not s or s.startswith("#") or "|" not in s:
            continue
        out.append(tuple(x.strip() for x in s.split("|", 1)))
    return out

allow, errors, seen = set(), [], {}
for line in open(path, encoding="utf-8"):
    m = re.match(r"\s*#\s*allow-words:\s*(.+)", line)
    if m:
        for item in m.group(1).split(","):
            allow.add(item.split("(")[0].strip().lower())
rules = patterns(path)
shipped = {p.lower() for p, _ in patterns(os.path.join(here, "replacements.txt"))}
for p, t in rules:
    k = p.lower()
    if not p or not t:
        errors.append(f"empty part: {p!r}|{t!r}")
    elif p == t:
        errors.append(f"changes nothing: {p!r}")
    if k in seen:
        errors.append(f"duplicate form: {p!r} (also -> {seen[k]!r})")
    seen[k] = t
    if not k.isascii():
        errors.append(f"non-ASCII form: {p!r} (the user opt-out compares bytes, so keep forms ASCII)")
    if k in shipped:
        errors.append(f"also in replacements.txt: {p!r}")
    if " " not in k and words and k in words and k not in allow:
        errors.append(f"one-word form is a dictionary word: {p!r} -> {t!r} (add to # allow-words: with a reason, or drop it)")
if errors:
    print("\n".join(errors))
    print(f"FAIL {len(errors)} problem(s) in {os.path.basename(path)}")
    sys.exit(1)
terms = {t for _, t in rules}
print(f"ok {len(rules)} rules for {len(terms)} terms" + ("" if words else " (no system dictionary: word check skipped)"))
