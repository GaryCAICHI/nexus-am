#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
APP="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
ROOT="$(cd -- "${APP}/../../.." && pwd)"

usage() {
  cat >&2 <<'EOF'
Usage:
  scripts/run_acceptance_test.sh functional OUTPUT_DIR
  scripts/run_acceptance_test.sh performance OUTPUT_DIR

The functional flow validates RVV and RVV-with-extension implementations of
2x2/4x4 ZF and MMSE kernels. The performance flow runs the accepted whole-core
profiles and writes cycle counts plus RVV-to-extension reductions to OUTPUT_DIR.
EOF
  exit 2
}

[[ $# -eq 2 ]] || usage
mode=$1
output_dir=$(realpath -m -- "$2")
case "$mode" in functional|performance) ;; *) usage ;; esac

[[ -f "${ROOT}/env.sh" ]] || { echo "missing xs-env environment: ${ROOT}/env.sh" >&2; exit 3; }
[[ -x "${ROOT}/NEMU/build/riscv64-nemu-interpreter" ]] || { echo "missing NEMU" >&2; exit 3; }
if [[ "$mode" == performance && ! -x "${ROOT}/XiangShan/build/emu" ]]; then
  echo "missing KMHv2 simulator: ${ROOT}/XiangShan/build/emu" >&2
  exit 3
fi
mkdir -p "$output_dir"

export XS_ENV_ROOT="$ROOT"
export MIMO_APP_DIR="$APP"
cd "$APP"

run_logged() {
  local name=$1
  shift
  echo "MIMO_ACCEPTANCE_CASE_BEGIN name=${name}"
  "$@" 2>&1 | tee "${output_dir}/${name}.log"
  echo "MIMO_ACCEPTANCE_CASE_PASS name=${name}"
}

if [[ "$mode" == functional ]]; then
  run_logged eq2-quality env MIMO_EQ2_QUALITY_TOL=11 TIMEOUT_SEC=900 \
    bash "$SCRIPT_DIR/run_eq2_quality_sweep.sh" acceptance

  run_logged zf4-rvv env MIMO_VALIDATE_TOL=11 TIMEOUT_SEC=900 MIMO_GATE_SKIP_ASM=1 \
    bash "$SCRIPT_DIR/run_zf4_rvv_current_best_gate.sh" acceptance-zf4-rvv
  run_logged zf4-ext env MIMO_VALIDATE_TOL=11 TIMEOUT_SEC=900 MIMO_GATE_SKIP_ASM=1 \
    bash "$SCRIPT_DIR/run_zf4_ext_packed_current_best_gate.sh" acceptance-zf4-ext
  run_logged mmse4-rvv env MIMO_VALIDATE_TOL=11 TIMEOUT_SEC=900 MIMO_GATE_SKIP_ASM=1 \
    bash "$SCRIPT_DIR/run_mmse4_rvv_current_best_gate.sh" acceptance-mmse4-rvv
  run_logged mmse4-ext env MIMO_VALIDATE_TOL=11 TIMEOUT_SEC=900 MIMO_GATE_SKIP_ASM=1 \
    bash "$SCRIPT_DIR/run_mmse4_ext_current_best_gate.sh" acceptance-mmse4-ext

  grep -q 'MIMO_EQ2_QUALITY_SWEEP_DONE' "${output_dir}/eq2-quality.log"
  grep -q 'MIMO_ZF4_RVV_ALIGNED_GATE_DONE' "${output_dir}/zf4-rvv.log"
  grep -q 'MIMO_ZF4_EXT_PACKED_HOT_GATE_PASS' "${output_dir}/zf4-ext.log"
  grep -q 'MIMO_MMSE4_RVV_CURRENT_BEST_GATE_DONE' "${output_dir}/mmse4-rvv.log"
  grep -q 'MIMO_MMSE4_EXT_CURRENT_BEST_GATE_DONE' "${output_dir}/mmse4-ext.log"
  printf 'test_item\tstatus\n2x2-ZF/MMSE\tPASS\n4x4-ZF\tPASS\n4x4-MMSE\tPASS\n' \
    > "${output_dir}/mimo-functional-summary.tsv"
  echo "MIMO_ACCEPTANCE_TEST_PASS mode=functional summary=${output_dir}/mimo-functional-summary.tsv"
  exit 0
fi

field_value() {
  local line=$1
  local key=$2
  awk -v key="$key" '{ for (i=1;i<=NF;++i) { split($i,a,"="); if (a[1]==key) { sub("^[^=]*=", "", $i); print $i; exit } } }' <<< "$line"
}

summary_value() {
  local file=$1
  local key=$2
  awk -F= -v key="$key" '$1==key { print $2; exit }' "$file"
}

worker_is_running() {
  local pid=$1
  local job_id=$2
  local state args
  kill -0 "$pid" 2>/dev/null || return 1
  state=$(ps -p "$pid" -o stat= 2>/dev/null | tr -d '[:space:]' || true)
  [[ -n "$state" && "$state" != Z* ]] || return 1
  args=$(ps -p "$pid" -o args= 2>/dev/null || true)
  [[ "$args" == *"$job_id"* ]]
}

declare -A CYCLE

