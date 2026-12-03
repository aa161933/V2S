# -*- coding: utf-8 -*-
"""
本地语音识别微服务：模型加载一次常驻显存，之后 HTTP 调用。
只监听 127.0.0.1，不对外暴露。
"""
import sys
import os
import json
import argparse
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from transcribe import load_wav, setup_cuda_dlls, detect_device  # noqa: E402

STATE = {"model": None, "device": "", "compute": "", "loaded_at": None}


def do_transcribe(body):
    audio = load_wav(body["audio"])
    kwargs = dict(
        beam_size=int(body.get("beam", 5)),
        vad_filter=True,
        vad_parameters=dict(min_silence_duration_ms=400, speech_pad_ms=120),
        condition_on_previous_text=False,
        word_timestamps=False,
        no_speech_threshold=0.6,
        log_prob_threshold=-1.0,
    )
    if body.get("language"):
        kwargs["language"] = body["language"]

    segments, info = STATE["model"].transcribe(audio, **kwargs)
    out = []
    for s in segments:
        text = (s.text or "").strip()
        if text:
            out.append({
                "start": round(float(s.start), 2),
                "end": round(float(s.end), 2),
                "text": text,
            })
    return {
        "ok": True,
        "device": STATE["device"],
        "compute": STATE["compute"],
        "language": getattr(info, "language", ""),
        "languageProb": round(float(getattr(info, "language_probability", 0) or 0), 3),
        "duration": round(float(getattr(info, "duration", 0) or 0), 2),
        "segments": out,
    }


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send(self, obj, code=200):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except Exception:
            pass

    def do_GET(self):
        if self.path.startswith("/ping"):
            self._send({
                "ok": True,
                "ready": STATE["model"] is not None,
                "device": STATE["device"],
                "compute": STATE["compute"],
            })
        elif self.path.startswith("/shutdown"):
            self._send({"ok": True})
            threading.Thread(target=self.server.shutdown, daemon=True).start()
        else:
            self._send({"ok": False, "error": "not found"}, 404)

    def do_POST(self):
        if self.path != "/transcribe":
            self._send({"ok": False, "error": "not found"}, 404)
            return
        try:
            n = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(n) if n else b"{}"
            body = json.loads(raw.decode("utf-8"))
            self._send(do_transcribe(body))
        except Exception as e:
            self._send({"ok": False, "error": "%s: %s" % (type(e).__name__, e)}, 500)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--port", type=int, default=8792)
    ap.add_argument("--device", default="auto")
    args = ap.parse_args()

    setup_cuda_dlls()
    from faster_whisper import WhisperModel

    device = detect_device(args.device)
    compute = "float16" if device == "cuda" else "int8"
    threads = max(4, (os.cpu_count() or 4) // 2)

    def build(dev, ct):
        return WhisperModel(
            args.model, device=dev, compute_type=ct,
            local_files_only=True, cpu_threads=threads,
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

    STATE["model"] = model
    STATE["device"] = device
    STATE["compute"] = compute

    srv = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    sys.stdout.write("READY %s %s\n" % (device, compute))
    sys.stdout.flush()
    srv.serve_forever()


if __name__ == "__main__":
    try:
        sys.stdout.reconfigure(encoding="utf-8")
        sys.stderr.reconfigure(encoding="utf-8")
    except Exception:
        pass
    main()
