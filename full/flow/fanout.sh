#!/bin/sh
# Check that a high fanout is visible to the exact OpenSTA counter used by CI.
set -eu
d=$1
cp full/flow/fanout.tcl "$d/"
for n in 8 24; do
    {
        echo "module fanout(clk, d, y);"
        echo "input clk, d; output [$((n - 1)):0] y; wire branch;"
        echo "BUFX2_9TSVT driver (.A(d), .Y(branch));"
        i=0
        while [ "$i" -lt "$n" ]; do
            echo "BUFX2_9TSVT u$i (.A(branch), .Y(y[$i]));"
            i=$((i+1))
        done
        echo "endmodule"
    } >"$d/fanout.v"
    log=$d/fanout-$n.log
    docker run --network none --rm -e PERIOD=10 -v "$PWD/$d:/work:ro" -w /work \
        ds1214-opensta:local fanout.tcl >"$log" 2>&1
    cat "$log"
    if grep -E 'Error:|Warning:' "$log"; then exit 1; fi
    if [ "$n" = 8 ]; then
        grep -qx 'DS_FANOUT_CONTROL 0' "$log"
    else
        grep -Exq 'DS_FANOUT_CONTROL [1-9][0-9]*' "$log"
    fi
done