run_submitted_case() {
  local backend=$1
  local kernel=$2
  shift 2
  local submit_output line job_id pid driver_log wall_line status raw_log
  local summary cycle done_status trap_state

  submit_output=$("$@" 2>&1)
  printf '%s\n' "$submit_output" | tee "${output_dir}/${backend}-${kernel}-submit.log"
  line=$(awk '/^MIMO_EMU_JOB_SUBMITTED / { out=$0 } END { print out }' <<< "$submit_output")
  job_id=$(field_value "$line" job_id)
  pid=$(field_value "$line" pid)
  driver_log=$(field_value "$line" driver_log)
  [[ -n "$job_id" && "$pid" =~ ^[0-9]+$ && -n "$driver_log" ]] || {
    echo "malformed MIMO submission: backend=${backend} kernel=${kernel}" >&2; return 1;
  }

  while worker_is_running "$pid" "$job_id"; do sleep 30; done
  for _ in $(seq 1 30); do
    grep -q 'MIMO_EMU_WALLTIME ' "$driver_log" 2>/dev/null && break
    sleep 2
  done
  wall_line=$(grep 'MIMO_EMU_WALLTIME ' "$driver_log" 2>/dev/null | tail -n 1 || true)
  status=$(field_value "$wall_line" status)
  raw_log=$(field_value "$wall_line" log)
  [[ "$status" == 0 && -f "$raw_log" ]] || {
    echo "incomplete MIMO run: job_id=${job_id} status=${status:-missing}" >&2; return 1;
  }

  summary="${output_dir}/${backend}-${kernel}-summary.txt"
  bash "$SCRIPT_DIR/summarize_emu_results.sh" --log "$raw_log" > "$summary"
  cycle=$(summary_value "$summary" roi_cycle)
  done_status=$(summary_value "$summary" done_status)
  trap_state=$(summary_value "$summary" trap)
  [[ "$cycle" =~ ^[0-9]+$ && "$done_status" == 0 && "$trap_state" == good ]] || {
    echo "invalid MIMO result: backend=${backend} kernel=${kernel}" >&2; return 1;
  }
  CYCLE["${backend}:${kernel}"]=$cycle
  printf '%s\t%s\t%s\t%s\t%s\n' "$backend" "$kernel" "$cycle" "$raw_log" "$summary" \
    >> "${output_dir}/mimo-performance-results.tsv"
}

printf 'implementation\tkernel\tcycle\traw_log\tsummary\n' > "${output_dir}/mimo-performance-results.tsv"

run_submitted_case rvv eq_zf_2x2 env \
  MIMO_USE_EQ2_ZF_DIRECT_H=1 MIMO_USE_EQ2_ZF_GUARD1_FINE_RECIP=1 \
  MIMO_USE_RVV_EQ2_IMPLICIT_VXRM=1 TIMEOUT_SEC=0 \
  bash "$SCRIPT_DIR/submit_eq2_rvv_official.sh" eq_zf_2x2 wide
run_submitted_case ext eq_zf_2x2 env \
  MIMO_USE_EQ2_ZF_DIRECT_H=1 MIMO_USE_EXT_EQ2_ZF_GUARD1_HYBRID=1 TIMEOUT_SEC=0 \
  bash "$SCRIPT_DIR/submit_eq2_ext_official.sh" eq_zf_2x2 m2
run_submitted_case rvv eq_mmse_2x2 env \
  MIMO_USE_RVV_EQ2_RI_SOA_OUTPUT=1 MIMO_USE_RVV_EQ2_STAGED_NARROW_BUILD=0 \
  MIMO_USE_RVV_EQ2_IMPLICIT_VXRM=0 MIMO_USE_RVV_EQ2_EARLY_RECIP_OVERLAP=1 \
  MIMO_USE_RVV_EQ2_MMSE_FULL_TRUNC_SCALE=1 TIMEOUT_SEC=0 \
  bash "$SCRIPT_DIR/submit_eq2_rvv_official.sh" eq_mmse_2x2 wide
run_submitted_case ext eq_mmse_2x2 env \
  MIMO_USE_EXT_EQ2_MMSE_ADAPTIVE_Q13=1 TIMEOUT_SEC=0 \
  bash "$SCRIPT_DIR/submit_eq2_ext_official.sh" eq_mmse_2x2 m2

run_submitted_case rvv eq_zf_4x4 env TIMEOUT_SEC=0 \
  bash "$SCRIPT_DIR/submit_zf4_rvv_aligned_official.sh"
run_submitted_case ext eq_zf_4x4 env TIMEOUT_SEC=0 \
  bash "$SCRIPT_DIR/submit_zf4_ext_packed_tol11_official.sh"
run_submitted_case rvv eq_mmse_4x4 env TIMEOUT_SEC=0 \
  bash "$SCRIPT_DIR/submit_mmse4_rvv_current_best_official.sh"
run_submitted_case ext eq_mmse_4x4 env TIMEOUT_SEC=0 \
  bash "$SCRIPT_DIR/submit_mmse4_ext_packed_rx4_m4_tol11_official.sh"

reductions="${output_dir}/mimo-performance-reductions.tsv"
printf 'kernel\trvv_cycle\text_cycle\treduction_percent\tstatus\n' > "$reductions"
failed=0
for kernel in eq_zf_2x2 eq_mmse_2x2 eq_zf_4x4 eq_mmse_4x4; do
  rvv=${CYCLE["rvv:${kernel}"]}
  ext=${CYCLE["ext:${kernel}"]}
  reduction=$(awk -v r="$rvv" -v e="$ext" 'BEGIN { printf "%.2f", (r-e)*100.0/r }')
  status=$(awk -v x="$reduction" 'BEGIN { print (x>=30.0) ? "PASS" : "FAIL" }')
  [[ "$status" == PASS ]] || failed=$((failed+1))
  printf '%s\t%s\t%s\t%s\t%s\n' "$kernel" "$rvv" "$ext" "$reduction" "$status" >> "$reductions"
done
[[ "$failed" -eq 0 ]] || { echo "MIMO performance threshold failed for ${failed} kernels" >&2; exit 1; }
echo "MIMO_ACCEPTANCE_TEST_PASS mode=performance summary=${reductions}"
