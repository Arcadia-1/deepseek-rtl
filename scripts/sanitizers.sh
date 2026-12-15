#!/bin/sh
# Run from the checkout root on a Linux software worker.
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
run_case() {
    src=$1
    shift
    "${CC:-cc}" -O1 -g -std=c11 -fno-builtin -ffp-contract=off \
        -fsanitize=address,undefined -fno-sanitize-recover=all \
        "$@" "full/tests/$src.c" -o "$out/test"
    "$out/test"
}
run_case index
run_case packed
run_case packed -DREDUCED
