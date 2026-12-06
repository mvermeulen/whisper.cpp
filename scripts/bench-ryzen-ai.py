#!/usr/bin/env python3
"""Compare whisper.cpp builds (ROCm, Vulkan, CUDA, CPU) on an AMD Ryzen AI APU.

Two parts per build and model:
  bench       whisper-bench: encoder pass, 256 single-token decodes, batched decode and prompt processing
              (median of --runs runs, ms per run)
  transcribe  whisper-cli on a real audio file: wall time and real-time factor (audio seconds per second),
              plus how close each transcript is to the first build's

Usage:
  ./scripts/bench-ryzen-ai.py -m models/ggml-base.en.bin models/ggml-large-v3-turbo.bin -f samples/long.flac
  ./scripts/bench-ryzen-ai.py --builds rocm vulkan cpu --runs 5 --csv results.csv

Builds come from scripts/build-ryzen-ai.sh (build-rocm), scripts/build-ryzen-ai-vulkan.sh (build-vulkan) and, for a
laptop with an NVIDIA dGPU, scripts/build-ryzen-ai-cuda.sh (build-cuda). Each build's runtime settings in
<build dir>/ryzen-ai.env (HSA_OVERRIDE_GFX_VERSION, GGML_VK_VISIBLE_DEVICES) are applied automatically.
"cpu" runs build-vulkan (or build-rocm) with -ng. Use "powerprofilesctl set performance" for stable numbers.
"""

import argparse
import csv
import difflib
import os
import re
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TIMING_RE = re.compile(r"whisper_print_timings:\s+(\w+) time =\s+([\d.]+) ms(?: /\s+(\d+) runs)?")
BENCH_KEYS = ["encode", "decode", "batchd", "prompt"]


def physical_cores():
    try:
        out = subprocess.run(["lscpu", "-p=CORE"], capture_output=True, text=True, check=True).stdout
        return len({l for l in out.splitlines() if not l.startswith("#")})
    except (OSError, subprocess.CalledProcessError):
        return os.cpu_count() or 4


def build_dir(name):
    if name == "cpu":
        for d in ("build-vulkan", "build-rocm"):
            if (ROOT / d / "bin" / "whisper-cli").exists():
                return ROOT / d
        return None
    d = ROOT / f"build-{name}"
    return d if (d / "bin" / "whisper-cli").exists() else None


def build_env(bdir):
    """Environment for a build: os.environ plus KEY=VALUE lines from <build dir>/ryzen-ai.env."""
    env = dict(os.environ)
    f = bdir / "ryzen-ai.env"
    if f.exists():
        for line in f.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                env[k.strip()] = v.strip()
    return env


def parse_timings(text):
    """Return {key: ms per run, key_total: ms} from whisper_print_timings lines."""
    res = {}
    for key, ms, runs in TIMING_RE.findall(text):
        ms = float(ms)
        res[key] = ms / int(runs) if runs and int(runs) > 0 else ms
        res[key + "_total"] = ms
    return res


def run_bench(bdir, model, threads, gpu, runs):
    cmd = [str(bdir / "bin" / "whisper-bench"), "-m", str(model), "-t", str(threads)]
    if not gpu:
        cmd.append("-ng")
    samples = {k: [] for k in BENCH_KEYS}
    for _ in range(runs):
        p = subprocess.run(cmd, capture_output=True, text=True, env=build_env(bdir))
        if p.returncode != 0:
            sys.exit(f"error: {' '.join(cmd)} failed:\n{p.stderr[-2000:]}")
        t = parse_timings(p.stderr + p.stdout)
        for k in BENCH_KEYS:
            samples[k].append(t.get(k, float("nan")))
    return {k: statistics.median(v) for k, v in samples.items()}


def audio_seconds(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(path)],
                         capture_output=True, text=True)
    return float(out.stdout.strip())


def to_wav(path, tmpdir):
    """Decode to 16 kHz mono WAV once, so decoding is not part of the timing."""
    wav = Path(tmpdir) / (path.stem + ".wav")
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", str(path), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le",
                    str(wav)], check=True)
    return wav


def run_transcribe(bdir, model, wav, threads, gpu, extra):
    # keep timestamps: with -nt whisper skips ahead a full 30 s window each time and dropped about half the words of a 28 min podcast
    cmd = [str(bdir / "bin" / "whisper-cli"), "-m", str(model), "-f", str(wav), "-t", str(threads)] + extra
    if not gpu:
        cmd.append("-ng")
    env = build_env(bdir)
    t0 = time.perf_counter()
    p = subprocess.run(cmd, capture_output=True, text=True, env=env)
    wall = time.perf_counter() - t0
    if p.returncode != 0:
        sys.exit(f"error: {' '.join(cmd)} failed:\n{p.stderr[-2000:]}")
    t = parse_timings(p.stderr)
    text = " ".join(re.sub(r"^\[[^]]*\]", "", l) for l in p.stdout.splitlines())
    return wall, t, text


