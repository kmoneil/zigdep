"""t28 spike: the compiler as ground truth for zigdep's recall.

    python3 -I scripts/ground-truth/ground_truth.py <work dir> <project copy> <zigdep>

t28's spike, kept as it was run. <project copy> is a copy of the project
to work in (its sources are rewritten), with .zig-gt/verbose.txt holding
what `zig build <step> --verbose` printed for the compiles to measure: a
step that compiles the tests and the executables and runs nothing, added to
the copy's build.zig for the purpose. <work dir> gets the lib dir's copy,
the caches, each round's log and compare.json. The Zig is the one on the
PATH, and the golden list the repository's for its version. Every
deprecated declaration of the installed Zig's std (zigdep's golden list) is
poisoned in a copy of the lib dir, keeping its value under a twin's name
(tools/poison.zig). Each round compiles, reads each `zigdep:<path>` error
for where the use is (an inline function's "called inline here" note, or
the first line of the reference trace), and rewrites that use to the twin,
so the next round sees the next one. What std uses of itself is rewritten
before the first round, as zigdep reads std; what it misses there is
rewritten as the rounds find it. Then the uses in the project are held to
zigdep's findings on it.
"""

import json
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
WORK = os.path.realpath(sys.argv[1]) if len(sys.argv) == 4 else sys.exit("usage: ground_truth.py <work dir> <project copy> <zigdep>")
# `zig env` writes ZON: its two string fields that matter, read as text.
ENV = dict(re.findall(r'^\s*\.(\w+) = "([^"]*)",$', subprocess.run(["zig", "env"], capture_output=True, text=True, check=True).stdout, re.M))
PRISTINE = os.path.realpath(ENV["lib_dir"])
LIB = os.path.join(WORK, "lib")
GOLDEN = os.path.join(REPO, "test", "golden", f"markers-{ENV['version']}.txt")
POISON = os.path.join(WORK, "poison")

ERROR = re.compile(r"^\s*(\S+?):(\d+):(\d+): (?:error|note): zigdep:(\S+)$")
INLINE = re.compile(r"^\s*(\S+?):(\d+):(\d+): note: called (?:inline|at comptime) here$")
REFERENCED = re.compile(r"^\s+.+?: (\S+?):(\d+):(\d+)$")
OTHER_ERROR = re.compile(r"^\s*(\S+?):(\d+):(\d+): error: (.*)$")
IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


def rows():
    out = []
    for line in open(GOLDEN, encoding="utf-8"):
        if line.startswith("#"):
            continue
        cols = line.rstrip("\n").split("\t")
        if len(cols) < 7 or cols[1] != "deprecated" or cols[6] == "<builtin>":
            continue
        out.append((cols[0], cols[6]))
    return out


def commands(project):
    out = []
    for line in open(os.path.join(project, ".zig-gt", "verbose.txt"), encoding="utf-8"):
        args = line.split("info(verbose): ", 1)[-1].split()
        if len(args) < 3 or args[1] not in ("build-exe", "test"):
            continue
        fixed, skip = [], False
        for a in args:
            if skip:
                skip = False
                continue
            if a in ("--zig-lib-dir", "--global-cache-dir", "--cache-dir"):
                skip = True
                continue
            if a == "--listen=-":
                continue
            fixed.append(a.replace(PRISTINE, LIB))
        fixed += ["--zig-lib-dir", LIB, "--global-cache-dir", os.path.join(WORK, "gcache"),
                  "--cache-dir", os.path.join(WORK, "cache"), "-fno-emit-bin", "-freference-trace=1"]
        out.append(fixed)
    return out


def build(project):
    codes, stderr = [], ""
    for argv in commands(project):
        result = subprocess.run(argv, cwd=project, capture_output=True, text=True)
        codes.append(result.returncode)
        stderr += result.stderr
    return max(codes), stderr


