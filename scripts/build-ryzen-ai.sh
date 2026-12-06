#!/usr/bin/env bash
# Build whisper.cpp tuned for an AMD Ryzen AI APU (Zen 5 CPU + RDNA 3.5 iGPU) with ROCm/HIP.
# Works for Strix Point (Ryzen AI 300, e.g. HX 370, Radeon 890M, gfx1150) and Strix Halo (Ryzen AI Max, gfx1151).
#
# Usage:
#   ./scripts/build-ryzen-ai.sh [options]
#
# Options:
#   -c, --clean        remove the build dir first
#   -j, --jobs N       parallel build jobs (default: nproc)
#   -B, --build-dir D  build dir (default: build-rocm)
#   -a, --arch GFX     GPU target, e.g. gfx1150, gfx1151 (default: auto-detect)
#       --lto          enable link time optimization for the CPU code
#       --tests        also build tests
#   -h, --help         show this help
#
# Extra args after "--" go to cmake configure, e.g.:
#   ./scripts/build-ryzen-ai.sh -- -DWHISPER_SDL2=ON -DWHISPER_COMMON_FFMPEG=ON
#
# Tested with AMD ROCm 10.2 (amdrocm-core-sdk10.2-gfx1150) and with the Ubuntu 26.04 distro ROCm 7.1 packages.
#
# Runtime settings the build needs (HSA_OVERRIDE_GFX_VERSION, only for the distro packages) are written to
# <build dir>/ryzen-ai.env:
#   set -a; . build-rocm/ryzen-ai.env; set +a; build-rocm/bin/whisper-cli ...

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

CLEAN=0
LTO=OFF
TESTS=OFF
JOBS="$(nproc)"
BUILD_DIR="${ROOT_DIR}/build-rocm"
GPU_ARCH=""
EXTRA_ARGS=()

while [ $# -gt 0 ]; do
    case "$1" in
        -c|--clean)     CLEAN=1 ;;
        -j|--jobs)      JOBS="$2"; shift ;;
        -B|--build-dir) BUILD_DIR="$(realpath -m "$2")"; shift ;;
        -a|--arch)      GPU_ARCH="$2"; shift ;;
        --lto)          LTO=ON ;;
        --tests)        TESTS=ON ;;
        -h|--help)      sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        --)             shift; EXTRA_ARGS=("$@"); break ;;
        *) echo "error: unknown argument: $1" >&2; exit 1 ;;
    esac
    shift
done

for tool in cmake hipconfig; do
    if ! command -v "${tool}" &>/dev/null; then
        echo "error: ${tool} not found" >&2
        exit 1
    fi
done

# hipconfig -R gives the real ROCm root (may differ from /opt/rocm on newer layouts)
ROCM_PATH="$(hipconfig -R)"
HIP_CLANG_DIR="$(hipconfig -l)"
export ROCM_PATH
export HIP_PATH="${ROCM_PATH}"
export HIPCXX="${HIP_CLANG_DIR}/clang"

# Debian/Ubuntu ROCm packages (ROCm root /usr) use a multiarch layout that clang and CMake do not find on their own:
#   - the device libraries live in the clang resource dir (package rocm-device-libs-NN), not in /usr/amdgcn/bitcode
#   - hip-lang-config.cmake is in /usr/lib/x86_64-linux-gnu/cmake, CMake looks under the clang triple x86_64-pc-linux-gnu
#   - rocBLAS/hipBLASLt kernels are in /usr/lib/x86_64-linux-gnu/<lib>/<version>/library
MULTIARCH="$(gcc -print-multiarch 2>/dev/null || echo x86_64-linux-gnu)"
ROCM_LIB_ARGS=()
if [ ! -d "${ROCM_PATH}/amdgcn/bitcode" ] && [ -z "${HIP_DEVICE_LIB_PATH:-}" ]; then
    bc="$(ls -d "${HIP_CLANG_DIR}"/../lib/clang/*/amdgcn/bitcode 2>/dev/null | sort -V | tail -1 || true)"
    if [ -n "${bc}" ]; then
        HIP_DEVICE_LIB_PATH="$(realpath "${bc}")"
        export HIP_DEVICE_LIB_PATH
    else
        echo "error: ROCm device libraries not found, install rocm-device-libs-$("${HIPCXX}" -dumpversion | cut -d. -f1)" >&2
        exit 1
    fi
