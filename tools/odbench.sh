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
#   STEPS="900 1500 2575" ./odbench.sh   # choose the caps (MHz)
#
# Default caps stop at the VBIOS default (2364). Caps of 2600+ have been seen
# to silently collapse memory DPM within seconds to minutes (README Warnings),
# and in a VM only a GPU reset you may not be able to do clears it — so they
# need ALLOW_2600=1 as well.
#
# Ends with `r` + `c` (VBIOS default clocks). If you pin a soft max at boot
# (tools/v620-coreclk.service), restart that unit afterwards.
set -u
CONTAINER="${1:-}"
STEPS="${STEPS:-900 1500 2364}"
for s in $STEPS; do
    [[ "$s" =~ ^[0-9]+$ ]] && [ "$s" -ge 500 ] && [ "$s" -le 2650 ] || { echo "bad step: $s (500-2650)"; exit 1; }
    if [ "$s" -ge 2600 ] && [ "${ALLOW_2600:-0}" != 1 ]; then
        echo "refusing $s MHz: 2600+ can silently collapse memory DPM (see README). Set ALLOW_2600=1 to run it."
        exit 1
    fi
done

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

for s in $STEPS; do run_at "$s"; done
od_all r
echo "restored VBIOS default clocks"
echo "SMU wedge count (must be 0): $(dmesg | grep -c 'not done with')"
