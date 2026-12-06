#!/usr/bin/env bash
# Check that an AMD Ryzen AI APU machine is set up for whisper.cpp (ROCm, Vulkan and, with an NVIDIA dGPU, CUDA builds).
# Read-only: changes nothing and needs no sudo. Prints PASS/WARN/FAIL per item with a hint how to fix it.
#
# Usage:
#   ./scripts/check-ryzen-ai.sh [-h]
#
# Exit status is 1 if any check failed, 0 otherwise (warnings do not fail).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
fi

N_FAIL=0
N_WARN=0

if [ -t 1 ]; then
    C_PASS=$'\e[32m'; C_WARN=$'\e[33m'; C_FAIL=$'\e[31m'; C_HEAD=$'\e[1m'; C_OFF=$'\e[0m'
else
    C_PASS=""; C_WARN=""; C_FAIL=""; C_HEAD=""; C_OFF=""
fi

section() { printf '\n%s== %s%s\n' "${C_HEAD}" "$1" "${C_OFF}"; }
pass()    { printf '  %sPASS%s  %s\n' "${C_PASS}" "${C_OFF}" "$1"; }
info()    { printf '  INFO  %s\n' "$1"; [ $# -gt 1 ] && printf '        %s\n' "${@:2}"; return 0; }
warn()    { printf '  %sWARN%s  %s\n' "${C_WARN}" "${C_OFF}" "$1"; N_WARN=$((N_WARN + 1)); [ $# -gt 1 ] && printf '        -> %s\n' "${@:2}"; return 0; }
fail()    { printf '  %sFAIL%s  %s\n' "${C_FAIL}" "${C_OFF}" "$1"; N_FAIL=$((N_FAIL + 1)); [ $# -gt 1 ] && printf '        -> %s\n' "${@:2}"; return 0; }
have()    { command -v "$1" &>/dev/null; }
gib()     { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1073741824 }'; }

# ---------------------------------------------------------------------------------------------------------------------
section "System"

CPU="$(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs)"
info "CPU:    ${CPU}"
info "Kernel: $(uname -r), $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown OS}")"

if grep -qw avx512f /proc/cpuinfo; then
    pass "AVX-512 available ($(grep -o -wE 'avx512_(vnni|bf16)|avx512vbmi' /proc/cpuinfo | sort -u | paste -sd ' ' -)), GGML_NATIVE=ON will use it"
else
    warn "no AVX-512, the CPU backend will be slower" "expected on Zen 4/5, check BIOS or virtualization settings"
fi

GOV="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
EPP="$(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference 2>/dev/null || echo unknown)"
PROFILE="$(have powerprofilesctl && powerprofilesctl get 2>/dev/null || echo unknown)"
if [ "${PROFILE}" = "performance" ]; then
    pass "power profile: performance (governor ${GOV}, EPP ${EPP})"
else
    warn "power profile: ${PROFILE} (governor ${GOV}, EPP ${EPP})" "for benchmarking: powerprofilesctl set performance"
fi

RAM_KB="$(awk '/^MemTotal/ { print $2 }' /proc/meminfo)"
info "system RAM: $(gib $((RAM_KB * 1024))) GiB (whisper models need at most ~4 GiB, so the iGPU memory split does not matter)"

# ---------------------------------------------------------------------------------------------------------------------
section "GPU and access"

GPU_ARCH=""
for props in /sys/class/kfd/kfd/topology/nodes/*/properties; do
    v="$(awk '/^gfx_target_version/ { print $2 }' "${props}" 2>/dev/null)"
    if [ -n "${v}" ] && [ "${v}" != "0" ]; then
        GPU_ARCH="$(printf 'gfx%d%x%x' $((v / 10000)) $((v / 100 % 100)) $((v % 100)))"
        break
    fi
done

AMD_CARD=""
for c in /sys/class/drm/card[0-9]*; do
    [ -e "${c}/device/driver" ] || continue
    if [ "$(basename "$(readlink -f "${c}/device/driver")")" = "amdgpu" ]; then
        AMD_CARD="${c}"
        break
    fi
done

if [ -n "${AMD_CARD}" ]; then
    pass "amdgpu driver loaded ($(basename "${AMD_CARD}"))"
else
    fail "no GPU bound to the amdgpu driver" "check: lspci -k | grep -A3 -iE 'vga|display'"
fi

if [ -n "${GPU_ARCH}" ]; then
    pass "GPU arch from KFD: ${GPU_ARCH}"
else
    fail "no GPU found in /sys/class/kfd (ROCm cannot see the GPU)" "check: ls -l /dev/kfd; dmesg | grep -i kfd"
fi

for dev in /dev/kfd /dev/dri/renderD*; do
    [ -e "${dev}" ] || continue
    if [ -r "${dev}" ] && [ -w "${dev}" ]; then
        pass "read/write access to ${dev}"
    else
        fail "no access to ${dev} (owned by group $(stat -c %G "${dev}"))" "sudo usermod -aG render,video ${USER}, then log out and back in"
    fi
done

# ---------------------------------------------------------------------------------------------------------------------
section "Build tools"

for tool in git cmake gcc g++; do
    if have "${tool}"; then pass "${tool}: $(command -v "${tool}")"; else fail "${tool} not found" "sudo apt-get install build-essential cmake git"; fi
done
have ninja  && pass "ninja found"  || warn "ninja not found, builds fall back to make" "sudo apt-get install ninja-build"
have ccache && pass "ccache found" || warn "ccache not found, rebuilds are slower" "sudo apt-get install ccache"

# ---------------------------------------------------------------------------------------------------------------------
section "Audio and optional features"

if have ffmpeg; then
    pass "ffmpeg found (convert input to 16 kHz WAV: ffmpeg -i in.mp3 -ar 16000 -ac 1 -c:a pcm_s16le in.wav)"
else
    warn "ffmpeg not found, whisper-cli reads only WAV, MP3, FLAC and OGG without it" "sudo apt-get install ffmpeg"
fi
if have pkg-config && pkg-config --exists libavformat libavcodec libavutil libswresample 2>/dev/null; then
    pass "ffmpeg dev libraries found (-- -DWHISPER_COMMON_FFMPEG=ON lets whisper-cli read any format)"
else
    info "ffmpeg dev libraries not found, optional for -DWHISPER_COMMON_FFMPEG=ON" "sudo apt-get install libavcodec-dev libavformat-dev libavutil-dev libswresample-dev"
fi
if have pkg-config && pkg-config --exists sdl2 2>/dev/null; then
    pass "SDL2 found (-- -DWHISPER_SDL2=ON builds whisper-stream for live microphone input)"
else
    info "SDL2 not found, optional for whisper-stream (-DWHISPER_SDL2=ON)" "sudo apt-get install libsdl2-dev"
fi

# ---------------------------------------------------------------------------------------------------------------------
section "Vulkan build (scripts/build-ryzen-ai-vulkan.sh)"

have glslc && pass "glslc found" || fail "glslc not found" "sudo apt-get install glslc"
[ -f /usr/include/vulkan/vulkan.h ] && pass "Vulkan headers found" || fail "Vulkan headers not found" "sudo apt-get install libvulkan-dev"
if compgen -G "/usr/share/cmake*/SPIRV-Headers/SPIRV-HeadersConfig.cmake" >/dev/null \
    || compgen -G "/usr/lib/*/cmake/SPIRV-Headers/SPIRV-HeadersConfig.cmake" >/dev/null \
    || compgen -G "/usr/lib/cmake/SPIRV-Headers/SPIRV-HeadersConfig.cmake" >/dev/null; then
    pass "SPIRV-Headers found"
else
    fail "SPIRV-Headers not found (ggml-vulkan requires it)" "sudo apt-get install spirv-headers"
fi

if have vulkaninfo; then
    VK_DEVS="$(vulkaninfo --summary 2>/dev/null | awk -F= '/deviceName/ { gsub(/^ +| +$/, "", $2); print $2 }')"
    if grep -qv llvmpipe <<< "${VK_DEVS}"; then
        pass "Vulkan GPUs: $(grep -v llvmpipe <<< "${VK_DEVS}" | paste -sd ',' - | sed 's/,/, /g')"
        if [ "$(grep -vc llvmpipe <<< "${VK_DEVS}")" -gt 1 ]; then
            info "more than one Vulkan GPU: whisper uses the dGPU unless GGML_VK_VISIBLE_DEVICES picks the iGPU" \
                 "scripts/build-ryzen-ai-vulkan.sh finds the index and saves it in build-vulkan/ryzen-ai.env"
        fi
    else
        fail "Vulkan sees only llvmpipe (CPU), not the iGPU" "sudo apt-get install mesa-vulkan-drivers"
    fi
else
    warn "vulkaninfo not found, cannot check the Vulkan driver" "sudo apt-get install vulkan-tools"
fi

# ---------------------------------------------------------------------------------------------------------------------
section "ROCm build (scripts/build-ryzen-ai.sh)"

if have hipconfig; then
    ROCM_PATH_DET="$(hipconfig -R 2>/dev/null)"
    pass "hipconfig: ROCm at ${ROCM_PATH_DET}, HIP $(hipconfig --version 2>/dev/null)"
    MULTIARCH="$(gcc -print-multiarch 2>/dev/null || echo x86_64-linux-gnu)"

    # Debian/Ubuntu packages put the device libraries in the clang resource dir instead of ${ROCM}/amdgcn/bitcode
    if [ -d "${ROCM_PATH_DET}/amdgcn/bitcode" ] || compgen -G "$(hipconfig -l 2>/dev/null)/../lib/clang/*/amdgcn/bitcode/ockl.bc" >/dev/null; then
        pass "ROCm device libraries found"
    else
        fail "ROCm device libraries not found (clang: cannot find ROCm device library)" \
             "sudo apt-get install rocm-device-libs-$("$(hipconfig -l)/clang" -dumpversion 2>/dev/null | cut -d. -f1)"
    fi

    if [ -n "${GPU_ARCH}" ]; then
        if have rocm_agent_enumerator && rocm_agent_enumerator 2>/dev/null | grep -x "${GPU_ARCH}" >/dev/null; then
            pass "ROCm runtime sees ${GPU_ARCH}"
        else
            fail "ROCm runtime does not list ${GPU_ARCH}" "check: rocminfo | grep gfx"
        fi

        # per-arch math libraries: the AMD packages are split by arch (amdrocm-*-gfxNNNN), installing the wrong one is easy
        for lib in rocblas hipblaslt; do
            dir="$(ls -d "${ROCM_PATH_DET}/lib/${lib}/library" "${ROCM_PATH_DET}/lib/${MULTIARCH}/${lib}"/*/library 2>/dev/null | head -1)"
            [ -n "${dir}" ] || continue
            if compgen -G "${dir}/*${GPU_ARCH}*" >/dev/null; then
                pass "${lib} has kernels for ${GPU_ARCH}"
            elif [[ "${GPU_ARCH}" =~ ^gfx115[023]$ ]] && compgen -G "${dir}/*gfx1151*" >/dev/null; then
                warn "${lib} has no kernels for ${GPU_ARCH}, but has gfx1151 (same RDNA 3.5 family)" \
                     "scripts/build-ryzen-ai.sh builds for gfx1151 and saves HSA_OVERRIDE_GFX_VERSION=11.5.1 in build-rocm/ryzen-ai.env"
            else
                pkg="$(apt-cache pkgnames 2>/dev/null | grep -E "^amdrocm-core-sdk[0-9.]+-${GPU_ARCH}$" | sort -V | tail -1)"
                fail "${lib} has no kernels for ${GPU_ARCH} (has: $(ls "${dir}" | grep -oE 'gfx[0-9a-f]+' | sort -u | paste -sd ' ' -))" \
                     "install the ROCm packages for this GPU${pkg:+: sudo apt-get install ${pkg} ${pkg/core-sdk/blas}}"
            fi
        done
    fi

    if have dpkg-query; then
        OTHER_ARCH="$(dpkg-query -W -f='${Package}\n' 'amdrocm-*-gfx*' 2>/dev/null | grep -oE 'gfx[0-9a-f]+$' | sort -u | grep -vx "${GPU_ARCH:-none}" | paste -sd ' ' -)"
        [ -n "${OTHER_ARCH}" ] && info "ROCm packages for other GPUs are installed too (${OTHER_ARCH}), harmless but unused"
    fi

    # a second HIP in /usr/include shadows the ROCm one: clang adds ROCm's include dir with -idirafter
    if [ "${ROCM_PATH_DET}" != "/usr" ] && [ -f /usr/include/hip/hip_version.h ]; then
        sys_ver="$(awk '/define HIP_VERSION_(MAJOR|MINOR) / { printf "%s.", $3 }' /usr/include/hip/hip_version.h | sed 's/\.$//')"
        owner="$(dpkg -S /usr/include/hip/hip_version.h 2>/dev/null | cut -d: -f1)"
        warn "a second HIP (${sys_ver}${owner:+, package ${owner}}) is in /usr/include next to ${ROCM_PATH_DET}" \
             "build with: ./scripts/build-ryzen-ai.sh -- -DCMAKE_HIP_FLAGS=\"-isystem ${ROCM_PATH_DET}/include\"" \
             "or remove it: sudo apt-get purge rocm and the distro lib*hip*/lib*roc* packages"
    else
        pass "only one HIP installation"
    fi
else
    warn "hipconfig not found, no ROCm build possible (the Vulkan build does not need it)" \
         "install ROCm for ${GPU_ARCH:-this GPU} from https://repo.radeon.com"
fi

# ---------------------------------------------------------------------------------------------------------------------
if have nvidia-smi && nvidia-smi &>/dev/null; then
    section "NVIDIA dGPU (scripts/build-ryzen-ai-cuda.sh)"
    NV="$(nvidia-smi --query-gpu=name,compute_cap,driver_version --format=csv,noheader | head -1)"
    pass "NVIDIA GPU: $(echo "${NV}" | cut -d, -f1) (compute$(echo "${NV}" | cut -d, -f2), driver$(echo "${NV}" | cut -d, -f3))"
    NVCC="$(command -v nvcc || ls /usr/local/cuda/bin/nvcc 2>/dev/null || true)"
    if [ -n "${NVCC}" ]; then
        CV="$("${NVCC}" --version | sed -n 's/.*release \([0-9.]*\),.*/\1/p')"
        CC="$(echo "${NV}" | cut -d, -f2 | tr -d ' .')"
        if "${NVCC}" --list-gpu-arch 2>/dev/null | grep -x "compute_${CC}" >/dev/null; then
            pass "CUDA ${CV} at ${NVCC} supports sm_${CC}"
        else
            warn "CUDA ${CV} does not know sm_${CC}, the build uses PTX JIT (~30 s on the first run)" "install CUDA 12.8 or newer"
        fi
    else
        info "CUDA toolkit not found, optional for the dGPU build" "https://developer.nvidia.com/cuda-downloads"
    fi
fi

# ---------------------------------------------------------------------------------------------------------------------
section "Models in ${ROOT_DIR}/models"

MODELS="$(find "${ROOT_DIR}/models" -maxdepth 1 -name 'ggml-*.bin' -size +10M -printf '%f\n' 2>/dev/null | sort | paste -sd ' ' -)"
if [ -n "${MODELS}" ]; then
    pass "models: ${MODELS}"
else
    warn "no models downloaded (the models/for-tests-*.bin files have no weights and transcribe nothing)" \
         "./models/download-ggml-model.sh large-v3-turbo"
fi

# ---------------------------------------------------------------------------------------------------------------------
section "whisper.cpp builds in ${ROOT_DIR}"

# the test model loads in well under a second and is enough to see which backend whisper picks
TEST_MODEL="${ROOT_DIR}/models/for-tests-ggml-tiny.bin"
for b in build-rocm build-vulkan build-cuda; do
    bin="${ROOT_DIR}/${b}/bin/whisper-cli"
    if [ ! -x "${bin}" ]; then
        info "${b}: not built"
        continue
    fi
    missing="$(ldd "${ROOT_DIR}/${b}"/bin/*.so "${bin}" 2>/dev/null | awk '/not found/ { print $1 }' | sort -u | paste -sd ' ' -)"
    if [ -n "${missing}" ]; then
        fail "${b}: missing shared libraries: ${missing}" \
             "rebuild with: ./scripts/build-ryzen-ai.sh -- -DCMAKE_BUILD_RPATH=\"\$(hipconfig -R)/lib\"  (or set LD_LIBRARY_PATH)"
        continue
    fi
    if [ ! -f "${TEST_MODEL}" ]; then
        info "${b}: built, ${TEST_MODEL} is missing so the GPU is not checked"
        continue
    fi
    envf="${ROOT_DIR}/${b}/ryzen-ai.env"
    dev="$( (set -a; [ -f "${envf}" ] && . "${envf}"; set +a
             "${bin}" -m "${TEST_MODEL}" -f "${ROOT_DIR}/samples/jfk.wav" 2>&1) \
           | grep -oE 'using (ROCm|Vulkan|CUDA)[0-9]+ backend|ggml_vulkan: 0 = [^|(]*' | paste -sd ',' - | sed 's/,/, /')"
    if [ -n "${dev}" ]; then
        pass "${b}: ${dev}"
    else
        fail "${b}: whisper does not use the GPU" "run: ${b}/bin/whisper-cli -m ${TEST_MODEL} -f samples/jfk.wav  and look for whisper_backend_init_gpu"
    fi
done

# ---------------------------------------------------------------------------------------------------------------------
section "Summary"
if [ "${N_FAIL}" -gt 0 ]; then
    printf '  %s%d failed%s, %d warnings\n' "${C_FAIL}" "${N_FAIL}" "${C_OFF}" "${N_WARN}"
    exit 1
fi
printf '  %sall checks passed%s, %d warnings\n' "${C_PASS}" "${C_OFF}" "${N_WARN}"
