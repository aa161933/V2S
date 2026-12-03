# -*- coding: utf-8 -*-
"""从视频/音频里抠出干净人声（demucs），可只留某个说话人的段落，产出可直接当 TTS 参考的 wav。"""
import argparse
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def run(cmd, **kw):
    p = subprocess.run(cmd, capture_output=True, text=True, errors='ignore', **kw)
    if p.returncode != 0:
        tail = (p.stderr or p.stdout or '')[-800:]
        raise RuntimeError(' '.join(map(str, cmd[:3])) + ' 失败: ' + tail)
    return p


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--input', required=True)
    ap.add_argument('--out', required=True)
    ap.add_argument('--segments', default='')
    ap.add_argument('--speaker', type=int, default=-1)
    ap.add_argument('--pad', type=float, default=0.10)
    ap.add_argument('--keep-temp', action='store_true')
    args = ap.parse_args()

    import librosa
    import numpy as np
    import soundfile as sf

    ffmpeg = shutil.which('ffmpeg')
    if not ffmpeg:
        print(json.dumps({'ok': False, 'error': '找不到 ffmpeg'}, ensure_ascii=False))
        return 1

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix='vsep_', dir=str(out.parent)))

    try:
        src = tmp / 'in.wav'
        run([ffmpeg, '-hide_banner', '-loglevel', 'error', '-y', '-i', args.input,
             '-vn', '-ac', '2', '-ar', '44100', '-acodec', 'pcm_s16le', str(src)])

        # 直接调 demucs API，绕开它自带解码器（torchcodec 在本机 DLL 加载不了）
        import torch
        from demucs.apply import apply_model
        from demucs.pretrained import get_model

        raw, sr = sf.read(str(src), dtype='float32', always_2d=True)
        mix = torch.from_numpy(np.ascontiguousarray(raw.T))
        model = get_model('htdemucs')
        model.eval()
        device = 'cuda' if torch.cuda.is_available() else 'cpu'
        model.to(device)
        mix = mix.to(device)
        ref = mix.mean(0)
        mean, std = ref.mean(), ref.std() + 1e-8
        norm = (mix - mean) / std
        with torch.no_grad():
            stems = apply_model(model, norm[None], device=device, progress=False)[0]
        stems = stems * std + mean
        voc = stems[model.sources.index('vocals')].mean(0).detach().cpu().numpy()
        y = np.asarray(voc, dtype=np.float32)
        sr = 44100
        del model, mix, stems, voc
        if torch.cuda.is_available():
            torch.cuda.empty_cache()

        if sr != 16000:
            y = librosa.resample(y, orig_sr=sr, target_sr=16000)
            sr = 16000

        segs = []
        if args.segments:
            with open(args.segments, 'r', encoding='utf-8') as f:
                segs = json.load(f)

        used = 0
        if args.speaker >= 0 and segs:
            picked = [s for s in segs if int(s.get('speaker', -1)) == args.speaker]
            picked.sort(key=lambda s: float(s.get('start', 0)))
            chunks = []
            for s in picked:
                a = max(0.0, float(s.get('start', 0)) - args.pad)
                b = min(len(y) / sr, float(s.get('end', 0)) + args.pad)
                i, j = int(a * sr), int(b * sr)
                if j - i < int(0.15 * sr):
                    continue
                part = y[i:j].copy()
                fade = min(int(0.008 * sr), len(part) // 4)
                if fade > 0:
                    part[:fade] *= np.linspace(0, 1, fade, dtype=np.float32)
                    part[-fade:] *= np.linspace(1, 0, fade, dtype=np.float32)
                chunks.append(part)
                chunks.append(np.zeros(int(0.12 * sr), dtype=np.float32))
                used += 1
            if chunks:
                y = np.concatenate(chunks[:-1])
            else:
                raise RuntimeError('这个说话人没有可用片段')

        sf.write(str(out), np.asarray(y, dtype=np.float32), 16000)
        print(json.dumps({'ok': True, 'path': str(out), 'sec': round(len(y) / 16000, 2),
                          'segments': used, 'rate': 16000}, ensure_ascii=False))
        return 0
    finally:
        if not args.keep_temp:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == '__main__':
    try:
        sys.stdout.reconfigure(encoding='utf-8')
    except Exception:
        pass
    sys.exit(main())
