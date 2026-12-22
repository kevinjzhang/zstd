#!/bin/bash
# zstd --adapt : before (44f70203f) vs after (#5200) on a real Linux host.
# usage : bench.sh setup | S1 .. S9 | host1 | host2 | cleanup
set -euo pipefail

W=/data/users/$USER/adapt_bench
B=$W/bin
R=$W/results
D=$W/data
SLOW=/mnt/adapt_slow

bench() {   # on 8 cores
    taskset -c 0-7 python3 "$W/zstd/tests/adapt_bench.py" --zstd "before=$B/zstd_before" --zstd "after=$B/zstd_after" \
        --repeat 3 --datagen "$B/datagen" "$@"
}

slowdev() { findmnt -no SOURCE "$SLOW"; }

# scope PROPERTY... -- COMMAND... : runs COMMAND as $USER in a transient cgroup with these limits
scope() {
    local props=()
    while [ "$1" != "--" ]; do props+=(-p "$1"); shift; done
    shift
    sudo systemd-run --quiet --scope "${props[@]}" -- sudo -u "$USER" -- "$@"
}

setup() {
    mkdir -p "$B" "$R" "$D" "$W/cache"
    cd "$W"
    lscpu | grep -E "Model name|^CPU\(s\)|Thread|NUMA node\(s\)"
    free -g | head -2
    findmnt -no SOURCE,FSTYPE /data
    gcc --version | head -1

    # build before first, from a pristine copy : the PR only changes programs/fileio.c and adds fileio_adapt.h
    if [ ! -d before ]; then
        cp -r zstd before
        cp before/before_fileio.c before/programs/fileio.c
        mv before/programs/fileio_adapt.h before/fileio_adapt.h.unused
    fi
    make -C before/programs -j"$(nproc)" zstd >/dev/null && cp before/programs/zstd "$B/zstd_before"
    make -C zstd/programs -j"$(nproc)" zstd MOREFLAGS=-Werror >/dev/null && cp zstd/programs/zstd "$B/zstd_after"
    make -C zstd/tests datagen >/dev/null && cp zstd/tests/datagen "$B/datagen"
    make -C zstd/tests test-adapt MOREFLAGS=-Werror
    "$B/zstd_before" -V
    "$B/zstd_after" -V

    # slow disk : ext4 on a loop device with direct I/O, so that cgroup io.max limits apply to it
    if ! mountpoint -q "$SLOW"; then
        truncate -s 64G "$W/slowdisk.img"
        local loop
        loop=$(sudo losetup --direct-io=on -f --show "$W/slowdisk.img")
        sudo mkfs.ext4 -q "$loop"
        sudo mkdir -p "$SLOW"
        sudo mount "$loop" "$SLOW"
        sudo chown "$USER" "$SLOW"
    fi
    local dev
    dev=$(slowdev)
    echo "slow disk : $dev on $SLOW"
    # a long backup fills the page cache, then writes at the speed of the disk : with a lot of memory,
    # the default dirty limits (gigabytes) would absorb a whole run, so keep them small during the benchmark
    [ -s "$W/sysctl.orig" ] || sysctl -n vm.dirty_ratio vm.dirty_background_ratio vm.dirty_bytes vm.dirty_background_bytes > "$W/sysctl.orig"
    sudo sysctl -q vm.dirty_background_bytes=$((32 << 20)) vm.dirty_bytes=$((128 << 20))
    echo "dirty limits : $(sysctl -n vm.dirty_bytes) / $(sysctl -n vm.dirty_background_bytes) bytes"
    echo "check write limit 50 MiB/s (buffered, like the benchmark) :"
    scope "IOWriteBandwidthMax=$dev 50M" -- dd if=/dev/zero of="$SLOW/ddtest" bs=1M count=600 conv=fsync 2>&1 | tail -1
    echo "check read limit 80 MiB/s :"
    scope "IOReadBandwidthMax=$dev 80M" -- dd if="$SLOW/ddtest" of=/dev/null bs=1M iflag=direct 2>&1 | tail -1
    rm -f "$SLOW/ddtest"

    # inputs
    cd "$D"
    if [ ! -s usr.tar ]; then
        # real files : binaries, libraries, text ; the first 4 GiB of /usr
        (set +o pipefail; tar -cf - -C / --exclude=usr/lib/debug usr 2>/dev/null | head -c 4G > usr.tar)
    fi
    if [ ! -s compressed.bin ]; then
        # already compressed data, like media or archives
        "$B/zstd_after" -q -1 -T0 -c usr.tar > compressed.bin
    fi
    ls -la "$D"
    echo "compression ratio at level 3 of each input :"
    for f in usr.tar compressed.bin; do
        echo "  $f : $(python3 -c "print(round($(head -c 512M $f | wc -c) / $(head -c 512M $f | "$B/zstd_after" -q -3 -T0 -c | wc -c), 2))")"
    done
    for p in 95 90; do
        echo "  datagen -P$p : $(python3 -c "print(round(512 * 2**20 / $("$B/datagen" -g512M -P$p | "$B/zstd_after" -q -3 -T0 -c | wc -c), 2))")"
    done
}

S1() {   # issue #2200 : tar backup from a disk to a slow HDD, -T12 on 6 cores
    mkdir -p "$SLOW/cache"
    scope "IOReadBandwidthMax=$(slowdev) 150M" "IOWriteBandwidthMax=$(slowdev) 50M" -- taskset -c 0-5 \
        python3 "$W/zstd/tests/adapt_bench.py" --zstd "before=$B/zstd_before" --zstd "after=$B/zstd_after" --repeat 3 \
        --title "S1 : #2200, backup from a 150 MiB/s disk to a 50 MiB/s disk, -T12 on 6 cores" \
        --data "zeros:2G,file:$D/usr.tar" --in-rate 0 --cold-input --out-file "$SLOW/out.zst" -T12 --levels 3,6,12 \
        --workdir "$SLOW/cache" --save "$R/S1.json"
}

