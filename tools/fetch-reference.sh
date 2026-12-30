#!/usr/bin/env bash
# Fetch the resvg revision whose test pictures zvg is scored against, into .ref/resvg.
set -e
cd "$(dirname "$0")/.."
rev=d41a95de76ff69987529b0e1d1d04f510a613bb7
[ -d .ref/resvg ] && exit 0
mkdir -p .ref/resvg && cd .ref/resvg
git init -q && git remote add origin https://github.com/linebender/resvg
git fetch -q --depth 1 origin "$rev" && git checkout -q FETCH_HEAD