def words(text):
    # drop punctuation and case: GPU and CPU runs split segments differently, which moves commas and capitals
    return re.findall(r"[a-z0-9']+", text.lower())


def similarity(a, b):
    return difflib.SequenceMatcher(None, words(a), words(b), autojunk=False).ratio()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-m", "--models", nargs="+", type=Path, help="model files (default: all models/ggml-*.bin)")
    ap.add_argument("-b", "--builds", nargs="+", default=["rocm", "vulkan"], choices=["rocm", "vulkan", "cuda", "cpu"])
    ap.add_argument("-f", "--audio", type=Path, help="audio file for the transcription test (any format ffmpeg reads)")
    ap.add_argument("-t", "--threads", type=int, default=None, help="threads (default: physical core count)")
    ap.add_argument("-r", "--runs", type=int, default=3, help="whisper-bench runs per point, median is reported")
    ap.add_argument("--no-bench", action="store_true", help="skip whisper-bench")
    ap.add_argument("--cpu-max-mb", type=int, default=600,
                    help="skip CPU transcription for models larger than this (it is slow), 0 = no limit")
    ap.add_argument("--csv", type=Path, help="write all results to this CSV")
    ap.add_argument("extra", nargs="*", help="extra whisper-cli args for the transcription test, after --")
    args = ap.parse_args()

    threads = args.threads or physical_cores()
    models = args.models or sorted(p for p in (ROOT / "models").glob("ggml-*.bin") if p.stat().st_size > 10 << 20)
    if not models:
        sys.exit("error: no models, get one with: ./models/download-ggml-model.sh large-v3-turbo")

    builds = []
    for b in args.builds:
        d = build_dir(b)
        if d is None:
            print(f"warning: {b} build not found, skipping", file=sys.stderr)
        else:
            builds.append((b, d))
    if not builds:
        sys.exit("error: no builds, run scripts/build-ryzen-ai.sh, scripts/build-ryzen-ai-vulkan.sh "
                 "and/or scripts/build-ryzen-ai-cuda.sh")

    try:
        profile = subprocess.run(["powerprofilesctl", "get"], capture_output=True, text=True).stdout.strip()
    except OSError:
        profile = "unknown"
    cpu = next((l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name")), "?")
    print(f"CPU: {cpu}, threads: {threads}, power profile: {profile}")
    if profile not in ("performance", "unknown"):
        print("note: powerprofilesctl set performance gives more stable numbers", file=sys.stderr)
    # anything else on the iGPU skews the results a lot (Ollama traffic made one run 2-4x slower)
    try:
        loaded = subprocess.run(["ollama", "ps"], capture_output=True, text=True, timeout=10).stdout.splitlines()[1:]
        if loaded:
            print(f"warning: Ollama has {len(loaded)} model(s) loaded and shares the GPU, results may be noisy",
                  file=sys.stderr)
    except (OSError, subprocess.SubprocessError):
        pass

    rows = []

    if not args.no_bench:
        print(f"\nwhisper-bench, ms per run, median of {args.runs}")
        print(f"{'model':<28} {'build':<7} {'encode':>9} {'decode':>8} {'batchd':>8} {'prompt':>8}")
        for model in models:
            for name, d in builds:
                r = run_bench(d, model, threads, name != "cpu", args.runs)
                print(f"{model.name:<28} {name:<7} {r['encode']:9.1f} {r['decode']:8.2f} {r['batchd']:8.3f} {r['prompt']:8.4f}",
                      flush=True)
                rows.append({"test": "bench", "model": model.name, "build": name, **r})

    if args.audio:
        with tempfile.TemporaryDirectory() as tmp:
            wav = to_wav(args.audio, tmp)
            dur = audio_seconds(wav)
            print(f"\ntranscribe {args.audio.name} ({dur / 60:.1f} min), wall time, real-time factor (higher is faster), "
                  f"word match with the first build")
            print(f"{'model':<28} {'build':<7} {'wall s':>8} {'encode s':>9} {'x real':>8} {'match':>7}")
            for model in models:
                ref = None
                for name, d in builds:
                    if name == "cpu" and args.cpu_max_mb and model.stat().st_size > args.cpu_max_mb << 20:
                        continue
                    wall, t, text = run_transcribe(d, model, wav, threads, name != "cpu", args.extra)
                    if ref is None:
                        ref = text
                    match = similarity(ref, text)
                    enc_s = t.get("encode_total", float("nan")) / 1000
                    print(f"{model.name:<28} {name:<7} {wall:8.1f} {enc_s:9.1f} {dur / wall:8.1f} {match:7.1%}", flush=True)
                    rows.append({"test": "transcribe", "model": model.name, "build": name, "wall_s": wall,
                                 "encode_s": enc_s, "x_realtime": dur / wall, "match": match})

    if args.csv:
        keys = ["test", "model", "build"] + BENCH_KEYS + ["wall_s", "encode_s", "x_realtime", "match"]
        with open(args.csv, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=keys)
            w.writeheader()
            w.writerows(rows)
        print(f"\nwrote {args.csv}")


if __name__ == "__main__":
    main()
