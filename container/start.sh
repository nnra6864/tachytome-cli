#!/bin/sh
# What the container runs: a daemon other machines can pair with, a farm if TACHYTOME_FARM is on.
set -eu
tachytome remote on
tachytome farm "$TACHYTOME_FARM"
# With a terminal it would attach to a daemon in the background instead of being one.
exec tachytome </dev/null
