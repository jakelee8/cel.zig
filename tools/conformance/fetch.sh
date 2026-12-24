#!/bin/sh
# Puts the checkout DIR at the commit ID of the repository URL, and writes ID to
# STAMP. A checkout or a STAMP that is there already is left alone.
set -eu
dir=$1 url=$2 id=$3 stamp=$4

git init --quiet "$dir"
if [ "$(git -C "$dir" rev-parse --quiet --verify HEAD || :)" != "$id" ]; then
    git -C "$dir" fetch --quiet --depth 1 "$url" "$id"
    git -C "$dir" checkout --quiet --detach "$id"
fi
# STAMP is an input of the extraction, which runs again when it is written.
if [ "$(cat "$stamp" 2>/dev/null || :)" != "$id" ]; then
    echo "$id" >"$stamp"
fi
