# -*- coding: utf-8 -*-
"""
算两段音频的时间偏移，用能量包络做互相关。
同一个人说同一段话，哪怕音色不同，出声/停顿的位置几乎一样，所以包络对得上。
用法：python align.py 原视频音轨.wav 新配音.wav
输出 JSON：offset 正数表示配音要往后推，负数表示要往前挪。
"""
import sys
import json
import numpy as np
import soundfile as sf

SR = 8000
HOP = 80  # 10ms 一格


def load(path):
    x, fs = sf.read(path, dtype='float32', always_2d=True)
    x = x.mean(axis=1)
    if fs != SR and len(x) > 1:
        n = int(round(len(x) * SR / fs))
        if n < 2:
            n = 2
        idx = np.linspace(0, len(x) - 1, n)
        x = np.interp(idx, np.arange(len(x)), x).astype(np.float32)
    return x.astype(np.float32)


def env(x):
    n = len(x) // HOP * HOP
    if n < HOP * 4:
        return np.zeros(1, dtype=np.float32)
    w = x[:n].reshape(-1, HOP)
    return np.sqrt((w ** 2).mean(axis=1)).astype(np.float32)


def main():
    if len(sys.argv) < 3:
        print(json.dumps({'ok': False, 'error': '要两个 wav 路径'}, ensure_ascii=False))
        return
    try:
        a = env(load(sys.argv[1]))
        b = env(load(sys.argv[2]))
    except Exception as exc:
        print(json.dumps({'ok': False, 'error': str(exc)}, ensure_ascii=False))
        return

    if len(a) < 4 or len(b) < 4:
        print(json.dumps({'ok': False, 'error': '音频太短，算不了'}, ensure_ascii=False))
        return

    a = a - a.mean()
    b = b - b.mean()

    n = 1
    while n < len(a) + len(b):
        n <<= 1
    A = np.fft.rfft(a, n)
    B = np.fft.rfft(b, n)
    cc = np.fft.irfft(A * np.conj(B), n)
    cc = np.concatenate([cc[-(len(b) - 1):], cc[:len(a)]])
    lags = np.arange(-len(b) + 1, len(a))

    limit = int(30 * SR / HOP)
    keep = np.abs(lags) <= limit
    cc = cc[keep]
    lags = lags[keep]
    if cc.size == 0:
        print(json.dumps({'ok': False, 'error': '没有可比的重叠区'}, ensure_ascii=False))
        return

    k = int(np.argmax(cc))
    lag = int(lags[k])

    den = float(np.sqrt((a ** 2).sum() * (b ** 2).sum()))
    if den <= 1e-9:
        print(json.dumps({'ok': False, 'error': '音频几乎是静音'}, ensure_ascii=False))
        return
    score = float(cc[k]) / den

    offset = lag * HOP / SR
    print(json.dumps({
        'ok': True,
        'offset': round(offset, 3),
        'score': round(score, 3),
        'lagMs': lag * 10,
        'aSec': round(len(a) * HOP / SR, 2),
        'bSec': round(len(b) * HOP / SR, 2),
    }, ensure_ascii=False))


main()
