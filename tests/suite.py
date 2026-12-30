#!/usr/bin/env python3
"""Scores zvg against resvg's test pictures.

    zig build suite -Doptimize=ReleaseSafe && tests/suite.py [--out FOLDER] [--write] [PART OF A NAME ...]

Needs the resvg repository in .ref/resvg (see tools/fetch-reference.sh). The files run in a few
processes at once; one that crashes or hangs only loses the file it was on. The names that fail go
to tests/out/failed.txt. --write saves tests/expected-failures.txt; without it, a file that is not
in that list and fails makes this exit with 1.

--damage SEED [ROUNDS] spoils every file at random instead, and tells which crash, hang or leak.
"""
import collections, os, re, resource, subprocess as sp, sys, threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EXE = ROOT / "zig-out/bin/zvg-suite"
TESTS = ROOT / ".ref/resvg/crates/resvg/tests"
KNOWN = ROOT / "tests/expected-failures.txt"
LIMIT = 15  # seconds for one file
MEMORY = 700 << 20  # bytes for one process: a file that wants more fails instead of filling the computer
PROCESSES = 4


def cap():
    resource.setrlimit(resource.RLIMIT_AS, (MEMORY, MEMORY))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


def jobs():
    for m in re.finditer(r'render\("([^"]+)"\)', (TESTS / "integration/render.rs").read_text()):
        yield "fit", m[1], ""
    extra = (TESTS / "integration/extra.rs").read_text()
    for m in re.finditer(r'(render_extra_with_scale|render_extra|render_node)\(\s*"([^"]+)"(?:,\s*([^\s,)]+))?', extra):
        kind = "node" if m[1] == "render_node" else "scale"
        yield kind, m[2], (m[3] or "1").strip('"')


def work(todo, lock, results, out):
    proc = None
    while True:
        with lock:
            if not todo:
                break
            job = todo.popleft()
        if proc is None:
            proc = sp.Popen([EXE] + ([out] if out else []), cwd=ROOT, stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.PIPE, text=True, errors="replace", preexec_fn=cap)
            err = []
            threading.Thread(target=lambda p=proc, e=err: e.extend(p.stderr), daemon=True).start()
        timer = threading.Timer(LIMIT, proc.kill)
        timer.start()
        proc.stdin.write("\t".join(job) + "\n")
        proc.stdin.flush()
        answer = None
        for line in proc.stdout:
            name, _, value = line.rstrip("\n").partition("\t")
            if name != "start":
                answer = value
                break
        timer.cancel()
        if answer is None:
            proc.wait()
            hung = proc.returncode == -9
            first = next((l.strip() for l in err if "panic" in l), "")
            where = next((l.strip().split("/")[-1] for l in err if re.search(r"src/[\w/]+\.zig:\d+", l) and "/lib/std/" not in l), "")
            answer = "hung" if hung else f"crash {first} {where}"
            proc = None
        with lock:
            results[job[1] + (" " + job[2] if job[0] == "damage" else "")] = answer
    if proc:
        proc.stdin.close()
        proc.wait()


def main():
    args = sys.argv[1:]
    out = None
    if "--out" in args:
        i = args.index("--out")
        out = os.path.abspath(args[i + 1])
        os.makedirs(out, exist_ok=True)
        del args[i:i + 2]
    damage = None
    if "--damage" in args:
        i = args.index("--damage")
        damage = [int(a) for a in args[i + 1:i + 3] if a.isdigit()]
        del args[i:i + 1 + len(damage)]
    write = "--write" in args
    parts = [a for a in args if a != "--write"]
    todo = collections.deque(j for j in jobs() if not parts or any(p in j[1] for p in parts))
    if damage:
        names = sorted({j[1] for j in todo})
        todo = collections.deque(("damage", n, str(1000003 * (damage[0] + k) + i))
                                 for k in range((damage + [1])[1]) for i, n in enumerate(names))
    total, lock, results = len(todo), threading.Lock(), {}
    threads = [threading.Thread(target=work, args=(todo, lock, results, out)) for _ in range(PROCESSES)]
    for t in threads: t.start()
    for t in threads: t.join()

    failed = {n: r for n, r in results.items() if r != "0"}
    if damage:
        for n, r in sorted(failed.items(), key=lambda x: x[1]):
            print(f"{n}: {r}")
        print(f"{total - len(failed)} of {total} damaged files survived")
        return 1 if failed else 0
    folder = lambda n: "/".join(n.split("/")[1:3]) if n.startswith("tests/") else "extra"
    every, bad = collections.Counter(map(folder, results)), collections.Counter(map(folder, failed))
    for f in sorted(bad):
        print(f"  {every[f] - bad[f]:4} of {every[f]:4}  {f}")
    (ROOT / "tests/out").mkdir(exist_ok=True)
    (ROOT / "tests/out/failed.txt").write_text("".join(f"{n}\t{r}\n" for n, r in sorted(failed.items())))
    print(f"{total - len(failed)} of {total} match resvg")
    if write:
        KNOWN.write_text("".join(f"{n}\n" for n in sorted(failed)))
        return 0
    known = set(KNOWN.read_text().split("\n")) if KNOWN.exists() else set()
    new = sorted(set(failed) - known)
    for n in new[:40]:
        print(f"FAIL {n}: {failed[n]}")
    return 1 if new else 0


if __name__ == "__main__":
    sys.exit(main())
