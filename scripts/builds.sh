#!/bin/sh
# Reads release tag names on standard input. Only vN.N.N-B tags count; B is the build.
# Usage: builds.sh newest      prints the highest build, or 0
#        builds.sh prune-list  prints the tags beyond the 30 highest builds
set -eu

# Prints "build tag" for each matching tag, highest build first.
numbered() {
    awk '/^v[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$/ { b = $0; sub(/.*-/, "", b); print b, $0 }' | sort -k1,1nr
}

case $#:${1:-} in
    1:newest) numbered | awk 'NR == 1 { b = $1 } END { print (NR ? b : 0) }' ;;
    1:prune-list) numbered | awk 'NR > 30 { print $2 }' ;;
    *)
        echo "usage: builds.sh newest|prune-list" >&2
        exit 1
        ;;
esac
