#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
XS_ROOT="$(cd -- "${APP_DIR}/../../.." && pwd)"

usage() {
  cat >&2 <<'EOF'
Usage:
  scripts/run_acceptance_test.sh functional OUTPUT_DIR
  scripts/run_acceptance_test.sh performance OUTPUT_DIR

Environment overrides for a reduced smoke run:
  FFT_TEST_POINTS=64,128,...,4096
  FFT_TEST_IDFTS=0,1
  FFT_TEST_IMPLS=dft_rvv,dft_ext
EOF
  exit 2
}

[[ $# -eq 2 ]] || usage
mode=$1
output_dir=$(realpath -m -- "$2")
case "$mode" in functional|performance) ;; *) usage ;; esac

[[ -f "${XS_ROOT}/env.sh" ]] || { echo "missing xs-env environment: ${XS_ROOT}/env.sh" >&2; exit 3; }
[[ -x "${XS_ROOT}/NEMU/build/riscv64-nemu-interpreter" ]] || {
  echo "missing NEMU: ${XS_ROOT}/NEMU/build/riscv64-nemu-interpreter" >&2; exit 3;
}
if [[ "$mode" == performance && ! -x "${XS_ROOT}/XiangShan/build/emu" ]]; then
  echo "missing KMHv2 simulator: ${XS_ROOT}/XiangShan/build/emu" >&2
  exit 3
fi
mkdir -p "$output_dir"

points=${FFT_TEST_POINTS:-64,128,256,512,1024,2048,4096}
idfts=${FFT_TEST_IDFTS:-0,1}
impls=${FFT_TEST_IMPLS:-dft_rvv,dft_ext}
run_id="acceptance-${mode}-$(date +%Y%m%d-%H%M%S)"

if [[ "$mode" == functional ]]; then
  FFT_PREFLIGHT_IMPLS="$impls" \
  FFT_PREFLIGHT_POINTS="$points" \
  FFT_PREFLIGHT_IDFTS="$idfts" \
    bash "${SCRIPT_DIR}/run_fft_preflight_matrix.sh" FFT-EXP-ACCEPTANCE "$run_id"
  evidence="${APP_DIR}/evidence/FFT-EXP-ACCEPTANCE/${run_id}"
  summary="${output_dir}/fft-functional-summary.tsv"
  cp -- "${evidence}/matrix.tsv" "$summary"
else
  FFT_OFFICIAL_IMPLS="$impls" \
  FFT_OFFICIAL_POINTS="$points" \
  FFT_OFFICIAL_IDFTS="$idfts" \
    bash "${SCRIPT_DIR}/run_fft_official_matrix.sh" FFT-EXP-ACCEPTANCE "$run_id"
  evidence="${APP_DIR}/evidence/FFT-EXP-ACCEPTANCE/${run_id}"
  results="${output_dir}/fft-performance-results.tsv"
  summary="${output_dir}/fft-performance-reductions.tsv"
  cp -- "${evidence}/official/matrix.tsv" "$results"
  python3 "${SCRIPT_DIR}/summarize_acceptance_performance.py" \
    --matrix "$results" --output "$summary" --threshold 30
fi

echo "FFT_ACCEPTANCE_TEST_PASS mode=${mode} summary=${summary} evidence=${evidence}"
