#!/bin/bash
# P7-f final regression chain (serial, one vvp at a time)
cd /c/Users/HXF/Desktop/YX || exit 1
V=out/sim/p7_credit_20261203_145920.vvp
G="+GOLDEN_IDX=out/goldens/vp_720_5f/idx.mem +GOLDEN_FB=out/goldens/vp_720_5f/fb.mem"
L=out/sim/p7f_reg_chain.log
echo "=== P7F CHAIN START $(date) ===" > $L
run7() {
  tag=$1; shift
  echo "=== START p7_$tag $(date) args=$*" >> $L
  D:/iverilog/bin/vvp.exe $V +STREAM=out/vp_720_5f.yxv2 +WD=18000000 $G "$@" > out/sim/p7f_$tag.log 2>&1
  rc=$?
  echo "=== DONE p7_$tag rc=$rc $(date) $(grep -a 'TB-SUMMARY' out/sim/p7f_$tag.log | tail -1)" >> $L
}
run7 default
run7 cap0rel  +CR_CAP=0 +CR_CAP_REL=3000
run7 cap4096  +CR_CAP=4096
run7 cap8192  +CR_CAP=8192
run7 loss7    +CR_LOSS=7
run7 silent20 +CR_SILENT=20000
for e in p6_e2e bboard_key bboard_sys bboard_sys_eth eth_stress eth_rx; do
  echo "=== START $e $(date)" >> $L
  powershell -NoProfile -ExecutionPolicy Bypass -File tools/sim/run_sim.ps1 -Entry $e >> $L 2>&1
  echo "=== DONE $e rc=$? $(date) $(grep -a 'VERDICT' $L | tail -1)" >> $L
done
echo "=== P7F CHAIN DONE $(date) ===" >> $L
