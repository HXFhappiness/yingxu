#!/bin/bash
# sweep_cap.sh — P7-b 补强 §2.1：+CR_CAP=N 窄带扫描（同一 vvp，只变 plusarg）
#
# 用法： bash tools/sim/sweep_cap.sh <vvp> <并发数> [额外 plusarg ...]
#   例： bash tools/sim/sweep_cap.sh out/sim/p7_credit_xxx.vvp 3
#
# 产出： out/sim/sweep_cap<tag>.log + 末尾汇总表（从日志抓 E2ETX/GATE-ETH/SUMMARY）
# 判据（用户指定）：drop=0；平均速率随 N 单调不减；N=0 完全停发但不死锁；不多发一片。
cd /c/Users/HXF/Desktop/YX || exit 1
VVP=${1:?usage: sweep_cap.sh <vvp> <parallel> [extra plusargs]}
PAR=${2:-3}
shift 2 2>/dev/null
EXTRA="$*"

GOLD="+GOLDEN_IDX=out\\goldens\\vp_720_5f\\idx.mem +GOLDEN_FB=out\\goldens\\vp_720_5f\\fb.mem"

run_one() {
    local tag=$1; shift
    local args="$*"
    cmd //c "D:\\iverilog\\bin\\vvp.exe $VVP +STREAM=out/vp_720_5f.yxv2 $GOLD $args > out\\sim\\sweep_$tag.log 2>&1"
    echo "DONE $tag"
}

# 基线档 = 16384（钳位等于不钳：B FIFO 就是 16384）
launch=0
for N in 0 1472 2944 6144 8192 16384; do
    # N=0：只给 1M 拍（A 必须完全不发，10 ms 足够判停发/无 X）
    if [ "$N" = "0" ]; then WD=1000000; else WD=7000000; fi
    run_one "cap$N" "+CR_CAP=$N +WD=$WD $EXTRA" &
    launch=$((launch+1))
    if [ $((launch % PAR)) -eq 0 ]; then wait; fi
done
wait

echo "===== CAP SWEEP SUMMARY ====="
printf "%-8s %-8s %-8s %-8s %-8s %-9s %s\n" CAP ok drop bytes t_clk100 MBps summary
for N in 0 1472 2944 6144 8192 16384; do
    L=out/sim/sweep_cap$N.log
    [ -f "$L" ] || { echo "$N MISSING"; continue; }
    ok=$(grep -a "GATE-ETH" "$L" | tail -1 | sed -n 's/.*ok=\([0-9]*\).*/\1/p')
    drop=$(grep -a "GATE-ETH" "$L" | tail -1 | sed -n 's/.*drop=\([0-9]*\).*/\1/p')
    bytes=$(grep -a "GATE-ETH" "$L" | tail -1 | sed -n 's/.*bytes=\([0-9]*\).*/\1/p')
    t=$(grep -a "E2ETX done" "$L" | tail -1 | sed -n 's/.*t=\([0-9]*\).*/\1/p')
    sum=$(grep -a "TB-SUMMARY" "$L" | tail -1 | tr -d '\r')
    mb=""
    if [ -n "$t" ] && [ "$t" != "0" ]; then
        mb=$(awk -v b=297989 -v t="$t" 'BEGIN{printf "%.2f", b/(t/1e8)/1e6}')
    fi
    printf "%-8s %-8s %-8s %-8s %-8s %-9s %s\n" "$N" "${ok:--}" "${drop:--}" "${bytes:--}" "${t:---}" "${mb:---}" "$sum"
done