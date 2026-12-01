#!/bin/bash
# sweep_cap.sh — P7-b 补强 §2.1：+CR_CAP=N 窄带扫描（同一 vvp，只变 plusarg）
#
# 用法： bash tools/sim/sweep_cap.sh <p7_credit.vvp> [并发数]
#
# 用例（7 档）：
#   cap0      +CR_CAP=0            WD=1M   只验"A 完全停发、不死锁、不多发一片"
#   cap0rel   +CR_CAP=0 +CR_CAP_REL=3000  WD=10M 3ms 后解除钳位 → 必须跑完全流
#   cap1472 / cap2944 / cap6144 / cap8192 / cap16384   WD=10M
#
# ★ WD 口径（实测标定，勿改小）：p7_credit 的**流**在 4.92M 拍跑完，但 GATE 要求
#   frames_done=5（渲染收尾），实测整轮需 9,264,107 拍（r_probe2 的 CNT 总数）。
#   取 WD=10M 留 8% 裕量。WD=6M 会在渲染收尾段被掐断 → dec_frames=4、bytes 未排空
#   → 假 FAIL（cap0rel 首轮实测踩过）。
#
# 判据：drop=0 全档；有效档平均速率随 N 单调不减；N=0 档 a_pkt=0 且 mode 仍为 CREDIT。
# 注：N=16384 等于不钳位（B FIFO 就是 16384），即基线档。
cd /c/Users/HXF/Desktop/YX || exit 1
VVP=${1:?usage: sweep_cap.sh <p7_credit.vvp> [parallel]}
PAR=${2:-3}

GOLD="+GOLDEN_IDX=out\\goldens\\vp_720_5f\\idx.mem +GOLDEN_FB=out\\goldens\\vp_720_5f\\fb.mem"

run_one() {
    local tag=$1; shift
    cmd //c "D:\\iverilog\\bin\\vvp.exe $VVP +STREAM=out/vp_720_5f.yxv2 $GOLD $* > out\\sim\\sweep_$tag.log 2>&1"
    echo "DONE $tag"
}

launch=0
run_one cap0    "+CR_CAP=0 +WD=1000000" &
launch=$((launch+1))
for spec in "cap0rel:+CR_CAP=0 +CR_CAP_REL=3000 +WD=10000000" \
            "cap1472:+CR_CAP=1472 +WD=1000000" \
            "cap2944:+CR_CAP=2944 +WD=10000000" \
            "cap6144:+CR_CAP=6144 +WD=10000000" \
            "cap8192:+CR_CAP=8192 +WD=10000000" \
            "cap16384:+CR_CAP=16384 +WD=10000000"; do
    tag=${spec%%:*}; args=${spec#*:}
    run_one "$tag" "$args" &
    launch=$((launch+1))
    if [ $((launch % PAR)) -eq 0 ]; then wait; fi
done
wait

echo "===== CAP SWEEP SUMMARY ====="
printf "%-9s %-5s %-5s %-8s %-10s %-7s %-6s %s\n" TAG ok drop bytes t_clk100 MBps mode summary
for tag in cap0 cap0rel cap1472 cap2944 cap6144 cap8192 cap16384; do
    L=out/sim/sweep_$tag.log
    [ -f "$L" ] || { echo "$tag MISSING"; continue; }
    ok=$(grep -a "GATE-ETH" "$L" | tail -1 | sed -n 's/.*ok=\([0-9]*\).*/\1/p')
    drop=$(grep -a "GATE-ETH" "$L" | tail -1 | sed -n 's/.*drop=\([0-9]*\).*/\1/p')
    bytes=$(grep -a "GATE-ETH" "$L" | tail -1 | sed -n 's/.*bytes=\([0-9]*\).*/\1/p')
    t=$(grep -a "E2ETX done" "$L" | tail -1 | sed -n 's/.*t=\([0-9]*\).*/\1/p')
    mode=$(grep -a "POLLCR" "$L" | tail -1 | sed -n 's/.*mode=\([0-9]*\).*/\1/p')
    sum=$(grep -a "TB-SUMMARY" "$L" | tail -1 | tr -d '\r' | sed 's/^[ =:]*//')
    mb=""
    if [ -n "$t" ] && [ "$t" != "0" ]; then
        mb=$(awk -v b=297989 -v t="$t" 'BEGIN{printf "%.2f", b/(t/1e8)/1e6}')
    fi
    printf "%-9s %-5s %-5s %-8s %-10s %-7s %-6s %s\n" "$tag" "${ok:--}" "${drop:--}" "${bytes:--}" "${t:---}" "${mb:---}" "${mode:--}" "$sum"
done

echo
echo "===== 稳态证据（各档最后一条 POLLCR）====="
for tag in cap0 cap0rel cap1472 cap2944 cap6144 cap8192 cap16384; do
    L=out/sim/sweep_$tag.log
    [ -f "$L" ] || continue
    echo "[$tag] $(grep -a 'POLLCR' "$L" | tail -1 | cut -c1-200)"
done