# -*- coding: utf-8 -*-
"""拖入任意音视频：demucs 扒干净人声 -> 按音高分男女 -> 挑最适合克隆的 2~5 秒段。
子命令：
  analyze --input 源文件 --work 工作目录       产出 vocals.wav + 候选片段 JSON
  cut     --vocals vocals.wav --out 目标.wav   按起点/长度或片段列表裁一段
"""
import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path

SR_OUT = 44100
MIN_SEG = 2.0
MAX_SEG = 5.0
MAX_TOTAL = 15.0
F_SPLIT = 168.0  # 男女分界音高，男声一般 85~165，女声 175~260


def run(cmd):
    p = subprocess.run(cmd, capture_output=True, text=True, errors='ignore')
    if p.returncode != 0:
        tail = (p.stderr or p.stdout or '')[-600:]
        raise RuntimeError(' '.join(map(str, cmd[:3])) + ' 失败: ' + tail)
    return p


def decode(src, dst, ff):
    run([ff, '-hide_banner', '-loglevel', 'error', '-y', '-i', str(src),
         '-vn', '-ac', '2', '-ar', str(SR_OUT), '-acodec', 'pcm_s16le', str(dst)])


def separate(wav, out_wav):
    """demucs 抠人声。绕开它自带解码器（本机 torchcodec DLL 起不来）。"""
    import numpy as np
    import soundfile as sf
    import torch
    from demucs.apply import apply_model
    from demucs.pretrained import get_model

    raw, sr = sf.read(str(wav), dtype='float32', always_2d=True)
    mix = torch.from_numpy(np.ascontiguousarray(raw.T))
    model = get_model('htdemucs')
    model.eval()
    dev = 'cuda' if torch.cuda.is_available() else 'cpu'
    model.to(dev)
    mix = mix.to(dev)
    ref = mix.mean(0)
    mean, std = ref.mean(), ref.std() + 1e-8
    norm = (mix - mean) / std
    with torch.no_grad():
        stems = apply_model(model, norm[None], device=dev, progress=False)[0]
    stems = stems * std + mean
    voc = stems[model.sources.index('vocals')].mean(0).detach().cpu().numpy().astype('float32')
    sf.write(str(out_wav), voc, SR_OUT, subtype='PCM_16')
    del model, mix, stems, voc
    if torch.cuda.is_available():
        torch.cuda.empty_cache()
    return SR_OUT


def analyze(voc_path, min_len=MIN_SEG, max_len=MAX_SEG):
    import librosa
    import numpy as np

    y, sr = librosa.load(str(voc_path), sr=16000, mono=True)
    total = len(y) / sr
    hop = 0.010
    frame_hop = 160
    rms = librosa.feature.rms(y=y, frame_length=640, hop_length=frame_hop)[0]
    f0 = np.asarray(librosa.yin(y, fmin=70, fmax=420, sr=sr,
                                frame_length=1024, hop_length=frame_hop), dtype='float32')
    n = int(min(len(rms), len(f0)))
    if n <= 0:
        return {'ok': False, 'error': '这条音轨是空的'}
    rms, f0 = rms[:n], f0[:n]

    k = max(1, int(0.15 / hop) | 1)
    smooth = np.convolve(rms, np.ones(k) / k, mode='same')
    p90 = float(np.percentile(smooth, 90))
    p95 = float(np.percentile(rms, 95))
    thr = max(p90 * 0.10, 0.004)
    voiced = (smooth > thr) & (f0 > 80) & (f0 < 400)
    if voiced.mean() < 0.03:
        return {'ok': True, 'dur': round(total, 2), 'rate': SR_OUT, 'segments': [],
                'best': {'any': None, 'male': None, 'female': None},
                'counts': {'male': 0, 'female': 0, 'male_sec': 0.0, 'female_sec': 0.0},
                'note': '这条音频里几乎没有人声，可能全是音乐或环境声'}

    lengths = [x for x in (max_len, 4.0, 3.0, 2.5, min_len) if min_len - 1e-6 <= x <= max_len + 1e-6]
    lengths = sorted(set(round(x, 2) for x in lengths), reverse=True)

    cands = []
    for L in lengths:
        if L > total:
            continue
        w = int(round(L / hop))
        step = max(1, int(round(0.25 / hop)))
        s = 0
        while s + w <= n:
            e = s + w
            seg_v = voiced[s:e]
            vr = float(seg_v.mean())
            if vr < 0.55:
                s += step
                continue
            fv = f0[s:e][seg_v]
            med = float(np.median(fv))
            if med <= 0:
                s += step
                continue
            # 这一段是不是只有一个人（男女混在一起就不要）
            fem_ratio = float((fv >= F_SPLIT).mean())
            purity = max(fem_ratio, 1.0 - fem_ratio)
            if purity < 0.80:
                s += step
                continue
            stab = 1.0 - min(1.0, float(np.std(fv)) / max(med, 1e-6))
            seg_r = rms[s:e]
            cv = float(np.std(seg_r)) / max(float(np.mean(seg_r)), 1e-6)
            ener = min(1.0, float(np.mean(seg_r)) / max(p95, 1e-6) / 0.45)
            if L >= 3.5:
                len_score = 1.0
            elif L >= 3.0:
                len_score = 0.92
            elif L >= 2.5:
                len_score = 0.80
            else:
                len_score = 0.60
            score = (0.32 * vr + 0.22 * stab + 0.10 * (1.0 - min(1.0, cv))
                     + 0.10 * ener + 0.14 * purity + 0.22 * len_score)
            if s * hop < 0.25:
                score -= 0.05
            cands.append({
                'start': round(s * hop, 3), 'end': round(e * hop, 3), 'dur': round(L, 2),
                'f0': round(med, 1), 'purity': round(purity, 3),
                'gender': 'female' if fem_ratio >= 0.5 else 'male',
                'score': round(float(score), 4),
            })
            s += step

    cands.sort(key=lambda x: x['score'], reverse=True)
    picked = []
    for c in cands:
        dup = False
        for p in picked:
            ov = min(c['end'], p['end']) - max(c['start'], p['start'])
            if ov > 0.5 * min(c['dur'], p['dur']):
                dup = True
                break
        if not dup:
            picked.append(c)
        if len(picked) >= 10:
            break
    picked.sort(key=lambda x: x['start'])

    def top(g):
        pool = [c for c in picked if g == 'any' or c['gender'] == g]
        pool.sort(key=lambda x: x['score'], reverse=True)
        return pool[0] if pool else None

    male = [c for c in picked if c['gender'] == 'male']
    female = [c for c in picked if c['gender'] == 'female']
    return {'ok': True, 'dur': round(total, 2), 'rate': SR_OUT, 'segments': picked,
            'best': {'any': top('any'), 'male': top('male'), 'female': top('female')},
            'counts': {'male': len(male), 'female': len(female),
                       'male_sec': round(sum(c['dur'] for c in male), 1),
                       'female_sec': round(sum(c['dur'] for c in female), 1)}}