def witnesses(stderr, project):
    found, others = [], []
    lines = stderr.splitlines()
    i = 0
    while i < len(lines):
        m = ERROR.match(lines[i])
        if not m:
            o = OTHER_ERROR.match(lines[i])
            if o:
                others.append(lines[i].strip())
            i += 1
            continue
        path, where = m.group(4), None
        j = i + 1
        while j < len(lines) and not ERROR.match(lines[j]) and not OTHER_ERROR.match(lines[j]):
            n = INLINE.match(lines[j])
            if n and where is None:
                where = (n.group(1), int(n.group(2)), int(n.group(3)), "call")
            if lines[j].strip() == "referenced by:" and where is None and j + 1 < len(lines):
                r = REFERENCED.match(lines[j + 1])
                if r:
                    where = (r.group(1), int(r.group(2)), int(r.group(3)), "reference")
            j += 1
        if where:
            file = where[0] if os.path.isabs(where[0]) else os.path.join(project, where[0])
            found.append((path, os.path.realpath(file), where[1], where[2], where[3]))
        i = j
    return found, others


def offset_of(text, line, column):
    start = 0
    for _ in range(line - 1):
        start = text.index("\n", start) + 1
    return start + column - 1


def name_at(text, at):
    """The identifier the use at byte `at` is of: there, before a `(`, or after a `.`."""
    if text[at] == "(":
        k = at - 1
        while k >= 0 and text[k] in " \t\n":
            k -= 1
        end = k + 1
        while k >= 0 and (text[k].isalnum() or text[k] == "_"):
            k -= 1
        return k + 1, end
    if text[at] == ".":
        k = at + 1
        while k < len(text) and text[k] in " \t\n":
            k += 1
        m = IDENT.match(text, k)
        return (m.start(), m.end()) if m else None
    m = IDENT.match(text, at)
    return (m.start(), m.end()) if m else None


def rewrite(file, places):
    """Each (line, column, name) in `file` becomes `zigdep_twin_<name>`; how many did."""
    text = open(file, encoding="utf-8").read()
    spans = []
    for line, column, name in places:
        try:
            span = name_at(text, offset_of(text, line, column))
        except (ValueError, IndexError):
            continue
        if span and text[span[0]:span[1]] == name:
            spans.append(span)
    for start, end in sorted(set(spans), reverse=True):
        text = text[:start] + "zigdep_twin_" + text[start:end] + text[end:]
    open(file, "w", encoding="utf-8").write(text)
    return len(set(spans))


def fresh_lib(zigdep, poisonable):
    if os.path.exists(LIB):
        subprocess.run(["chmod", "-R", "u+w", LIB])
        shutil.rmtree(LIB)
    subprocess.run(["cp", "-c", "-R", PRISTINE, LIB], check=True)
    subprocess.run(["chmod", "-R", "u+w", LIB], check=True)
    # std's own uses, as zigdep reads std.
    out = subprocess.run([zigdep, "--format", "json", "--zig-lib-dir", PRISTINE, "std", "compiler", "compiler_rt", "compiler_rt.zig"],
                         cwd=PRISTINE, capture_output=True, text=True).stdout
    by_file = {}
    for f in json.loads(out):
        if f["rule"] != "deprecated" or not f["item"]:
            continue
        parts = f["item"].split(".")
        for n in range(len(parts), 0, -1):
            if ".".join(parts[:n]) in poisonable:
                by_file.setdefault(os.path.join(LIB, f["path"]), []).append((f["line"], f["column"], parts[n - 1]))
                break
    listing = os.path.join(WORK, "list.txt")
    with open(listing, "w", encoding="utf-8") as f:
        for path, where in rows():
            f.write(f"{path}\t{where}\n")
    # What cannot be poisoned (a field) has no twin: its uses stay.
    scratch = os.path.join(WORK, "scratch")
    if os.path.exists(scratch):
        shutil.rmtree(scratch)
    subprocess.run(["cp", "-c", "-R", os.path.join(PRISTINE, "std"), scratch], check=True)
    subprocess.run(["chmod", "-R", "u+w", scratch], check=True)
    trial = subprocess.run([POISON, scratch, listing], capture_output=True, text=True).stderr
    unpoisoned = {line.split()[2] for line in trial.splitlines() if line.startswith("not poisoned: ")}
    shutil.rmtree(scratch)
    by_file = {file: [p for p in places if not any(u.endswith("." + p[2]) for u in unpoisoned)] for file, places in by_file.items()}
    done = sum(rewrite(file, places) for file, places in by_file.items())
    said = subprocess.run([POISON, os.path.join(LIB, "std"), listing], capture_output=True, text=True).stderr
    return done, said


