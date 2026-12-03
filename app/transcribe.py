# -*- coding: utf-8 -*-
"""
语音转写：faster-whisper 本地推理，输出带时间码的 JSON。
被 server.ps1 调用，不联网、不上传。
"""
import sys
import os
import json
import wave
import argparse

import numpy as np


def load_wav(path: str, expect_sr: int = 16000) -> np.ndarray:
    """直接读 16bit PCM wav，绕开 PyAV（新版本 API 与 faster-whisper 不兼容）。"""
    with wave.open(path, "rb") as w:
        n_ch = w.getnchannels()
        samp_w = w.getsampwidth()
        rate = w.getframerate()
        raw = w.readframes(w.getnframes())
    if samp_w != 2:
        raise ValueError("采样位深必须是 16bit，当前 %d" % samp_w)
    audio = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
    if n_ch > 1:
        audio = audio.reshape(-1, n_ch).mean(axis=1)
    if rate != expect_sr:
        raise ValueError("采样率必须是 %d，当前 %d" % (expect_sr, rate))
    return np.ascontiguousarray(audio)


def setup_cuda_dlls():
    """把 pip 装的 nvidia cuBLAS/cuDNN 目录挂进 DLL 搜索路径。"""
    try:
        import site
        import glob
        roots = []
        try:
            roots += list(site.getsitepackages())
        except Exception:
            pass
        try:
            roots.append(site.getusersitepackages())
        except Exception:
            pass
        found = []
        for root in roots:
            for p in glob.glob(os.path.join(root, "nvidia", "*", "bin")):
                if os.path.isdir(p):
                    found.append(p)
                    os.environ["PATH"] = p + os.pathsep + os.environ.get("PATH", "")
                    try:
                        os.add_dll_directory(p)
                    except Exception:
                        pass
        return found
    except Exception:
        return []


def detect_device(pref: str) -> str:
    if pref != "auto":
        return pref
    try:
        import ctranslate2
        return "cuda" if ctranslate2.get_cuda_device_count() > 0 else "cpu"
    except Exception:
        return "cpu"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("audio", help="16k 单声道 wav 路径")
    ap.add_argument("--model", required=True, help="本地模型目录")
    ap.add_argument("--device", default="auto")
    ap.add_argument("--language", default="", help="留空自动识别，中文可填 zh")
    ap.add_argument("--beam", type=int, default=5)
    args = ap.parse_args()

    setup_cuda_dlls()
    from faster_whisper import WhisperModel

    device = detect_device(args.device)
    compute = "float16" if device == "cuda" else "int8"

    def build(dev, ct):
        return WhisperModel(
            args.model,
            device=dev,
            compute_type=ct,
            local_files_only=True,
            cpu_threads=max(4, (os.cpu_count() or 4) // 2),
        )

    try:
        model = build(device, compute)
    except Exception as e:
        if device == "cuda":
            sys.stderr.write("CUDA 不可用，回退 CPU：%s\n" % e)
            device, compute = "cpu", "int8"
            model = build(device, compute)
        else:
            raise

    kwargs = dict(
        beam_size=args.beam,
        vad_filter=True,
        vad_parameters=dict(min_silence_duration_ms=400, speech_pad_ms=120),
        condition_on_previous_text=False,
        word_timestamps=False,
    )
    if args.language:
        kwargs["language"] = args.language

    segments, info = model.transcribe(load_wav(args.audio), **kwargs)

    out = []
    for s in segments:
        text = (s.text or "").strip()
        if text:
            out.append({
                "start": round(float(s.start), 2),
                "end": round(float(s.end), 2),
                "text": text,
            })

    result = {
        "ok": True,
        "device": device,
        "compute": compute,
        "language": getattr(info, "language", ""),
        "language_prob": round(float(getattr(info, "language_probability", 0) or 0), 3),
        "duration": round(float(getattr(info, "duration", 0) or 0), 2),
        "segments": out,
    }
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    try:
        sys.stdout.reconfigure(encoding="utf-8")
        sys.stderr.reconfigure(encoding="utf-8")
    except Exception:
        pass
    try:
        main()
    except Exception as e:
        print(json.dumps({"ok": False, "error": "%s: %s" % (type(e).__name__, e)}, ensure_ascii=False))
        sys.exit(1)