fi
if [ ! -f "${ROCM_PATH}/lib/cmake/hip-lang/hip-lang-config.cmake" ] \
    && [ -f "${ROCM_PATH}/lib/${MULTIARCH}/cmake/hip-lang/hip-lang-config.cmake" ]; then
    ROCM_LIB_ARGS=(-DCMAKE_HIP_COMPILER_ROCM_LIB="${ROCM_PATH}/lib/${MULTIARCH}")
fi

if [ -z "${GPU_ARCH}" ]; then
    if command -v rocm_agent_enumerator &>/dev/null; then
        GPU_ARCH="$(rocm_agent_enumerator | grep -v '^gfx000$' | sort -u | paste -sd ';' -)"
    elif command -v rocminfo &>/dev/null; then
        GPU_ARCH="$(rocminfo | grep -oE '^\s+Name:\s+gfx[0-9a-f]+' | awk '{print $2}' | sort -u | paste -sd ';' -)"
    fi
fi
if [ -z "${GPU_ARCH}" ]; then
    echo "error: no AMD GPU found, pass --arch (e.g. --arch gfx1150)" >&2
    exit 1
fi

# rocBLAS must ship kernels for the GPU or the first matrix multiply aborts with
# "rocBLAS error: Cannot read .../TensileLibrary.dat ... for GPU arch : gfx1150".
# AMD's ROCm 10.2 packages (amdrocm-*10.2-gfx1150, root /opt/rocm/core-10.2) ship gfx1150 kernels in
# lib/rocblas/library/gfx1150, so the GPU is targeted natively and no override is needed.
# Ubuntu 26.04 rocBLAS 7.1 has gfx1151 kernels but none for gfx1150 (Ryzen AI 300 / Radeon 880M/890M). Both are
# RDNA 3.5, so there build for gfx1151 and make the runtime treat the GPU as one with HSA_OVERRIDE_GFX_VERSION.
HSA_OVERRIDE=""
ROCBLAS_LIB="$(ls -d "${ROCM_PATH}"/lib/rocblas/library "${ROCM_PATH}/lib/${MULTIARCH}"/rocblas/*/library 2>/dev/null | head -1 || true)"
if [ -n "${ROCBLAS_LIB}" ] && [[ "${GPU_ARCH}" != *";"* ]] && ! compgen -G "${ROCBLAS_LIB}/*${GPU_ARCH}*" >/dev/null; then
    case "${GPU_ARCH}" in
        gfx1150|gfx1152|gfx1153) FALLBACK=gfx1151 ;;
        gfx1101|gfx1102|gfx1103) FALLBACK=gfx1100 ;;
        *) FALLBACK="" ;;
    esac
    if [ -n "${FALLBACK}" ] && compgen -G "${ROCBLAS_LIB}/*${FALLBACK}*" >/dev/null; then
        echo "note: rocBLAS has no ${GPU_ARCH} kernels, building for ${FALLBACK} and setting HSA_OVERRIDE_GFX_VERSION" >&2
        GPU_ARCH="${FALLBACK}"
        v="${FALLBACK#gfx}"
        HSA_OVERRIDE="$((10#${v:0:2})).$((16#${v:2:1})).$((16#${v:3:1}))"   # gfx1151 -> 11.5.1
    else
        echo "warning: rocBLAS in ${ROCBLAS_LIB} has no ${GPU_ARCH} kernels, whisper will abort at run time" >&2
    fi
fi

GENERATOR=()
if command -v ninja &>/dev/null; then
    GENERATOR=(-G Ninja)
fi

LAUNCHER=()
if command -v ccache &>/dev/null; then
    LAUNCHER=(-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache -DCMAKE_HIP_COMPILER_LAUNCHER=ccache)
