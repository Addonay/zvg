"""Compare warm CPU renders on Linux. Pin to one core with taskset."""
import os
from pathlib import Path
from statistics import median
import subprocess
import sys

engines = (["zig-out/bin/zvg-bench", "--compare"], ["zig-out/compare/resvg"],
           ["zig-out/compare/thorvg"])
rounds = int(os.environ.get("ROUNDS", "1"))
if rounds < 1:
    raise ValueError("ROUNDS must be positive")


def measure(engine, name):
    # GNU time observes just the renderer process. The parent's retained RGBA
    # comparison buffers are excluded from the peak resident set.
    proc = subprocess.run(["/usr/bin/time", "-f", "%M", *engine, name],
                          env=dict(os.environ, OMP_NUM_THREADS="1"),
                          capture_output=True, check=True)
    w, h, ns, kib = map(int, proc.stderr.split()[-4:])
    if len(proc.stdout) != w * h * 4 or not any(proc.stdout):
        raise ValueError((engine, name, proc.stderr))
    return (w, h), proc.stdout, ns / 1e6, kib / 1024


print("scene size ZVG_ms resvg_ms ThorVG_ms ZVG_MiB resvg_MiB ThorVG_MiB resvg_MAE ThorVG_MAE")
for name in sys.argv[1:]:
    times, memory, errors = [], [], []
    for index, engine in enumerate(engines):
        size, rgba, ms, mib = measure(engine, name)
        samples = [(ms, mib)]
        for _ in range(1, rounds):
            dims, pixels, ms, mib = measure(engine, name)
            if dims != size or pixels != rgba:
                raise ValueError(f"Inconsistent output for {engine} on {name}")
            samples.append((ms, mib))
        times.append(f"{median(t for t, _ in samples):.3f}")
        memory.append(f"{median(m for _, m in samples):.2f}")
        if not index:
            expected, ref = size, rgba
        else:
            if size != expected:
                raise ValueError((name, engine, expected, size))
            delta = 0 if rgba == ref else sum(abs(a-b) for a, b in zip(ref, rgba))
            errors.append("exact" if not delta else f"{delta/len(ref):.6g}")
    print(Path(name).stem, f"{size[0]}x{size[1]}", *times, *memory, *errors, flush=True)
