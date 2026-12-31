#!/bin/sh
set -eu
out=zig-out/compare
mkdir -p "$out"
RUSTFLAGS="-C target-cpu=native" cargo build --locked --release --manifest-path .ref/resvg/Cargo.toml -p resvg --lib --target-dir "$out/rust"
r="$out/rust/release"
rustc --edition=2021 -O -C target-cpu=native tools/compare/resvg.rs --extern resvg="$r/libresvg.rlib" $(find "$r/build" -type d -name out -printf ' -L dependency=%p') -L dependency="$r/deps" -o "$out/resvg"
t=${TVG_BUILD:-$out/tvg}
if [ ! -f "$t/build.ninja" ]; then
    CC=cc CXX=c++ meson setup "$t" .ref/thorvg -Dbuildtype=release -Dloaders=svg -Dpartial=false -Dsimd=true -Dcpp_args=-march=native
fi
ninja -C "$t" -j "${JOBS:-4}"
c++ -O3 -march=native -I.ref/thorvg/inc -I"$t/inc" tools/compare/thorvg.cpp -L"$t/src" -Wl,-rpath,"$(realpath "$t/src")" -lthorvg-1 -o "$out/thorvg"
