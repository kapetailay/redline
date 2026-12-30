"""Room loudness per step. Counts only sound that matches what was played, so voices and room noise don't inflate results."""
import numpy as np, subprocess, sys
rec, test, fit, clips = sys.argv[1:5]
SR, NF = 48000, 4096
def A(f):
    g = f*f; return 12194**2*g**2/((g+20.6**2)*np.sqrt((g+107.7**2)*(g+737.9**2))*(g+12194**2))/0.79434
def match(ref, x):
    N = 1 << int(np.ceil(np.log2(len(ref)+len(x))))
    # Whitened over 200-8000 Hz, so repetitive music still gives one sharp match. Playback is always 0.2-1.5 s in.
    G = np.conj(np.fft.rfft(x*np.hanning(len(x)), N))*np.fft.rfft(ref, N); f = np.fft.rfftfreq(N, 1/SR)
    c = abs(np.fft.irfft(np.where((f > 200) & (f < 8000), G/(abs(G)+1e-30), 0)))[:int(1.5*SR)]
    k = int(c[int(.2*SR):].argmax())+int(.2*SR); return max(0, k-64), c[k]/np.sqrt((c**2).mean())
def coherent_dba(ref, x, k):
    r = ref[k:k+len(x)]; x = x[:len(r)]; w = np.hanning(NF); xx = xy = yy = 0; K = 0
    for i in range(0, len(r)-NF+1, NF//4):
        R, X = np.fft.rfft(r[i:i+NF]*w), np.fft.rfft(x[i:i+NF]*w)
        xx = xx+abs(R)**2; xy = xy+np.conj(R)*X; yy = yy+abs(X)**2; K += 1
    c = abs(xy)**2/(xx+1e-20); c = np.maximum(c-(yy-c)/(K/2), 0)
    return 10*np.log10((c*A(np.fft.rfftfreq(NF, 1/SR))**2).sum()*2/(K*NF*(w*w).sum())+1e-20)
LIMIT = 12
# Conditions, in order: name:mode:boost:shape. The first is the baseline.
conds = [c.split(':') for c in open(f'{rec}/conditions').read().split()]; base = conds[0][0]
bad = 0; print(f"{'clip':8}{'':10}{'room gain dB, run 1 / run 2':>30}   mean")
for clip in sys.argv[5:]:
    src = f'{rec}/_src.f32'
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-i', f'{clips}/c_{clip}.wav', '-f', 'f32le', src], check=True)
    L = {}
    for m, num, boost, shape in conds:
        out = f'{rec}/_ref.f32'; subprocess.run([test, 'render', '0' if num == 'off' else num, boost, fit, src, out, shape], check=True)
        ref = np.fromfile(out, np.float32).reshape(-1, 2).mean(1)
        for rep in '12':
            x = np.fromfile(f'{rec}/{clip}.{m}.{rep}.f32', np.float32); k, s = match(ref, x)
            if s < LIMIT: bad += 1
            L[m, rep] = coherent_dba(ref, x, k) if s >= LIMIT else np.nan
    for m, *_ in conds[1:]:
        g = [L[m, r]-L[base, r] for r in '12']; print(f"{clip:8}{m:10}{g[0]:>18.1f} / {g[1]:<9.1f}   {np.mean(g):.1f}")
print(f"unusable steps: {bad}")