S2() {   # upload over a slow network
    bench --title "S2 : upload over a 20 MiB/s network, -T8" \
        --data "zeros:1G,file:$D/usr.tar" --in-rate 0 --out-rate 20 -T8 --levels 3,6,12 --verify \
        --workdir "$W/cache" --save "$R/S2.json"
}

S3() {   # backup read from a slow disk
    mkdir -p "$SLOW/cache"
    scope "IOReadBandwidthMax=$(slowdev) 80M" -- taskset -c 0-7 \
        python3 "$W/zstd/tests/adapt_bench.py" --zstd "before=$B/zstd_before" --zstd "after=$B/zstd_after" --repeat 3 \
        --title "S3 : input read from an 80 MiB/s disk, -T8" \
        --data "zeros:1G,file:$D/usr.tar" --in-rate 0 --cold-input -T8 --levels 3,6,12 --verify \
        --workdir "$SLOW/cache" --save "$R/S3.json"
}

S4() {   # busy or containerized machine : 4 CPUs for 16 threads
    scope "CPUQuota=400%" "IOWriteBandwidthMax=$(slowdev) 100M" -- \
        python3 "$W/zstd/tests/adapt_bench.py" --zstd "before=$B/zstd_before" --zstd "after=$B/zstd_after" --repeat 3 \
        --title "S4 : 4 CPUs for -T16, output to a 100 MiB/s disk" \
        --data "zeros:1G,file:$D/usr.tar" --in-rate 0 --out-file "$SLOW/out.zst" -T16 --levels 3,6,9 \
        --workdir "$W/cache" --save "$R/S4.json"
}

S5() {   # bursty input
    bench --title "S5 : bursty input, 2 s at 400 MiB/s every 5 s, -T8" \
        --data "file:$D/usr.tar" --in-rate 400:2,0:3 -T8 --levels 3,9,15 --verify \
        --workdir "$W/cache" --save "$R/S5.json"
}

S6() {   # compression ratio drops : very compressible data, then real files
    scope "IOWriteBandwidthMax=$(slowdev) 50M" -- taskset -c 0-7 \
        python3 "$W/zstd/tests/adapt_bench.py" --zstd "before=$B/zstd_before" --zstd "after=$B/zstd_after" --repeat 3 \
        --title "S6 : compressible data, then real files, to a 50 MiB/s disk, -T8" \
        --data "datagen:2G:95,file:$D/usr.tar" --in-rate 0 --out-file "$SLOW/out.zst" -T8 --levels 3,6,12 \
        --workdir "$W/cache" --save "$R/S6.json"
}

S7() {   # compression ratio rises : already compressed data, then very compressible data
    bench --title "S7 : compressed data, then compressible data, output 40 MiB/s, -T8" \
        --data "file:$D/compressed.bin,datagen:2G:95" --in-rate 0 --out-rate 40 -T8 --levels 3,9,15 --verify \
        --workdir "$W/cache" --save "$R/S7.json"
}

S8() {   # conditions change during the run : each phase must last long enough for the fastest build
    bench --title "S8 : output 40 MiB/s, then 10 after 10 s, then 40 after 40 s, -T8" \
        --data "file:$D/usr.tar,file:$D/usr.tar" --in-rate 0 --out-rate 40:10,10:30,40 -T8 --levels 3,6,12 --verify \
        --workdir "$W/cache" --save "$R/S8.json"
}

S9() {   # compression ratio drops 9x : very compressible data, then already compressed data
    scope "IOWriteBandwidthMax=$(slowdev) 50M" -- taskset -c 0-7 \
        python3 "$W/zstd/tests/adapt_bench.py" --zstd "before=$B/zstd_before" --zstd "after=$B/zstd_after" --repeat 3 \
        --title "S9 : compressible data, then compressed data, to a 50 MiB/s disk, -T8" \
        --data "datagen:2G:95,file:$D/compressed.bin" --in-rate 0 --out-file "$SLOW/out.zst" -T8 --levels 3,9,15 \
        --workdir "$W/cache" --save "$R/S9.json"
}

run() {
    for s in "$@"; do
        echo "=== $s : $(date)"
        "$s"
    done
    echo "=== ALL DONE : $(date)"
}

cleanup() {
    if [ -s "$W/sysctl.orig" ]; then
        local orig
        mapfile -t orig < "$W/sysctl.orig"
        if [ "${orig[2]}" != 0 ]; then
            sudo sysctl -q vm.dirty_bytes="${orig[2]}" vm.dirty_background_bytes="${orig[3]}"
        else
            sudo sysctl -q vm.dirty_ratio="${orig[0]}" vm.dirty_background_ratio="${orig[1]}"
        fi
        mv "$W/sysctl.orig" "$W/sysctl.restored"
    fi
    if mountpoint -q "$SLOW"; then
        local loop
        loop=$(slowdev)
        sudo umount "$SLOW"
        sudo losetup -d "$loop"
    fi
    rm -f "$W/slowdisk.img"
}

case "${1:-}" in
    setup|cleanup|S1|S2|S3|S4|S5|S6|S7|S8|S9) "$1" ;;
    host1) run S1 S2 S3 S4 S9 ;;
    host2) run S5 S6 S7 S8 ;;
    host2b) run S8 ;;
    *) echo "usage: $0 setup | S1 .. S9 | host1 | host2 | host2b | cleanup"; exit 1 ;;
esac