def cut(voc_path, out_path, start=None, dur=None, parts=None):
    import numpy as np
    import soundfile as sf

    y, sr = sf.read(str(voc_path), dtype='float32')
    if y.ndim > 1:
        y = y.mean(1)

    def piece(a, b):
        i = max(0, int(round(a * sr)))
        j = min(len(y), int(round(b * sr)))
        if j <= i:
            return None
        seg = y[i:j].copy()
        f = min(int(0.008 * sr), len(seg) // 4)
        if f > 0:
            seg[:f] *= np.linspace(0, 1, f, dtype='float32')
            seg[-f:] *= np.linspace(1, 0, f, dtype='float32')
        return seg

    if parts:
        chunks = []
        used = 0.0
        for a, b in parts:
            if used >= MAX_TOTAL:
                break
            b2 = min(b, a + (MAX_TOTAL - used))
            seg = piece(a, b2)
            if seg is None:
                continue
            chunks.append(seg)
            used += len(seg) / sr
            chunks.append(np.zeros(int(0.15 * sr), dtype='float32'))
        if not chunks:
            raise RuntimeError('这些片段裁不出来')
        y = np.concatenate(chunks[:-1])
    else:
        a = max(0.0, float(start or 0))
        d = min(float(dur or 3.0), MAX_TOTAL)
        seg = piece(a, a + d)
        if seg is None:
            raise RuntimeError('起点超出音频长度')
        y = seg

    pk = float(np.max(np.abs(y))) if len(y) else 0.0
    if pk > 0.98:
        y = y * (0.98 / pk)
    Path(out_path).parent.mkdir(parents=True, exist_ok=True)
    sf.write(str(out_path), y.astype('float32'), sr, subtype='PCM_16')
    return round(len(y) / sr, 3)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('cmd', choices=['analyze', 'cut'])
    ap.add_argument('--input', default='')
    ap.add_argument('--work', default='')
    ap.add_argument('--vocals', default='')
    ap.add_argument('--out', default='')
    ap.add_argument('--start', type=float, default=0.0)
    ap.add_argument('--dur', type=float, default=3.0)
    ap.add_argument('--parts', default='')
    args = ap.parse_args()

    if args.cmd == 'analyze':
        work = Path(args.work)
        work.mkdir(parents=True, exist_ok=True)
        ff = shutil.which('ffmpeg')
        if not ff:
            raise RuntimeError('找不到 ffmpeg')
        src = work / 'in.wav'
        voc = work / 'vocals.wav'
        decode(args.input, src, ff)
        separate(src, voc)
        try:
            src.unlink()
        except Exception:
            pass
        info = analyze(voc)
        info['vocals'] = str(voc)
        print(json.dumps(info, ensure_ascii=False))
        return 0

    parts = []
    if args.parts:
        for one in args.parts.split(','):
            one = one.strip()
            if not one or '-' not in one:
                continue
            a, b = one.split('-')[:2]
            try:
                parts.append((float(a), float(b)))
            except Exception:
                continue
    sec = cut(args.vocals, args.out, args.start, args.dur, parts or None)
    print(json.dumps({'ok': True, 'path': str(args.out), 'sec': sec}, ensure_ascii=False))
    return 0


if __name__ == '__main__':
    try:
        sys.stdout.reconfigure(encoding='utf-8')
    except Exception:
        pass
    try:
        sys.exit(main())
    except Exception as e:
        print(json.dumps({'ok': False, 'error': str(e)}, ensure_ascii=False))
        sys.exit(1)
