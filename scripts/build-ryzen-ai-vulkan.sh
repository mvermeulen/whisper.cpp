#!/usr/bin/env bash
# Build whisper.cpp tuned for an AMD Ryzen AI APU (Zen 5 CPU + RDNA 3.5 iGPU) with Vulkan (Mesa RADV).
# Works for Strix Point (Ryzen AI 300, e.g. HX 370, Radeon 890M) and Strix Halo (Ryzen AI Max).
#
# Usage:
#   ./scripts/build-ryzen-ai-vulkan.sh [options]
#
# Options:
#   -c, --clean        remove the build dir first
#   -j, --jobs N       parallel build jobs (default: nproc)
#   -B, --build-dir D  build dir (default: build-vulkan)
#       --lto          enable link time optimization for the CPU code
#       --tests        also build tests
#   -h, --help         show this help
#
# Extra args after "--" go to cmake configure, e.g. -DWHISPER_SDL2=ON -DWHISPER_COMMON_FFMPEG=ON
#
# Needs (Ubuntu/Debian): sudo apt-get install libvulkan-dev glslc spirv-headers mesa-vulkan-drivers
#
# On laptops with a discrete GPU too (e.g. an NVIDIA RTX), ggml-vulkan uses that one by default. The script finds the
# AMD iGPU's device index and writes GGML_VK_VISIBLE_DEVICES to <build dir>/ryzen-ai.env:
#   set -a; . build-vulkan/ryzen-ai.env; set +a; build-vulkan/bin/whisper-cli ...

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

CLEAN=0
LTO=OFF
TESTS=OFF
JOBS="$(nproc)"
BUILD_DIR="${ROOT_DIR}/build-vulkan"
EXTRA_ARGS=()

while [ $# -gt 0 ]; do
    case "$1" in
        -c|--clean)     CLEAN=1 ;;
        -j|--jobs)      JOBS="$2"; shift ;;
        -B|--build-dir) BUILD_DIR="$(realpath -m "$2")"; shift ;;
        --lto)          LTO=ON ;;
        --tests)        TESTS=ON ;;
        -h|--help)      sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        --)             shift; EXTRA_ARGS=("$@"); break ;;
        *) echo "error: unknown argument: $1" >&2; exit 1 ;;
    esac
    shift
done

MISSING=()
command -v cmake &>/dev/null || MISSING+=(cmake)
command -v glslc &>/dev/null || MISSING+=(glslc)
[ -f /usr/include/vulkan/vulkan.h ] || MISSING+=(libvulkan-dev)
compgen -G "/usr/share/cmake*/SPIRV-Headers/SPIRV-HeadersConfig.cmake" >/dev/null \
    || compgen -G "/usr/lib/*/cmake/SPIRV-Headers/SPIRV-HeadersConfig.cmake" >/dev/null \
    || compgen -G "/usr/lib/cmake/SPIRV-Headers/SPIRV-HeadersConfig.cmake" >/dev/null \
    || MISSING+=(spirv-headers)
