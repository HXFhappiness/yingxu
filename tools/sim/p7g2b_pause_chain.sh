#!/bin/bash
# P7-g2b 暂停/恢复用例链（串行）。每个入口独立编译+运行，日志写独立目录。
# 顺序：帧体 2ms（主用例）→ 1ms → 20ms → 100ms → 帧头 → KEY 帧 → 负对照(必须FAIL)
cd /c/Users/HXF/Desktop/YX || exit 1
TAG=$(date +%Y%m%d_%H%M%S); OD=out/sim/p7g2b_$TAG; mkdir -p $OD; L=$OD/chain.log
echo "=== P7G2B PAUSE CHAIN START $(date) tag=$TAG ===" > $L
git -C /d/yingxu-repo log --oneline -1 >> $L 2>/dev/null

entry() {
  e=$1
  echo "=== START $e $(date)" >> $L
  powershell -NoProfile -ExecutionPolicy Bypass -File tools/sim/run_sim.ps1 -Entry $e >> $L 2>&1
  rc=$?
  v=$(grep -a 'VERDICT:' $L | tail -1)
  echo "=== DONE $e rc=$rc $(date) $v" >> $L
  case "$v" in *" PASS "*) return 0;; *) return 1;; esac
}
entry_must_fail() {
  e=$1
  echo "=== START-NEG $e $(date)" >> $L
  powershell -NoProfile -ExecutionPolicy Bypass -File tools/sim/run_sim.ps1 -Entry $e >> $L 2>&1
  rc=$?
  v=$(grep -a 'VERDICT:' $L | tail -1)
  echo "=== DONE-NEG $e rc=$rc $(date) $v" >> $L
  case "$v" in *" FAIL "*) echo "=== NEG-OK $e" >> $L; return 0;; *) echo "=== NEG-BAD $e" >> $L; return 1;; esac
}

entry a_soak_3x2   || { echo "=== ABORT a_soak_3x2 $(date) ===" >> $L; exit 1; }
entry a_soak_p1ms  || { echo "=== ABORT p1ms $(date) ===" >> $L; exit 1; }
entry a_soak_p20ms || { echo "=== ABORT p20ms $(date) ===" >> $L; exit 1; }
entry a_soak_p100ms|| { echo "=== ABORT p100ms $(date) ===" >> $L; exit 1; }
entry a_soak_hdr   || { echo "=== ABORT hdr $(date) ===" >> $L; exit 1; }
entry a_soak_key   || { echo "=== ABORT key $(date) ===" >> $L; exit 1; }
entry_must_fail a_soak_noc || { echo "=== ABORT-NEG noc $(date) ===" >> $L; exit 1; }
echo "=== P7G2B PAUSE CHAIN DONE $(date) ===" >> $L
