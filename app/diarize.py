# -*- coding: utf-8 -*-
"""本地说话人分离：给每句台词标上是谁说的。全离线，不联网。"""
import argparse
import json
import sys


def overlap(a1, a2, b1, b2):
    return max(0.0, min(a2, b2) - max(a1, b1))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--wav', required=True)
    ap.add_argument('--seg-model', required=True)
    ap.add_argument('--embed-model', required=True)
    ap.add_argument('--segments', default='')
    ap.add_argument('--clusters', type=int, default=-1)
    ap.add_argument('--threshold', type=float, default=0.5)
    ap.add_argument('--out', default='')
    args = ap.parse_args()

    import sherpa_onnx

    cfg = sherpa_onnx.OfflineSpeakerDiarizationConfig(
        segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
            pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(model=args.seg_model)
        ),
        embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=args.embed_model),
        clustering=sherpa_onnx.FastClusteringConfig(num_clusters=args.clusters, threshold=args.threshold),
        min_duration_on=0.25,
        min_duration_off=0.4,
    )
    if not cfg.validate():
        print(json.dumps({'ok': False, 'error': '模型配置不合法'}, ensure_ascii=False))
        return 1

    sd = sherpa_onnx.OfflineSpeakerDiarization(cfg)
    if hasattr(sherpa_onnx, 'read_wave'):
        audio = sherpa_onnx.read_wave(args.wav)
        samples, rate = audio.samples, audio.sample_rate
    else:
        import wave as wavmod
        import numpy as np
        with wavmod.open(args.wav, 'rb') as f:
            rate = f.getframerate()
            raw = f.readframes(f.getnframes())
        samples = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
    if rate != 16000:
        print(json.dumps({'ok': False, 'error': '采样率不是 16k'}, ensure_ascii=False))
        return 1

    result = sd.process(list(samples)).sort_by_start_time()
    turns = [{'start': round(float(r.start), 2), 'end': round(float(r.end), 2), 'speaker': int(r.speaker)}
             for r in result]

    segs = []
    if args.segments:
        with open(args.segments, 'r', encoding='utf-8') as f:
            segs = json.load(f)

    for s in segs:
        st, en = float(s.get('start', 0)), float(s.get('end', 0))
        best, best_ov = None, 0.0
        for t in turns:
            ov = overlap(st, en, t['start'], t['end'])
            if ov > best_ov:
                best_ov, best = ov, t
        if best is None and turns:
            mid = (st + en) / 2
            best = min(turns, key=lambda t: abs((t['start'] + t['end']) / 2 - mid))
        s['speaker'] = int(best['speaker']) if best else 0
        s['speakerOverlap'] = round(best_ov, 2)

    speakers = sorted({t['speaker'] for t in turns}) if turns else []
    out = {'ok': True, 'count': len(speakers), 'turns': turns, 'segments': segs}

    text = json.dumps(out, ensure_ascii=False)
    if args.out:
        with open(args.out, 'w', encoding='utf-8') as f:
            f.write(text)
    print(text)
    return 0


if __name__ == '__main__':
    try:
        sys.stdout.reconfigure(encoding='utf-8')
    except Exception:
        pass
    sys.exit(main())