fi

echo "ROCm:       ${ROCM_PATH} ($(hipconfig --version))"
echo "GPU target: ${GPU_ARCH}${HSA_OVERRIDE:+ (HSA_OVERRIDE_GFX_VERSION=${HSA_OVERRIDE})}"
echo "CPU:        $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs)"
echo "Build dir:  ${BUILD_DIR}"

if [ "${CLEAN}" -eq 1 ]; then
    rm -rf "${BUILD_DIR}"
fi

# GGML_NATIVE: -march=native, picks up Zen 5 AVX-512 (VNNI, BF16, VBMI) for the CPU backend
# GGML_HIP_NO_VMM=ON is the default and is what the APU needs
cmake -S "${ROOT_DIR}" -B "${BUILD_DIR}" "${GENERATOR[@]}" "${LAUNCHER[@]}" "${ROCM_LIB_ARGS[@]}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DGGML_NATIVE=ON \
    -DGGML_LTO="${LTO}" \
    -DGGML_OPENMP=ON \
    -DGGML_HIP=ON \
    -DGGML_HIP_GRAPHS=ON \
    -DGPU_TARGETS="${GPU_ARCH}" \
    -DWHISPER_BUILD_TESTS="${TESTS}" \
    "${EXTRA_ARGS[@]}"

cmake --build "${BUILD_DIR}" --config Release -j "${JOBS}"

{
    echo "# runtime settings for ${BUILD_DIR}, written by scripts/build-ryzen-ai.sh"
    [ -n "${HSA_OVERRIDE}" ] && echo "HSA_OVERRIDE_GFX_VERSION=${HSA_OVERRIDE}"
    true
} > "${BUILD_DIR}/ryzen-ai.env"

cat <<EOF

Build done: ${BUILD_DIR}/bin
EOF
if [ -n "${HSA_OVERRIDE}" ]; then
    cat <<EOF

IMPORTANT: this build needs HSA_OVERRIDE_GFX_VERSION=${HSA_OVERRIDE} at run time (saved in ${BUILD_DIR}/ryzen-ai.env):
  HSA_OVERRIDE_GFX_VERSION=${HSA_OVERRIDE} ${BUILD_DIR}/bin/whisper-cli -m models/ggml-base.en.bin -f samples/jfk.wav
EOF
fi
cat <<EOF

Runtime tips for this APU (numbers from a Strix Halo gfx1151, 28 min podcast, see scripts/bench-ryzen-ai.py):
  - Best model for accuracy and speed: ./models/download-ggml-model.sh large-v3-turbo-q8_0
    (50x real time, half the size of large-v3-turbo and 17% faster)
  - The GPU is used by default (-ng disables it), flash attention is on by default (-nfa disables it)
  - Check the iGPU is found: the log should show "ggml_cuda_init: found 1 ROCm devices"
  - ROCm and Vulkan are within 15% of each other end to end: ROCm is ahead on large-v3-turbo (+14%) and medium (+10%),
    Vulkan on tiny, base and large-v3-turbo-q8_0 (+6-9%)
  - The GPU runs the encoder 5-11x faster than the CPU, a full transcription 1.2-2.3x faster
  - Keep timestamps: -nt (--no-timestamps) dropped about half the words of the podcast
  - Greedy decoding -bs 1 is 1.15-1.5x faster than the default beam search, ~5% of words differ
  - Other GPU users (e.g. Ollama) slowed transcription 1.5-4x, stop them for benchmarks
  - For CPU-only runs use the physical core count: -t $(lscpu -p=CORE | grep -v '^#' | sort -u | wc -l)
  - WAV, MP3, FLAC and OGG work at any sample rate; for other formats build with -DWHISPER_COMMON_FFMPEG=ON or:
      ffmpeg -i in.m4a -ar 16000 -ac 1 -c:a pcm_s16le in.wav
  - Compare the builds: scripts/bench-ryzen-ai.py -f audio.flac
EOF
