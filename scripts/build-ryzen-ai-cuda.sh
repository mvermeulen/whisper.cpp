#!/usr/bin/env bash
# Build whisper.cpp with CUDA for the NVIDIA discrete GPU of a Ryzen AI laptop (e.g. HX 370 + RTX 5070 Laptop).
#
# Usage:
#   ./scripts/build-ryzen-ai-cuda.sh [options]
#
# Options:
#   -c, --clean        remove the build dir first
#   -j, --jobs N       parallel build jobs (default: nproc)
#   -B, --build-dir D  build dir (default: build-cuda)
#       --lto          enable link time optimization for the CPU code
#       --tests        also build tests
#   -h, --help         show this help
#
# Extra args after "--" go to cmake configure, e.g. -DWHISPER_SDL2=ON -DWHISPER_COMMON_FFMPEG=ON
#
# The CUDA toolkit has to know the GPU: Blackwell (RTX 50xx, sm_120) needs CUDA 12.8+. With an older toolkit the script
# builds PTX for the newest arch it knows and the driver JIT-compiles it on first use (slow once, then cached in
# ~/.nv/ComputeCache). Each CUDA release also caps the gcc version; the script picks an older g++-NN when needed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

CLEAN=0
LTO=OFF
TESTS=OFF
JOBS="$(nproc)"
BUILD_DIR="${ROOT_DIR}/build-cuda"
EXTRA_ARGS=()

while [ $# -gt 0 ]; do
    case "$1" in
        -c|--clean)     CLEAN=1 ;;
        -j|--jobs)      JOBS="$2"; shift ;;
        -B|--build-dir) BUILD_DIR="$(realpath -m "$2")"; shift ;;
        --lto)          LTO=ON ;;
        --tests)        TESTS=ON ;;
        -h|--help)      sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        --)             shift; EXTRA_ARGS=("$@"); break ;;
        *) echo "error: unknown argument: $1" >&2; exit 1 ;;
    esac
    shift
done

NVCC="$(command -v nvcc || true)"
[ -n "${NVCC}" ] || [ ! -x /usr/local/cuda/bin/nvcc ] || NVCC=/usr/local/cuda/bin/nvcc
if [ -z "${NVCC}" ]; then
    echo "error: nvcc not found, install the CUDA toolkit (https://developer.nvidia.com/cuda-downloads)" >&2
    exit 1
fi
if ! command -v nvidia-smi &>/dev/null || ! nvidia-smi &>/dev/null; then
    echo "error: nvidia-smi does not work, is the NVIDIA driver loaded?" >&2
    exit 1
fi

CUDA_VER="$("${NVCC}" --version | sed -n 's/.*release \([0-9]*\.[0-9]*\).*/\1/p')"
CUDA_MAJ="${CUDA_VER%%.*}"; CUDA_MIN="${CUDA_VER#*.}"
GPU_CC="$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader | head -1 | tr -d .)"   # e.g. 120
GPU_NAME="$(nvidia-smi --query-gpu=name --format=csv,noheader | head -1)"

# newest real arch this nvcc can compile for
NVCC_MAX="$("${NVCC}" --list-gpu-arch 2>/dev/null | sed -n 's/compute_\([0-9]*\)/\1/p' | sort -n | tail -1)"
if [ -n "${NVCC_MAX}" ] && [ "${GPU_CC}" -gt "${NVCC_MAX}" ]; then
    CUDA_ARCH="${NVCC_MAX}-virtual"
    echo "note: CUDA ${CUDA_VER} does not know sm_${GPU_CC}, building PTX for compute_${NVCC_MAX} (driver JIT, CUDA 12.8+ avoids this)" >&2
else
    CUDA_ARCH="${GPU_CC}"
fi

# highest gcc each CUDA release accepts (CUDA's host_config.h)
max_gcc() {
    if   [ "$1" -ge 13 ]; then echo 15
    elif [ "$1" -eq 12 ] && [ "$2" -ge 8 ]; then echo 14
    elif [ "$1" -eq 12 ] && [ "$2" -ge 4 ]; then echo 13
    elif [ "$1" -eq 12 ]; then echo 12
    else echo 11
    fi
}
HOST_ARGS=()
GCC_MAX="$(max_gcc "${CUDA_MAJ}" "${CUDA_MIN}")"
if [ "$(gcc -dumpversion | cut -d. -f1)" -gt "${GCC_MAX}" ]; then
    for v in $(seq "${GCC_MAX}" -1 9); do
        if command -v "g++-${v}" &>/dev/null; then
            HOST_ARGS=(-DCMAKE_CUDA_HOST_COMPILER="$(command -v "g++-${v}")")
            break
        fi
    done
    if [ ${#HOST_ARGS[@]} -eq 0 ]; then
        echo "error: CUDA ${CUDA_VER} needs gcc <= ${GCC_MAX}, install one: sudo apt-get install g++-${GCC_MAX}" >&2
        exit 1
    fi
fi

GENERATOR=()
if command -v ninja &>/dev/null; then
    GENERATOR=(-G Ninja)
fi

LAUNCHER=()
if command -v ccache &>/dev/null; then
    LAUNCHER=(-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache -DCMAKE_CUDA_COMPILER_LAUNCHER=ccache)
fi

echo "CUDA:       ${CUDA_VER} (${NVCC})${HOST_ARGS:+, host compiler ${HOST_ARGS[0]#*=}}"
echo "GPU:        ${GPU_NAME} (sm_${GPU_CC}), building for ${CUDA_ARCH}"
echo "CPU:        $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs)"
echo "Build dir:  ${BUILD_DIR}"

if [ "${CLEAN}" -eq 1 ]; then
    rm -rf "${BUILD_DIR}"
fi

cmake -S "${ROOT_DIR}" -B "${BUILD_DIR}" "${GENERATOR[@]}" "${LAUNCHER[@]}" "${HOST_ARGS[@]}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CUDA_COMPILER="${NVCC}" \
    -DCMAKE_CUDA_ARCHITECTURES="${CUDA_ARCH}" \
    -DGGML_NATIVE=ON \
    -DGGML_LTO="${LTO}" \
    -DGGML_OPENMP=ON \
    -DGGML_CUDA=ON \
    -DWHISPER_BUILD_TESTS="${TESTS}" \
    "${EXTRA_ARGS[@]}"

cmake --build "${BUILD_DIR}" --config Release -j "${JOBS}"

echo "# runtime settings for ${BUILD_DIR}, written by scripts/build-ryzen-ai-cuda.sh" > "${BUILD_DIR}/ryzen-ai.env"

cat <<EOF

Build done: ${BUILD_DIR}/bin

Runtime tips:
  - Check the GPU is used: the log should show "whisper_backend_init_gpu: using CUDA0 backend"
EOF
if [[ "${CUDA_ARCH}" == *-virtual ]]; then
    cat <<EOF
  - The first run JIT-compiles the kernels for sm_${GPU_CC} (about 30 s), later runs use ~/.nv/ComputeCache
EOF
fi
cat <<EOF
  - The dGPU draws much more power than the iGPU; on battery the ROCm/Vulkan builds on the iGPU may be the better choice
  - Compare the builds: scripts/bench-ryzen-ai.py -b rocm vulkan cuda -f audio.flac
EOF
