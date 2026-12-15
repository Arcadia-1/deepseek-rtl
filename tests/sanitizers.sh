#!/bin/sh
# A later passing packed test must never hide a broken index test.
set -eu
runner="$PWD/scripts/sanitizers.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
cd "$fixture"
mkdir -p full/tests
echo 'int main(void) { return 0; }' > full/tests/packed.c

expect_failure() {
    printf '%s\n' "$1" > full/tests/index.c
    if sh "$runner" >output 2>&1; then
        echo "Sanitizer gate accepted: $1" >&2
        exit 1
    fi
    if ! grep -Fq "$2" output; then
        cat output >&2
        exit 1
    fi
}
expect_failure '#error intentional_compile_error' intentional_compile_error
expect_failure '#include <stdio.h>
int main(void) { puts("intentional_exit"); return 23; }' intentional_exit
expect_failure '#include <limits.h>
int main(void) { volatile int n = INT_MAX; n += 1; return 0; }' 'runtime error: signed integer overflow'