def main():
    project, zigdep = os.path.realpath(sys.argv[2]), os.path.realpath(sys.argv[3])
    os.makedirs(WORK, exist_ok=True)
    subprocess.run(["zig", "build-exe", "-O", "ReleaseSafe", os.path.join(HERE, "poison.zig"), f"-femit-bin={POISON}"], check=True, cwd=WORK)
    lib = os.path.realpath(LIB)
    poisonable = {path for path, _ in rows()}
    # zigdep on the project as it is, before any use is rewritten.
    findings = [f for f in json.loads(subprocess.run([zigdep, "--format", "json", "."], cwd=project, capture_output=True, text=True).stdout)
                if f["rule"] == "deprecated"]
    done, said = fresh_lib(zigdep, poisonable)
    print(f"{len(poisonable)} deprecated declarations; {done} uses in std rewritten as zigdep reads it; {said.strip().splitlines()[-1]}")
    for line in said.strip().splitlines()[:-1]:
        print("  ", line)
    uses, in_std, stuck = {}, 0, set()
    for round_number in range(1, 200):
        code, stderr = build(project)
        open(os.path.join(WORK, f"round{round_number}.log"), "w").write(stderr)
        found, others = witnesses(stderr, project)
        places = {}
        for path, file, line, column, how in found:
            key = (path, file, line, column)
            if key in stuck:
                continue
            stuck.add(key)
            if file.startswith(lib + os.sep):
                in_std += 1
            else:
                uses[(path, os.path.relpath(file, project), line)] = how
            places.setdefault(file, []).append((line, column, path.rsplit(".", 1)[-1]))
        rewritten = sum(rewrite(file, p) for file, p in places.items())
        print(f"round {round_number}: exit {code}; {len(found)} zigdep errors, {rewritten} rewritten; {len(uses)} uses in the project, {in_std} in std so far; {len(others)} other errors")
        if rewritten == 0:
            for o in others[:10]:
                print("   other:", o[:200])
            break

    at = {}
    for f in findings:
        at.setdefault((os.path.normpath(f["path"]), f["line"]), []).append(f["item"])
    hit, missed = 0, []
    for (path, file, line), how in sorted(uses.items()):
        last = path.rsplit(".", 1)[-1]
        if any(item == path or item.split(".")[-1] == last or ("." + last + ".") in item + "." for item in at.get((file, line), [])):
            hit += 1
        else:
            missed.append((path, file, line, how))
    seen = {(f, l) for (_, f, l) in uses}
    only = [(k, v) for k, v in sorted(at.items()) if k not in seen]
    print(f"\n{len(uses)} uses the compiler saw, {hit} reported by zigdep: recall {hit / max(1, len(uses)):.1%}")
    print(f"{len(findings)} zigdep findings on {len(at)} lines; {len(only)} lines the compiler did not see a use on")
    print("\nmissed:")
    for m in missed:
        print("  ", *m)
    print("\nzigdep only:")
    for (file, line), items in only:
        print("  ", file, line, *items)
    json.dump({"uses": [[p, f, l, h] for (p, f, l), h in sorted(uses.items())], "missed": missed, "zigdep_only": [[k[0], k[1], v] for k, v in only]},
              open(os.path.join(WORK, "compare.json"), "w"), indent=1)


if __name__ == "__main__":
    main()
