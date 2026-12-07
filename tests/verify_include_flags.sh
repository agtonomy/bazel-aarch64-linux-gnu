#!/bin/bash
# Verifies that no -isystem directory in //:hello_cc's compile command ends in "/".
#
# Tools that read the toolchain's flags, such as rules_lint's clang-tidy aspect, find GCC's own
# header directory (lib/gcc/<target>/<version>/include) by its final path component. With a
# trailing slash that component is empty, so they miss it, and clang-tidy then fails parsing GCC's
# intrinsics headers. Each argument is a --config, or an empty string for the default configuration.
set -euo pipefail

if [ "$#" -eq 0 ]; then
    echo "usage: $0 <config> [<config> ...]" >&2
    exit 2
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
n=0
for CONFIG in "$@"; do
    n=$((n + 1))
    ARGS=()
    if [ -n "$CONFIG" ]; then
        ARGS=(--config="$CONFIG")
    fi

    # Written to a file, not piped: see verify_toolchain.sh for the race a pipe causes.
    OUT="$TMP/aquery.$n.json"
    bazel aquery 'mnemonic("CppCompile", //:hello_cc)' "${ARGS[@]}" --output=jsonproto > "$OUT"

    mapfile -t dirs < <(jq -r '.actions[].arguments as $a
        | range(0; ($a | length) - 1) | select($a[.] == "-isystem") | $a[. + 1]' "$OUT")
    if [ "${#dirs[@]}" -eq 0 ]; then
        echo "::error::${CONFIG:-default}: found no -isystem flags; the check would pass vacuously" >&2
        fail=1
        continue
    fi

    echo "Verifying: ${CONFIG:-default} (${#dirs[@]} -isystem directories)"
    for dir in "${dirs[@]}"; do
        if [[ "$dir" == */ ]]; then
            echo "::error::${CONFIG:-default}: -isystem directory ends in '/': $dir" >&2
            fail=1
        fi
    done
done

exit "$fail"
