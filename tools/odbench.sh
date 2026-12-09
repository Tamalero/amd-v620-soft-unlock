#!/bin/bash
# Verify V620 core-clock control by measuring fp16 matmul TFLOPS at several
# OverDrive caps. If throughput scales with the cap, the unlock is working.
# (An idle card reports 0 MHz, so a clock reading alone proves little; read
# clocks under load, or use this benchmark.)
#
# The cap is applied to EVERY V620 (PCI device id 0x73a1), so it does not
# matter which one PyTorch picks as device 0. Cards are found by device id,
# never by card index — card0 is not necessarily a V620.
#
# Usage:
#   ./odbench.sh                 # python3 with torch+ROCm on this machine
#   ./odbench.sh <container>     # run the benchmark inside a docker container
#
# Ends with `r` + `c` (VBIOS default clocks). If you pin a soft max at boot
# (tools/v620-coreclk.service), restart that unit afterwards.
set -u
CONTAINER="${1:-}"

CARDS=()
for c in /sys/class/drm/card[0-9]*; do
    [[ "$c" =~ card[0-9]+$ ]] || continue
    [ "$(cat "$c/device/device" 2>/dev/null)" = "0x73a1" ] && CARDS+=("$c/device")
done
[ ${#CARDS[@]} -gt 0 ] || { echo "no V620 found"; exit 1; }
echo "V620s: ${CARDS[*]}"

cat > /tmp/bench.py <<'PY'
import torch, time
a = torch.randn(4096, 4096, device="cuda", dtype=torch.float16)
b = torch.randn(4096, 4096, device="cuda", dtype=torch.float16)
for _ in range(10):
    a @ b
torch.cuda.synchronize()
t = time.time()
for _ in range(200):
    a @ b
torch.cuda.synchronize()
el = time.time() - t
print(f"TFLOPS: {200*2*4096**3/el/1e12:.2f}")
PY

if [ -n "$CONTAINER" ]; then
    docker cp /tmp/bench.py "$CONTAINER":/tmp/bench.py >/dev/null
    bench() { docker exec "$CONTAINER" python3 /tmp/bench.py; }
else
    bench() { python3 /tmp/bench.py; }
fi

od_all() {
    local d
    for d in "${CARDS[@]}"; do
        echo "$1" > "$d/pp_od_clk_voltage" && echo c > "$d/pp_od_clk_voltage"
    done
}

run_at () {
    echo "== core soft max $1 MHz =="
    od_all "s 1 $1"
    sleep 1
    bench
}

run_at 900
run_at 1500
run_at 2650   # short run only; see README "Warnings" before running 2600+ for long
od_all r
echo "restored VBIOS default clocks"
echo "SMU wedge count (must be 0): $(dmesg | grep -c 'not done with')"
