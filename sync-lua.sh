#!/bin/sh
# Copies the files of Tachytome that the daemon runs into lua/tachytome and lists them in lua/files.zig.
# ./sync-lua.sh [--check] [<tachytome folder>], --check only says whether the copies are old.
set -e
check=
if [ "$1" = "--check" ]; then
    check=1
    shift
fi
from=${1:-${XDG_CONFIG_HOME:-$HOME/.config}/mpv/scripts/tachytome}
cd "$(dirname "$0")"
export LC_ALL=C

if [ ! -f "$from/src/engine.lua" ]; then
    echo "no Tachytome in $from" >&2
    exit 2
fi
new=$(mktemp -d)
trap 'rm -rf "$new"' EXIT
mkdir -p "$new/tachytome"

# Every module engine.lua needs, and what those need.
modules() {
    seen=" "
    left="engine"
    while [ -n "$left" ]; do
        name=${left%% *}
        case $left in *\ *) left=${left#* } ;; *) left= ;; esac
        case $seen in *" $name "*) continue ;; esac
        seen="$seen$name "
        for found in $(sed -n "s/.*require *(\{0,1\}['\"]src\.\([a-z0-9_]*\)['\"].*/\1/p" "$from/src/$name.lua"); do
            left="${left:+$left }$found"
        done
    done
    for name in $seen; do echo "src/$name.lua"; done
}

{
    modules
    cd "$from"
    find lang packs/tachytome presets menus -type f
    ls wiki/*/options.md
    echo tachytome.conf
} | sort > "$new/list"

while read -r file; do
    mkdir -p "$new/tachytome/$(dirname "$file")"
    cp "$from/$file" "$new/tachytome/$file"
done < "$new/list"
chmod -R u=rwX,go=rX "$new/tachytome"

{
    echo "//! The Lua the daemon runs. Made by sync-lua.sh, don't edit."
    echo
    echo "/// A file by the path Lua knows it under."
    echo "pub const File = struct { path: []const u8, text: []const u8 };"
    echo
    echo "pub const host = @embedFile(\"host.lua\");"
    echo "pub const json = @embedFile(\"json.lua\");"
    echo
    echo "/// The files of Tachytome, sorted by path."
    echo "pub const tachytome = [_]File{"
    while read -r file; do
        echo "    .{ .path = \"$file\", .text = @embedFile(\"tachytome/$file\") },"
    done < "$new/list"
    echo "};"
} > "$new/files.zig"

if [ -n "$check" ]; then
    if diff -rq "$new/tachytome" lua/tachytome && cmp -s "$new/files.zig" lua/files.zig; then exit 0; fi
    echo "lua/ is older than $from, run ./sync-lua.sh" >&2
    exit 1
fi
rm -rf lua/tachytome
cp -r "$new/tachytome" lua/tachytome
cp "$new/files.zig" lua/files.zig
echo "$(wc -l < "$new/list") files"
