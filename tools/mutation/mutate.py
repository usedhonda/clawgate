"""Change one operator, constant or statement at a time and see if tests notice.

    python3 tools/mutation/mutate.py --file scripts/x.py --copy scripts --copy Tests/ShellTests \\
        -- bash Tests/ShellTests/x.sh

Each worker edits its own copy of the named paths, never this checkout. The
command runs in that copy. A mutant the command accepts is printed as survived:
either a test is missing or the change means the same, which a person decides.
"""
import argparse
import collections
import concurrent.futures
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

SWAPS = {"===": "!==", "!==": "===", "==": "!=", "!=": "==", "<=": "<", ">=": ">", "<": "<=", ">": ">=",
         "&&": "||", "||": "&&", "and": "or", "or": "and", "true": "false", "false": "true",
         "True": "False", "False": "True", "+": "-", "-": "+", "not": "", "!": "",
         "continue": "break", "break": "continue"}
COMMON = r"===|!==|==|!=|(?<=\s)(?:<=|>=|<|>)(?=\s)|(?<=\s)[+-](?=\s)|\b(?:continue|break)\b|(?<![\w.])\d+(?![\w.])"
TOKENS = {
    ".py": COMMON + r"|\b(?:and|or|not|True|False)\b",
    ".js": COMMON + r"|&&|\|\||\b(?:true|false)\b|(?<![\w)\]])!(?=[\w(])",
    ".swift": COMMON + r"|&&|\|\||\b(?:true|false)\b|(?<![\w)\]])!(?=[\w(])",
}
# Text that is not code: comments and string literals.
HIDDEN = {
    ".py": r'"""[\s\S]*?"""|#[^\n]*|"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'',
    ".js": r'//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'|`(?:\\.|[^`\\])*`|(?<=[(,=:!&|]) ?/(?![/*])(?:\\.|\[[^\]\n]*\]|[^/\\\n])+/',
    ".swift": r'//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\\n])*"',
}
# A whole line that calls or assigns, and can go without breaking the syntax.
STATEMENT = re.compile(r"^[ \t]*(?!(?:return|if|else|for|while|guard|let|var|const|def|func|class|try:|with|import|from|raise|throw|case|private|static|function|export|\}|\)|\])\b)"
                       r"(?:try |await )*[\w.\[\]\"'$?]+(?:\([^\n]*\)| (?:\+|-)?= [^\n]*[\w)\]\"'}]);?$", re.M)


def mutants(text, suffix, lines):
    code = re.sub(HIDDEN[suffix], lambda m: re.sub(r"[^\n]", "\x00", m[0]), text)

    def line(at):
        return text.count("\n", 0, at) + 1
    for m in re.finditer(TOKENS[suffix], code):
        if line(m.start()) in lines:
            new = str(int(m[0]) + 1) if m[0].isdigit() else SWAPS[m[0]]
            yield line(m.start()), f"{m[0]} -> {new or 'removed'}", m.start(), m.end(), new
    for m in STATEMENT.finditer(text):
        row = code[m.start():m.end()]
        if line(m.start()) in lines and "\x00" * 3 != row.strip()[:3] and balanced(row):
            indent = m[0][:len(m[0]) - len(m[0].lstrip())]
            blank = indent + "pass" if suffix == ".py" else indent
            yield line(m.start()), "statement removed", m.start(), m.end(), blank


def balanced(row):
    return all(row.count(a) == row.count(b) for a, b in ("()", "[]", "{}"))


def run(command, folder, limit):
    # A new process group, so that a mutant that hangs leaves nothing running.
    process = subprocess.Popen(command, cwd=folder, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True)
    try:
        output, _ = process.communicate(timeout=limit)
        return process.returncode, output
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.communicate()
        return None, ""


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--file", required=True, help="file to change, relative to --root")
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--copy", action="append", required=True, help="path the command needs, repeatable")
    parser.add_argument("--lines", default="1-999999", help="for example 40-120,131")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--timeout", type=float, default=60)
    parser.add_argument("--not-built", help="output that means the change did not compile")
    parser.add_argument("--list", action="store_true", help="show the changes without running them")
    parser.add_argument("command", nargs="+")
    args = parser.parse_args()
    source = (args.root / args.file).read_text()
    lines = set()
    for part in args.lines.split(","):
        first, _, last = part.partition("-")
        lines.update(range(int(first), min(int(last or first), source.count("\n") + 1) + 1))
    todo = list(mutants(source, Path(args.file).suffix, lines))
    if args.list:
        for line, name, start, *_ in todo:
            print(line, name)
        return 0
    with tempfile.TemporaryDirectory() as scratch:
        folders = queue.Queue()
        for n in range(args.jobs):
            folder = Path(scratch) / str(n)
            for path in args.copy:
                target = folder / path
                target.parent.mkdir(parents=True, exist_ok=True)
                if (args.root / path).is_dir():
                    shutil.copytree(args.root / path, target, symlinks=True)
                else:
                    shutil.copy2(args.root / path, target)
            folders.put(folder)
        folder = folders.get()
        code, output = run(args.command, folder, args.timeout * 5)
        folders.put(folder)
        if code != 0:
            sys.exit(f"the command fails before any change:\n{output[-2000:]}")

        def attempt(item):
            line, name, start, end, new = item
            folder = folders.get()
            target = folder / args.file
            try:
                target.write_text(source[:start] + new + source[end:])
                code, output = run(args.command, folder, args.timeout)
            finally:
                target.write_text(source)
                folders.put(folder)
            if code is None:
                return "timeout"
            if code == 0:
                return "survived"
            return "not built" if args.not_built and re.search(args.not_built, output) else "caught"
        with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
            results = list(pool.map(attempt, todo))
    count = collections.Counter(results)
    rows = source.splitlines()
    for (line, name, *_), result in zip(todo, results):
        if result in ("survived", "timeout"):
            print(f"{result:9} {args.file}:{line}  {name:20} {rows[line - 1].strip()[:90]}")
    judged = count["caught"] + count["timeout"] + count["survived"]
    print(f"{args.file}: {judged} changes judged, {count['caught']} caught, {count['timeout']} timed out, "
          f"{count['survived']} survived, {count['not built']} did not build")
    return 0


if __name__ == "__main__":
    sys.exit(main())