if [ ${#MISSING[@]} -gt 0 ]; then
    echo "error: missing packages: ${MISSING[*]}" >&2
    echo "hint: sudo apt-get install ${MISSING[*]}" >&2
    exit 1
fi

GENERATOR=()
if command -v ninja &>/dev/null; then
    GENERATOR=(-G Ninja)
fi

LAUNCHER=()
if command -v ccache &>/dev/null; then
    LAUNCHER=(-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache)
fi

echo "CPU:        $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs)"
if command -v vulkaninfo &>/dev/null; then
    echo "Vulkan GPU: $(vulkaninfo --summary 2>/dev/null | grep -m1 deviceName | cut -d= -f2 | xargs)"
fi
echo "Build dir:  ${BUILD_DIR}"

if [ "${CLEAN}" -eq 1 ]; then
    rm -rf "${BUILD_DIR}"
fi

# shaders are SPIR-V and get compiled for the GPU by the driver at run time, so only the CPU part needs -march=native
cmake -S "${ROOT_DIR}" -B "${BUILD_DIR}" "${GENERATOR[@]}" "${LAUNCHER[@]}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DGGML_NATIVE=ON \
    -DGGML_LTO="${LTO}" \
    -DGGML_OPENMP=ON \
    -DGGML_VULKAN=ON \
    -DWHISPER_BUILD_TESTS="${TESTS}" \
    "${EXTRA_ARGS[@]}"

cmake --build "${BUILD_DIR}" --config Release -j "${JOBS}"

# GGML_VK_VISIBLE_DEVICES indexes the raw Vulkan device list, whose order is not the one vulkaninfo prints,
# so ask whisper itself: load the tiny test model with one device visible at a time
VK_DEVICE=""
N_VK_GPUS=0
TEST_MODEL="${ROOT_DIR}/models/for-tests-ggml-tiny.bin"
if [ -f "${TEST_MODEL}" ]; then
    for i in 0 1 2 3; do
        name="$(GGML_VK_VISIBLE_DEVICES=${i} "${BUILD_DIR}/bin/whisper-cli" -m "${TEST_MODEL}" -f "${ROOT_DIR}/samples/jfk.wav" 2>&1 \
            | sed -n 's/^ggml_vulkan: 0 = \([^|]*\).*/\1/p' | head -1 | xargs)"
        [ -n "${name}" ] && [[ "${name}" != *llvmpipe* ]] || continue
        N_VK_GPUS=$((N_VK_GPUS + 1))
        if [ -z "${VK_DEVICE}" ] && [[ "${name}" == *AMD* || "${name}" == *Radeon* ]]; then
            VK_DEVICE="${i}"
            echo "AMD iGPU:   Vulkan device ${i} = ${name}"
        fi
    done
fi
{
    echo "# runtime settings for ${BUILD_DIR}, written by scripts/build-ryzen-ai-vulkan.sh"
    [ -n "${VK_DEVICE}" ] && [ "${N_VK_GPUS}" -gt 1 ] && echo "GGML_VK_VISIBLE_DEVICES=${VK_DEVICE}"
    true
} > "${BUILD_DIR}/ryzen-ai.env"
if [ -n "${VK_DEVICE}" ] && [ "${N_VK_GPUS}" -gt 1 ]; then
    echo
    echo "IMPORTANT: there are ${N_VK_GPUS} Vulkan GPUs and whisper uses the first one by default. For the AMD iGPU run with"
    echo "  GGML_VK_VISIBLE_DEVICES=${VK_DEVICE} ${BUILD_DIR}/bin/whisper-cli ...   (saved in ${BUILD_DIR}/ryzen-ai.env)"
fi

cat <<EOF

Build done: ${BUILD_DIR}/bin

Runtime tips for this APU (numbers from a Strix Halo gfx1151, 28 min podcast, see scripts/bench-ryzen-ai.py):
  - Best model for accuracy and speed: ./models/download-ggml-model.sh large-v3-turbo-q8_0
    (53x real time, half the size of large-v3-turbo and 40% faster)
  - The GPU is used by default (-ng disables it), flash attention is on by default (-nfa disables it)
  - Check the iGPU is picked (not llvmpipe): the log should show "ggml_vulkan: 0 = AMD Radeon ..."
  - ROCm and Vulkan are within 15% of each other end to end: Vulkan is ahead on tiny, base and large-v3-turbo-q8_0
    (+6-9%), ROCm on large-v3-turbo (+14%) and medium (+10%)
  - The GPU runs the encoder 5-11x faster than the CPU, a full transcription 1.2-2.3x faster
  - Keep timestamps: -nt (--no-timestamps) dropped about half the words of the podcast
  - Greedy decoding -bs 1 is 1.15-1.5x faster than the default beam search, ~5% of words differ
  - Other GPU users (e.g. Ollama) slowed transcription 1.5-4x, stop them for benchmarks
  - For CPU-only runs use the physical core count: -t $(lscpu -p=CORE | grep -v '^#' | sort -u | wc -l)
  - WAV, MP3, FLAC and OGG work at any sample rate; for other formats build with -DWHISPER_COMMON_FFMPEG=ON or:
      ffmpeg -i in.m4a -ar 16000 -ac 1 -c:a pcm_s16le in.wav
  - Compare the builds: scripts/bench-ryzen-ai.py -f audio.flac
EOF
