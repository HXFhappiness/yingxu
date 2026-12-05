#!/bin/bash
# P7-g2a post-fix regression chain (serial, one vvp at a time).
# Order: sdctrl_sanity -> a_soak_10 gate -> a_soak_3x2 -> p7_credit six modes ->
#        six B vp entries -> two negative controls (must FAIL).
# Aborts on the first non-PASS so a failure is not buried under hours of runs.
# Logs are unique per chain run (no overwrite): out/sim/p7g2a_chain_<tag>/
# Resume support: P7G2A_SKIP="entry1 entry2" skips entries whose PASS was already
# recorded in the same RTL state (P7G2A_SKIP_SRC=<chain dir>); the skip is logged.
cd /c/Users/HXF/Desktop/YX || exit 1
TAG=$(date +%Y%m%d_%H%M%S)
OD=out/sim/p7g2a_chain_$TAG
mkdir -p $OD
L=$OD/chain.log
SKIPS=" $P7G2A_SKIP "
echo "=== P7G2A CHAIN START $(date) tag=$TAG ===" > $L
[ -n "$SKIPS" ] && echo "=== SKIP-LIST [$SKIPS] source=$P7G2A_SKIP_SRC (same RTL state)" >> $L
echo "RTL: $(grep -c 'get && ix_rdy' src/user_source/hdl_source/media/vp/yx_vp_ixdec.v) ixdec-gate, $(grep -c 'pend_fd' src/user_source/hdl_source/media/vp/yx_vp_ixbuf.v) pend_fd refs" >> $L

entry() {
  e=$1
  case "$SKIPS" in *" $e "*)
    echo "=== SKIP $e $(date) (PASS recorded in $P7G2A_SKIP_SRC, same RTL)" >> $L; return 0;;
  esac
  echo "=== START $e $(date)" >> $L
  powershell -NoProfile -ExecutionPolicy Bypass -File tools/sim/run_sim.ps1 -Entry $e >> $L 2>&1
  rc=$?
  v=$(grep -a 'VERDICT:' $L | tail -1)
  echo "=== DONE $e rc=$rc $(date) $v" >> $L
  case "$v" in *" PASS "*) return 0;; *) return 1;; esac
}

# negative control: the entry is required to end with verdict FAIL (not a harness crash)
entry_must_fail() {
  e=$1
  echo "=== START-NEG $e $(date)" >> $L
  powershell -NoProfile -ExecutionPolicy Bypass -File tools/sim/run_sim.ps1 -Entry $e >> $L 2>&1
  rc=$?
  v=$(grep -a 'VERDICT:' $L | tail -1)
  echo "=== DONE-NEG $e rc=$rc $(date) $v" >> $L
  case "$v" in *" FAIL "*) echo "=== NEG-OK $e (FAIL as expected)" >> $L; return 0;;
                  *) echo "=== NEG-BAD $e (expected FAIL)" >> $L; return 1;; esac
}

# B board sanity first (seconds, no vp RTL)
entry sdctrl_sanity || { echo "=== ABORT sdctrl_sanity $(date) ===" >> $L; exit 1; }

# gate first
entry a_soak_10 || { echo "=== ABORT a_soak_10 $(date) ===" >> $L; exit 1; }
entry a_soak_3x2 || { echo "=== ABORT a_soak_3x2 $(date) ===" >> $L; exit 1; }

# fresh p7_credit vvp (B RTL changed)
echo "=== COMPILE p7_credit $(date)" >> $L
powershell -NoProfile -ExecutionPolicy Bypass -File tools/sim/run_sim.ps1 -Entry p7_credit -CompileOnly > $OD/p7compile.log 2>&1
V=$(grep -a 'COMPILE-OK vvp=' $OD/p7compile.log | sed 's/.*vvp=//')
if [ -z "$V" ]; then echo "=== ABORT p7 compile $(date) ===" >> $L; exit 1; fi
G="+GOLDEN_IDX=out/goldens/vp_720_5f/idx.mem +GOLDEN_FB=out/goldens/vp_720_5f/fb.mem"
run7() {
  tag=$1; shift
  echo "=== START p7_$tag $(date) args=$*" >> $L
  D:/iverilog/bin/vvp.exe "$V" +STREAM=out/vp_720_5f.yxv2 +WD=18000000 $G "$@" > $OD/p7_$tag.log 2>&1
  rc=$?
  s=$(grep -a 'TB-SUMMARY' $OD/p7_$tag.log | tail -1)
  echo "=== DONE p7_$tag rc=$rc $(date) $s" >> $L
  case "$s" in *"ALL PASS"*) return 0;; *) return 1;; esac
}
run7 default      || { echo "=== ABORT p7 default $(date) ===" >> $L; exit 1; }
run7 cap0rel  +CR_CAP=0 +CR_CAP_REL=3000 || { echo "=== ABORT p7 cap0rel $(date) ===" >> $L; exit 1; }
run7 cap4096  +CR_CAP=4096 || { echo "=== ABORT p7 cap4096 $(date) ===" >> $L; exit 1; }
run7 cap8192  +CR_CAP=8192 || { echo "=== ABORT p7 cap8192 $(date) ===" >> $L; exit 1; }
run7 loss7     +CR_LOSS=7  || { echo "=== ABORT p7 loss7 $(date) ===" >> $L; exit 1; }
run7 silent20  +CR_SILENT=20000 || { echo "=== ABORT p7 silent20 $(date) ===" >> $L; exit 1; }

for e in p6_e2e bboard_key bboard_sys bboard_sys_eth eth_stress eth_rx; do
  entry $e || { echo "=== ABORT $e $(date) ===" >> $L; exit 1; }
done

# negative controls: a corrupt byte and an insufficient inter-segment gap must FAIL
entry_must_fail a_soak_bad    || { echo "=== ABORT-NEG a_soak_bad $(date) ===" >> $L; exit 1; }
entry_must_fail a_loop_gapneg || { echo "=== ABORT-NEG a_loop_gapneg $(date) ===" >> $L; exit 1; }

echo "=== P7G2A CHAIN DONE $(date) ===" >> $L
