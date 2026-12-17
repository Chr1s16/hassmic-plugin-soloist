#!/usr/bin/env python3
"""Analysis of run.py's output: underruns, silences, discontinuities, fill, start/pause/resume/seek latency."""
import pickle, re, sys
import numpy as np
R = 44100
def times(reads, idx):     # sample index -> when the fake speaker read it
    for t, w in reads:
        if w >= (idx + 1) * 4: return t
    return None
for out in sys.argv[1:]:
    reads, sockq, logs, ev = pickle.load(open(out + ".reads", "rb"))
    simev = {}
    for l in open(out + ".sim"):
        p = l.split()
        if p[0] == "EV": simev.setdefault(p[1], []).append(float(p[-1]))
        if p[0] == "END": end = l.strip()
    x = np.fromfile(out + ".raw", dtype="<i2").reshape(-1, 2)[:, 0].astype(float)
    nz = np.nonzero(x)[0]; start = nz[0]
    t_first = times(reads, start)
    print(f"== {out}: {len(x)/R:.0f} s at the speaker")
    print(f"   start: first sound {1000*(t_first - simev['start'][0]):.0f} ms after the writer's first write")
    # silences (10 ms blocks of zeros) and jumps of the sine, outside the pause and the stops
    n = len(x) // 441; blk = np.abs(x[:n * 441].reshape(n, 441)).max(axis=1)
    last = nz[-1]
    sil = [i for i in np.nonzero(blk == 0)[0] if start + R < i * 441 < last - R // 2]
    # jumps of the sine: a step larger than the sine's steepest (8000 * 2 pi 997 / 44100 = 1136; twice that loud after a flush)
    d = np.abs(np.diff(x[start:last - R // 2])); lim = np.where(np.abs(x[start:last - R // 2 - 1]) > 0, 1500, 1500)
    loud_i = np.nonzero(np.abs(x) > 12000)[0]; li = loud_i[0] - start if len(loud_i) else len(d)
    jumps = int((d[:li] > 1500).sum() + (d[li:] > 3000).sum())
    print(f"   10 ms silences after start: {len(sil)}; sine jumps: {jumps} (the flush's own switch counts 1)")
    if "pause" in simev:
        tp, tr, tf = simev["pause"][0], simev["resume"][0], simev["flush"][0]
        ts = np.array([times(reads, i) or 1e18 for i in range(0, len(x), 441)])
        # last sound before the pause took effect, first after resume, first loud (post-flush) sample
        blk_t = ts[:len(blk)]
        # paused, the plugin stops writing: the speaker reads nothing, so the last read before the gap is the pause
        rt = [t for t, w in reads if tp - 1 < t < tr + 1]
        gaps = [(rt[i + 1] - rt[i], rt[i]) for i in range(len(rt) - 1)]
        if gaps: g = max(gaps); print(f"   pause: the speaker's last read {1000*(g[1] - tp):.0f} ms after the pause (then nothing for {g[0]:.1f} s)")
        after = [i for i in range(len(blk)) if blk_t[i] > tr and blk[i] > 0]
        if after: print(f"   resume: sound {1000*(blk_t[after[0]] - tr):.0f} ms after play")
        loud = [i for i in range(len(blk)) if blk_t[i] > tf and blk[i] > 12000]
        if loud: print(f"   seek (flush): new audio {1000*(blk_t[loud[0]] - tf):.0f} ms after the flush")
        sil_play = [i for i in sil if not (tp - 0.5 < blk_t[i] < tr + 0.5) and not (39.5 < blk_t[i] - simev['start'][0] < 46)]
        print(f"   silences outside the pause and the stop: {len(sil_play)}")
    sq = np.array([(t, q * 1000 / (R * 4)) for t, q in sockq]); t00 = simev["start"][0]
    lines = [l for _, l in logs if "audio: paced" in l or "transport" in l or "drift" in l]
    for l in lines[-12:]: print("   [plugin]", l.split("] ", 1)[-1][:170])
    print("  ", end)
    if ev: print("   events:", [(e, round(t - t00, 1)) for e, t in ev])
