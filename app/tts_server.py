# -*- coding: utf-8 -*-
"""本地配音服务：Spark-TTS 可控声线 + 参考音频克隆。常驻，首次启动后台加载模型。"""
import json
import os
import sys
import threading
import time
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

os.environ.setdefault('COMFYUI_MODELS_DIR', r'D:\ComfyUI_1.3.7\models')
os.environ.setdefault('USE_TF', '0')
os.environ.setdefault('USE_FLAX', '0')
sys.path.insert(0, r'D:\ComfyUI_1.3.7\custom_nodes\comfyui-AICG3D')

BASE = Path(__file__).resolve().parent.parent
OUTDIR = BASE / 'work' / 'tts'
OUTDIR.mkdir(parents=True, exist_ok=True)

STATE = {'ready': False, 'loading': False, 'error': '', 'tts': None, 'sr': 24000}
LOCK = threading.Lock()


def load_model():
    if STATE['ready'] or STATE['loading']:
        return
    STATE['loading'] = True
    t0 = time.time()
    try:
        import numpy  # noqa: F401
        from aicg3d_sparktts.builtin_node import SparkTTS, _device, _load_models, _ready_model

        dev = _device()
        tok, model, at = _load_models(dev)
        STATE['tts'] = SparkTTS(tok, model, at, dev, _ready_model())
        STATE['sr'] = int(STATE['tts'].sample_rate)
        STATE['ready'] = True
        print('[tts] 模型就绪 %.1fs' % (time.time() - t0), flush=True)
    except Exception as exc:
        STATE['error'] = '%s' % exc
        print('[tts] 加载失败: %s' % exc, flush=True)
        traceback.print_exc()
    finally:
        STATE['loading'] = False


_ALIAS = {
    'slow': 'low', 'slower': 'very_low', 'very_slow': 'very_low',
    'fast': 'high', 'faster': 'very_high', 'very_fast': 'very_high',
    'medium': 'moderate', 'mid': 'moderate', 'normal': 'moderate',
}


def _pick(val, table, default):
    """把前端口语化的音色参数收敛到 Spark-TTS 认可的枚举值。"""
    v = str(val or '').strip()
    if v in table:
        return v
    v = _ALIAS.get(v.lower(), v)
    return v if v in table else default


