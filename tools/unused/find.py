"""List declarations, exports and scripts whose name appears nowhere else.

    python3 tools/unused/find.py

A name that is never mentioned is only a candidate. Selectors, protocol
requirements, decoded JSON keys and files run by hand are used without a
mention, so each line needs a person to look. Names shared by two declarations
are not reported, so the list is not complete either.
"""
import collections
import re
import subprocess
from pathlib import Path

SWIFT = re.compile(r"^(?P<lead>[^\n/\"]*?)\b(?P<kind>func|var|let|class|struct|enum|protocol|typealias)\s+(?P<name>[A-Za-z_]\w*)", re.M)
SCRIPT = re.compile(r"^(?P<lead>(?:export )?(?:async )?)(?P<kind>function|const|let|class)\s+(?P<name>[A-Za-z_$][\w$]*)", re.M)
SKIP = ("extensions/clawgate-chrome/vendor/",)


def code(text):
    """The text without comments. The slashes of a URL do not start one."""
    return re.sub(r"(?<!:)//[^\n]*|/\*[\s\S]*?\*/", "", text)


def main():
    files = [f for f in subprocess.check_output(["git", "ls-files", "-z"], text=True).split("\0")
             if f and not f.startswith(SKIP) and Path(f).is_file()]
    text = {}
    for name in files:
        try:
            text[name] = Path(name).read_text()
        except UnicodeDecodeError:
            pass
    for suffix, pattern, root in ((".swift", SWIFT, "ClawGate/"), (".js", SCRIPT, "extensions/")):
        bodies = {f: code(t) for f, t in text.items() if f.endswith((suffix, ".html"))}
        app, tests = collections.Counter(), collections.Counter()
        for name, body in bodies.items():
            is_test = name.startswith("Tests/") or "test" in name.lower()
            (tests if is_test else app).update(re.findall(r"[A-Za-z_$][\w$]*", body))
        for name, body in sorted(bodies.items()):
            if not name.startswith(root) or "test" in name.lower() or not name.endswith(suffix):
                continue
            for m in pattern.finditer(body):
                word = m["name"]
                indent = len(m["lead"]) - len(m["lead"].lstrip())
                local = m["kind"] in ("let", "var") and indent > 4
                if word == "_" or local or "override" in m["lead"] or "@objc" in m["lead"] or app[word] > 1:
                    continue
                # Position in the original text, since comments were removed.
                line = next((i for i, row in enumerate(text[name].splitlines(), 1)
                             if re.search(rf"\b{m['kind']}\s+{re.escape(word)}\b", row)), 0)
                print(f"{'tests only' if tests[word] else 'no mention'}  {name}:{line}  {m['kind']} {word}")
    everything = "\n".join(t for f, t in text.items() if not f.startswith("docs/audits/"))
    for name in files:
        if name.startswith("scripts/") and "/tests/" not in name and Path(name).name not in everything:
            print(f"no mention  {name}")


if __name__ == "__main__":
    main()
