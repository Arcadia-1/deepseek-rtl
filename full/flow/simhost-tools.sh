#!/bin/sh
# Optional source builds for the designated Linux worker only.
# Install into a new, user-owned prefix without modifying system packages.
set -eu
: "${SIMHOST_TOOLS:?Set SIMHOST_TOOLS to a fresh absolute path on the shared Linux worker}"
case "$SIMHOST_TOOLS" in /*) ;; *) echo "Absolute path required" >&2; exit 2;; esac
jobs=${JOBS:-4}
mkdir "$SIMHOST_TOOLS"
cd "$SIMHOST_TOOLS"
fetch_source() {
    git init "$1"
    git -C "$1" fetch --depth=1 "https://github.com/$2.git" "$3"
    git -C "$1" checkout --detach FETCH_HEAD
    test "$(git -C "$1" rev-parse HEAD)" = "$3"
}
fetch_source yosys YosysHQ/yosys b4c586fd37d0ec61bb38fc1a85fd6a2fde48fcd1
git -C yosys submodule update --init --recursive
cmake -S yosys -B yosys-build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$SIMHOST_TOOLS"
cmake --build yosys-build --parallel "$jobs"
cmake --install yosys-build
fetch_source verilator verilator/verilator bbb60a403932a9f695cb6ff001ceb73de6ad9234
(
    cd verilator
    unset VERILATOR_ROOT
    autoconf
    ./configure --prefix="$SIMHOST_TOOLS"
    make -j"$jobs"
    make install
)
