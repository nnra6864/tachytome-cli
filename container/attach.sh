#!/bin/sh
# Attaches to the tachytome container on this machine, or runs a tachytome command in it:
#   ./attach.sh                          its panel, the last line shows the keys
#   ./attach.sh pair                     a code to pair with
#   ./attach.sh add 192.168.1.21 123456  a device for the farm
# If several run, -c <container> before the rest picks one.
set -eu

label=com.nnstdios.tachytome
wanted=
if [ "${1:-}" = -c ]; then
    [ $# -ge 2 ] || { echo "-c needs the name of a container" >&2; exit 2; }
    wanted=$2
    shift 2
fi

# Podman and docker can both be there, the one that has the container counts.
engine=
names=
for try in podman docker; do
    command -v "$try" >/dev/null || continue
    found=$("$try" ps --filter "label=$label" --format '{{.Names}}') || continue
    [ -z "$wanted" ] || found=$(printf '%s\n' "$found" | grep -Fx -- "$wanted") || continue
    [ -n "$found" ] || continue
    engine=$try
    names=$found
    break
done
if [ -z "$engine" ]; then
    echo "No running tachytome container${wanted:+ called $wanted}, start one with: podman compose up -d device" >&2
    exit 1
fi
if [ "$(printf '%s\n' "$names" | wc -l)" -gt 1 ]; then
    echo "Several are running, pick one with -c:" >&2
    printf '%s\n' "$names" >&2
    exit 1
fi

# `up` without --build keeps the old image. The binary is as old as the build, git gives what it pulls the time of the pull.
root=$(dirname -- "$0")/..
built=$("$engine" exec "$names" stat -c %Y /usr/local/bin/tachytome 2>/dev/null) || built=
if [ -n "$built" ] && [ -n "$(find "$root/src" "$root/build.zig" "$root/build.zig.zon" -newermt "@$built" 2>/dev/null)" ]; then
    service=$("$engine" inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$names")
    echo "The container is older than the source here, this updates it: $engine compose up -d --build $service" >&2
fi

tty=-i
if [ -t 0 ] && [ -t 1 ]; then tty=-it; fi
since=$(date +%s)
code=0
"$engine" exec "$tty" -e "TERM=${TERM:-xterm}" "$names" tachytome "$@" || code=$?

# Ctrl+C stops the daemon, and the engine would start it again right away.
if [ $# -eq 0 ] && "$engine" logs --since "$since" "$names" 2>&1 | grep -q 'asked to stop'; then
    "$engine" stop "$names" >/dev/null
    printf '\nStopped, start it again with: %s start %s\n' "$engine" "$names"
    exit 0
fi
exit "$code"
