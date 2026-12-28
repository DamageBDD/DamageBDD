#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Optional vendor-generated input. Requires a toolkit with SM 75 support.
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
command -v nvcc >/dev/null || { echo 'No nvcc installed. Toolkit test skipped.' >&2; exit 77; }
make core
dir=$(mktemp -d)
trap 'rm -rf -- "$dir"' EXIT
cat >"$dir/probe.cu" <<'CU'
extern "C" __global__ void combine(const float *x,const float *y,float *z,int n) {
    int j=threadIdx.x+blockIdx.x*blockDim.x;
    if(j<n)z[j]=x[j]+y[j];
}
CU
nvcc --version
nvcc -arch=sm_75 --cubin "$dir/probe.cu" -o "$dir/probe.cubin"
nvcc --fatbin '--generate-code=arch=compute_75,code=[compute_75,sm_75]' "$dir/probe.cu" -o "$dir/probe.fatbin"
python3 run.py python3 tests/vendor_check.py "$dir/probe.fatbin" "$dir/probe.cubin"
