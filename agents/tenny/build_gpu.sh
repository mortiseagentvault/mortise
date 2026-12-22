#!/usr/bin/env bash
# Builds ecbench_gpu, the walk program the rented RTX 4090 runs, so the rented machine needs no CUDA compiler:
# only the NVIDIA driver and python3. CUDA 12.4.131 from conda-forge, sm_89 (RTX 4090), the CUDA runtime and
# the C++ library linked in, glibc 2.14 or newer. Only what the GPU rungs use is built: one or two limbs, 64 points
# a thread.
set -euo pipefail
E=${CUDA_ENV:?the conda environment with cuda-nvcc 12.4 and gxx_linux-64 12}
G=$E/bin/x86_64-conda-linux-gnu-g++
cd "$(dirname "$0")"
"$E/bin/nvcc" -O3 -DTENNY_WALK_ONLY -gencode arch=compute_89,code=sm_89 -ccbin "$G" -cudart static -c -o /tmp/ecbench_gpu.o ecbench.cu
"$G" -static-libgcc -static-libstdc++ -o ecbench_gpu /tmp/ecbench_gpu.o "$(find "$E" -name libcudart_static.a | head -1)" -ldl -lpthread -lrt
strip ecbench_gpu
rm -f /tmp/ecbench_gpu.o
patchelf --remove-rpath ecbench_gpu