def synth(text, gender='female', age='Youth-Adult', pitch='moderate', speed='moderate',
          ref='', prompt_text='', filename='voice.wav'):
    import numpy as np
    import soundfile as sf

    if not STATE['ready']:
        raise RuntimeError(STATE['error'] or '模型还没加载完，等一下再试')
    from aicg3d_sparktts.utils.token_parser import AGE_MAP, GENDER_MAP, LEVELS_MAP

    gender = _pick(gender, GENDER_MAP, 'female')
    age = _pick(age, AGE_MAP, 'Youth-Adult')
    pitch = _pick(pitch, LEVELS_MAP, 'moderate')
    speed = _pick(speed, LEVELS_MAP, 'moderate')
    tts = STATE['tts']
    kwargs = dict(text=text, max_new_tokens=3000)
    if ref:
        kwargs.update(prompt_speech_path=ref, prompt_text=prompt_text or None)
    else:
        kwargs.update(gender=gender, age=age, pitch=pitch, speed=speed)
    t0 = time.time()
    wav = tts.inference(**kwargs)
    arr = np.asarray(wav, dtype=np.float32).squeeze()
    name = filename if filename.lower().endswith('.wav') else filename + '.wav'
    path = OUTDIR / name
    sf.write(str(path), arr, int(STATE['sr']))
    return {'path': str(path), 'sec': round(len(arr) / float(STATE['sr']), 2),
            'elapsed': round(time.time() - t0, 1), 'rate': int(STATE['sr'])}


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, fmt, *args):
        pass

    def _send(self, obj, code=200):
        raw = json.dumps(obj, ensure_ascii=False).encode('utf-8')
        self.send_response(code)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(raw)))
        self.end_headers()
        try:
            self.wfile.write(raw)
        except Exception:
            pass

    def do_GET(self):
        if self.path.startswith('/health'):
            self._send({'ok': True, 'ready': STATE['ready'], 'loading': STATE['loading'],
                        'error': STATE['error'], 'rate': STATE['sr']})
        else:
            self._send({'ok': False, 'error': 'not found'}, 404)

    def do_POST(self):
        n = int(self.headers.get('Content-Length') or 0)
        body = self.rfile.read(n) if n else b'{}'
        try:
            data = json.loads(body.decode('utf-8') or '{}')
        except Exception:
            self._send({'ok': False, 'error': '请求格式错误'}, 400)
            return

        if self.path.startswith('/load'):
            threading.Thread(target=load_model, daemon=True).start()
            self._send({'ok': True, 'loading': True})
            return

        if self.path.startswith('/unload'):
            with LOCK:
                if STATE['tts'] is not None:
                    try:
                        STATE['tts'].cleanup()
                    except Exception:
                        pass
                STATE['tts'] = None
                STATE['ready'] = False
            self._send({'ok': True})
            return

        if self.path.startswith('/assemble'):
            items = data.get('items') or []
            if not items:
                self._send({'ok': False, 'error': '没有可拼的片段'}, 400)
                return
            try:
                import numpy as np
                import soundfile as sf

                total = float(data.get('duration') or 0)
                sr = None
                loaded = []
                for it in items:
                    p = str(it.get('path') or '')
                    if not p or not os.path.exists(p):
                        continue
                    y, s = sf.read(p, dtype='float32')
                    if y.ndim > 1:
                        y = y.mean(axis=1)
                    if sr is None:
                        sr = s
                    if s != sr:
                        import librosa
                        y = librosa.resample(y, orig_sr=s, target_sr=sr)
                    loaded.append((float(it.get('start') or 0), y))
                if not loaded:
                    self._send({'ok': False, 'error': '片段都读不出来'}, 400)
                    return
                if total <= 0:
                    total = max(a + len(b) / sr for a, b in loaded)
                arr = np.zeros(int(total * sr) + sr, dtype=np.float32)
                for a, y in loaded:
                    i = max(0, int(a * sr))
                    j = min(len(arr), i + len(y))
                    if j > i:
                        arr[i:j] += y[:j - i]
                peak = float(np.max(np.abs(arr))) or 1.0
                if peak > 0.98:
                    arr = arr * (0.98 / peak)
                name = str(data.get('filename') or '配音_整段.wav')
                if not name.lower().endswith('.wav'):
                    name += '.wav'
                out = OUTDIR / name
                sf.write(str(out), arr, sr)
                self._send({'ok': True, 'path': str(out), 'sec': round(len(arr) / sr, 2), 'count': len(loaded)})
            except Exception as exc:
                traceback.print_exc()
                self._send({'ok': False, 'error': '%s' % exc}, 500)
            return

        if self.path.startswith('/tts'):
            text = str(data.get('text') or '').strip()
            if not text:
                self._send({'ok': False, 'error': '文本是空的'}, 400)
                return
            if not STATE['ready']:
                self._send({'ok': False, 'error': STATE['error'] or '模型还在加载，稍等十几秒', 'loading': STATE['loading']}, 503)
                return
            try:
                with LOCK:
                    r = synth(text,
                              gender=str(data.get('gender') or 'female'),
                              age=str(data.get('age') or 'Youth-Adult'),
                              pitch=str(data.get('pitch') or 'moderate'),
                              speed=str(data.get('speed') or 'moderate'),
                              ref=str(data.get('ref') or ''),
                              prompt_text=str(data.get('prompt_text') or ''),
                              filename=str(data.get('filename') or 'voice.wav'))
                r['ok'] = True
                self._send(r)
            except Exception as exc:
                traceback.print_exc()
                self._send({'ok': False, 'error': '%s' % exc}, 500)
            return

        self._send({'ok': False, 'error': 'not found'}, 404)


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8794
    threading.Thread(target=load_model, daemon=True).start()
    srv = ThreadingHTTPServer(('127.0.0.1', port), Handler)
    print('[tts] 服务启动 127.0.0.1:%d' % port, flush=True)
    srv.serve_forever()


if __name__ == '__main__':
    main()
