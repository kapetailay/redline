// Offline checks, no sound. Also renders raw f32 stereo files: test render <mode> <boost> <fit.txt|-> in.f32 out.f32 [band1,band2,band3,band4,output dB]
#undef NDEBUG
#include "Engine.h"
#include "Stages.h"
#include "Calibrate.h"
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
using Sig = std::vector<float>;  // interleaved stereo
static int failures = 0;
#define CHECK(c, ...) do { if (!(c)) { failures++; printf("  FAIL line %d: %s  ", __LINE__, #c); printf(__VA_ARGS__); puts(""); } } while (0)

static void loadFit(Redline* e, const char* path) {
    FILE* f = fopen(path, "r"); if (!f) return;
    float lc, hz[8], db[8], q[8]; int n = 0;
    if (fscanf(f, "%f", &lc) == 1) { while (n < 8 && fscanf(f, "%f %f %f", hz + n, db + n, q + n) == 3) n++; rl_set_fit(e, lc, hz, db, q, n); }
    fclose(f);
}
static Sig make(double sr, double secs, std::function<double(double, int)> f) {
    int n = int(sr * secs); Sig s(2 * n); for (int i = 0; i < n; i++) for (int c = 0; c < 2; c++) s[2 * i + c] = float(f(i / sr, c)); return s;
}
static Sig tone(double hz, double db, double sr = 48000, double secs = 2) { return make(sr, secs, [=](double t, int) { return db2lin(db) * sin(2 * M_PI * hz * t); }); }
static double noise() { return 2.0 * rand() / RAND_MAX - 1; }
// Level in dB of one frequency over the second half of a signal (left channel, Hann window); a full-scale sine reads 0.
static double level(const Sig& s, double hz, double sr = 48000) {
    size_t n = s.size() / 2, a = n / 2; double re = 0, im = 0, w = 0;
    for (size_t i = a; i < n; i++) { double h = 0.5 - 0.5 * cos(2 * M_PI * (i - a) / (n - a)); re += h * s[2 * i] * cos(2 * M_PI * hz * i / sr); im += h * s[2 * i] * sin(2 * M_PI * hz * i / sr); w += h; }
    return 20 * log10(2 * std::hypot(re, im) / w + 1e-12);
}
template <class F> static Sig each(Sig s, F f) { for (size_t i = 0; i < s.size(); i += 2) f(&s[i]); return s; }
static double lufs(const Sig& s, double sr = 48000) { Loudness m; m.set(sr); double t = 0; int k = 0; for (size_t i = 0; i < s.size(); i += 2) if (m.run(&s[i]) && i > s.size() / 2) { t += pow(10, m.block / 10); k++; } return 10 * log10(t / k + 1e-12); }
// Independent true-peak meter: 16x windowed-sinc interpolation, not the engine's own filter.
static double truePeakDB(const Sig& s) {
    static double h[16][64]; static bool ready = false;
    if (!ready) { for (int p = 0; p < 16; p++) for (int k = 0; k < 64; k++) { double x = k - 32 + p / 16., w = 0.5 + 0.5 * cos(M_PI * x / 32.5); h[p][k] = (x == 0 ? 1 : sin(M_PI * x) / (M_PI * x)) * w; } ready = true; }
    double m = 0; int n = int(s.size() / 2);
    for (int c = 0; c < 2; c++) for (int i = 64; i < n; i++) for (int p = 0; p < 16; p++) { double y = 0; for (int k = 0; k < 64; k++) y += h[p][k] * s[2 * (i - k) + c]; m = std::max(m, std::fabs(y)); }
    return 20 * log10(m + 1e-12);
}
static Sig run(const Sig& in, int mode, float boost, double sr = 48000, bool fit = true) {
    auto* e = rl_create(sr); if (fit) loadFit(e, "fit.txt"); rl_set(e, mode, boost);
    Sig out(in.size()); int n = int(in.size() / 2);
    for (int i = 0; i < n; i += 480) rl_process(e, &in[2 * i], &out[2 * i], std::min(480, n - i));
    rl_destroy(e); return out;
}

static void stage1() { LevelMatch m; m.gain = db2lin(12.04f); auto o = each(tone(1000, -20), [&](float* s) { m.run(s); }); CHECK(fabs(level(o, 1000) + 7.96) < 0.01, "%.3f", level(o, 1000)); }
static void stage2() {
    for (double sr : {16000., 44100., 48000., 96000.}) { double l = lufs(tone(997, -23, sr), sr); CHECK(fabs(l + 23) < 0.15, "rate %.0f reads %.2f", sr, l); }
    auto settle = [](double db, float boost, double secs = 10) { AutoGain g; g.meter.set(48000); each(tone(997, db, 48000, secs), [&](float* s) { g.run(s, boost); }); return g.db; };
    CHECK(fabs(settle(-24, 24) - 8) < 0.2, "%.2f", settle(-24, 24));
    CHECK(fabs(settle(-50, 24) - 12) < 0.1, "cap %.2f", settle(-50, 24));
    CHECK(settle(-10, 24) == 0, "loud input must not be raised");
    CHECK(fabs(settle(-40, 3) - 3) < 0.1, "limited by boost %.2f", settle(-40, 3));
    CHECK(settle(-24, 24, 1) < 3.5, "must rise slowly, got %.2f", settle(-24, 24, 1));
    AutoGain g; g.meter.set(48000); each(tone(997, -24, 48000, 6), [&](float* s) { g.run(s, 24); }); float before = g.db;
    each(Sig(48000 * 20), [&](float* s) { g.run(s, 24); }); CHECK(fabs(g.db - before) < 0.5, "gain moved in silence %.2f -> %.2f", before, g.db);
}
static void stage3() { LowCut c; c.set(48000, 180); auto f = [&](double hz) { return level(each(tone(hz, -20), [&](float* s) { c.run(s); }), hz) + 20; }; CHECK(f(60) < -35, "%.1f", f(60)); CHECK(fabs(f(180) + 6) < 0.2, "%.2f", f(180)); CHECK(fabs(f(1000)) < 0.1, "%.2f", f(1000)); }
static void stage4() {
    BassIllusion b; b.set(48000, 180);
    auto o = each(tone(90, -20), [&](float* s) { float h = b.run(s); s[0] = s[1] = h; });
    CHECK(level(o, 180) > -36, "2nd %.1f", level(o, 180)); CHECK(level(o, 270) > -38, "3rd %.1f", level(o, 270));
    CHECK(level(o, 90) < level(o, 180) - 20, "fundamental %.1f", level(o, 90)); CHECK(level(o, 0.01) < -70, "DC %.1f", level(o, 0.01));
    BassIllusion c; c.set(48000, 180); auto hi = each(tone(2000, -20), [&](float* s) { float h = c.run(s); s[0] = s[1] = h; }); CHECK(level(hi, 4000) < -80 && level(hi, 2000) < -60, "must ignore treble %.1f %.1f", level(hi, 4000), level(hi, 2000));
    BassIllusion d; d.set(48000, 180); for (float v : each(Sig(9600), [&](float* s) { s[0] = d.run(s); })) CHECK(v == 0, "noise from silence");
}
static void stage5() { FitEQ q; q.n = 1; q.b[0].set(Biquad::PEAK, 48000, 1000, 0.8, 3); auto f = [&](double hz) { return level(each(tone(hz, -20), [&](float* s) { q.run(s); }), hz) + 20; }; CHECK(fabs(f(1000) - 3) < 0.05, "%.2f", f(1000)); CHECK(fabs(f(40)) < 0.1, "%.2f", f(40)); }
static void stage6() {
    auto go = [](Sig s, float boost) { FourBand b; b.set(48000); return each(s, [&](float* x) { b.run(x, boost); }); };
    for (double hz : {60., 300., 700., 1200., 4500., 12000.}) { double d = level(go(tone(hz, -60), 24), hz) + 60; CHECK(fabs(d) < 0.15, "quiet signal must pass flat, %.0f Hz %.2f", hz, d); }
    double a = level(go(tone(700, -20), 24), 700), b = level(go(tone(700, -10), 24), 700); CHECK(b - a > 2.4 && b - a < 5, "10 dB louder in gives %.2f", b - a);  // 2.5 from the 4:1 band, a little more from its neighbours
    auto mix = make(48000, 2, [](double t, int) { return db2lin(-40) * sin(2 * M_PI * 2500 * t) + db2lin(-6) * sin(2 * M_PI * 80 * t); });
    double d = level(go(mix, 24), 2500) - level(go(tone(2500, -40), 24), 2500); CHECK(fabs(d) < 0.5, "loud bass moved the voice band by %.2f dB", d);
}
static void stage7() {
    auto go = [](Sig s, bool on = true) { SoftClip c; c.enabled = on; return each(s, [&](float* x) { c.run(x); }); };
    for (double hz : {100., 5000., 15000.}) { double g = level(go(tone(hz, -6)), hz) + 6; CHECK(fabs(g) < 0.1, "transparent below knee, %.0f Hz %.3f", hz, g); }
    CHECK(level(go(tone(1000, -6)), 3000) < -90, "distortion below knee %.1f", level(go(tone(1000, -6)), 3000));
    auto hot = tone(9000, 6); SoftClip ref; auto naive = each(hot, [&](float* s) { s[0] = ref.shape(s[0]); s[1] = ref.shape(s[1]); });
    double a = level(go(hot), 3000), n = level(naive, 3000); CHECK(a < n - 25, "fold-back tone %.1f vs naive %.1f", a, n);
    float top = 0; for (float v : go(tone(200, 20))) top = std::max(top, std::fabs(v)); CHECK(lin2db(top) < 5, "%.2f", lin2db(top));
}
static const char* KIND[] = {"noise", "clicks", "bass bursts", "fs/4 sine, worst phase", "square 7 kHz", "clipped mix"};
static Sig hard(int kind, double sr, double secs) {
    srand(1); return make(sr, secs, [=](double t, int c) -> double {
        switch (kind) {
            case 0: return noise();
            case 1: return int(t * sr) % int(sr / 5) == 0;
            case 2: return int(t * 4) % 2 ? sin(2 * M_PI * 60 * t) : 0;
            case 3: return (int(t * 10) % 2) * sin(M_PI / 2 * t * sr + M_PI / 4);
            case 4: return sin(2 * M_PI * 7000 * t) > 0 ? 1 : -1;
            default: return std::clamp(1.5 * sin(2 * M_PI * 110 * t) + sin(2 * M_PI * (1900 + 100 * c) * t) + 0.6 * noise(), -1., 1.);
        }
    });
}
static void stage8() {
    for (int k = 0; k < 6; k++) { Limiter l; l.set(48000); double p = truePeakDB(each(each(hard(k, 48000, 1.5), [](float* s) { s[0] *= 8; s[1] *= 8; }), [&](float* s) { l.run(s); })); CHECK(p <= -1.0, "%s true peak %.2f", KIND[k], p); }
    Limiter l; l.set(48000); auto in = tone(1000, -6), o = each(in, [&](float* s) { l.run(s); }); size_t d = 2 * l.delay(); float err = 0; for (size_t i = d; i < o.size(); i++) err = std::max(err, std::fabs(o[i] - in[i - d])); CHECK(err < 1e-6, "must not touch quiet audio, error %g", err);
}
static void whole() {
    double worst = -99;
    for (double sr : {8000., 16000., 24000., 44100., 48000., 96000., 192000.}) for (int mode : {1, 2, 3}) for (float boost : {6.f, 24.f, 30.f}) for (int k = 0; k < 6; k++) {
        double p = truePeakDB(run(hard(k, sr, sr > 50000 ? 0.4 : 1), mode, boost, sr)); worst = std::max(worst, p); CHECK(p <= -1.0, "rate %.0f mode %d boost %.0f %s: %.2f dBTP", sr, mode, boost, KIND[k], p);
    }
    printf("  worst true peak %.2f dBTP (limit -1.0)\n", worst);
    auto bad = make(48000, 1, [](double t, int) -> double { int i = int(t * 48000); return i % 777 == 0 ? NAN : i % 555 == 0 ? INFINITY : i % 333 == 0 ? 1e30 : 0.1 * sin(6000 * t); });
    for (int m = 0; m <= 4; m++) for (float v : run(bad, m, 24)) if (!std::isfinite(v)) { CHECK(false, "invalid sample, mode %d", m); break; }
    for (int m = 0; m <= 4; m++) for (float v : run(Sig(96000), m, 30)) if (v != 0) { CHECK(false, "noise from silence, mode %d", m); break; }
    for (float v : run(tone(500, -6), RL_MUTE, 24)) if (v != 0) { CHECK(false, "mute leaks"); break; }
    // Pass-through and zero boost return the original exactly, just delayed.
    auto in = hard(5, 48000, 1); auto* e = rl_create(48000); size_t d = 2 * rl_latency(e); printf("  engine delay %.2f ms\n", d / 2 / 48.); rl_destroy(e);
    for (int m : {0, 2, 3}) { auto o = run(in, m, 0); float err = 0; for (size_t i = 24000; i < o.size(); i++) err = std::max(err, std::fabs(o[i] - in[i - d])); CHECK(err < 2e-4, "mode %d at zero boost, error %g", m, err); }
    // The wet path has the same delay as the dry path.
    { Sig c(96000); c[40000] = c[40001] = 0.05f; auto o = run(c, RL_SIMPLE, 1); size_t best = 0; for (size_t i = 0; i < o.size(); i += 2) if (std::fabs(o[i]) > std::fabs(o[best])) best = i; CHECK(best == 40000 + d, "wet %zu dry %zu", best, 40000 + d); }
    // More boost is never quieter, and never quieter than the original.
    for (double db : {-35., -22., -14.}) for (int m : {2, 3}) {
        srand(2); double lp = 0; auto src = make(48000, 9, [&](double t, int) { lp += 0.15 * (noise() - lp); return db2lin(db) * 3 * lp * (0.4 + 0.6 * fabs(sin(2 * M_PI * 2.3 * t))); });
        double prev = lufs(run(src, RL_PASS, 0)); for (float b : {3.f, 6.f, 12.f, 18.f, 24.f}) { double l = lufs(run(src, m, b)); CHECK(l > prev - 0.3, "mode %d input %.0f dB boost %.0f: %.1f after %.1f LUFS", m, db, b, l, prev); prev = l; }
    }
    // Distortion: four tones in, everything else that comes out is unwanted.
    for (double db : {-24., -14., -6.}) {
        const double hz[4] = {400, 950, 2200, 5200}; auto o = run(make(48000, 8, [&](double t, int) { double s = 0; for (double f : hz) s += sin(2 * M_PI * f * t + f) / 4; return db2lin(db) * s; }), 3, 24);
        double tones = 0, all = 0, w = 0; for (double f : hz) tones += pow(10, level(o, f) / 10) / 2;
        size_t n = o.size() / 2, a = n / 2; for (size_t i = a; i < n; i++) { double h = 0.5 - 0.5 * cos(2 * M_PI * (i - a) / (n - a)); all += h * o[2 * i] * o[2 * i]; w += h; }
        double d = 100 * sqrt(std::max(0., all / w - tones) / tones); printf("  distortion at %.0f dB input: %.1f%%\n", db, d); CHECK(d < 5, "%.1f%%", d);
    }
    // Switching modes or boost while playing must not click: compare sample steps with those of steady playback.
    { auto t = tone(300, -12, 48000, 4); auto* x = rl_create(48000); Sig o(t.size()); float jump = 0; int seq[][2] = {{3, 24}, {0, 0}, {1, 12}, {4, 0}, {2, 24}, {3, 3}, {3, 24}};
      for (int i = 0, b = 0; i + 480 <= int(t.size() / 2); i += 480, b++) { int* q = seq[(b / 40) % 7]; rl_set(x, q[0], q[1]); rl_process(x, &t[2 * i], &o[2 * i], 480); }
      for (size_t i = 2; i < o.size(); i++) jump = std::max(jump, std::fabs(o[i] - o[i - 2])); CHECK(jump < 0.12, "largest step %.3f", jump); rl_destroy(x); }
}
static void layouts() {  // mono call-mode headsets, 8-channel interfaces and split buffers must all get sound
    Sig in = tone(500, -12, 48000, 0.2); const UInt32 F = UInt32(in.size() / 2); struct { int bufs, ch; } L[] = {{1, 2}, {1, 1}, {1, 8}, {2, 1}, {4, 2}};
    for (auto l : L) {
        std::vector<char> m(sizeof(AudioBufferList) + 8 * sizeof(AudioBuffer)); auto* o = (AudioBufferList*)m.data(); o->mNumberBuffers = l.bufs; std::vector<Sig> d(l.bufs, Sig(F * l.ch, 9.f));
        for (int i = 0; i < l.bufs; i++) o->mBuffers[i] = {UInt32(l.ch), UInt32(F * l.ch * 4), d[i].data()};
        AudioBufferList ib{1, {{2, F * 8, in.data()}}}; auto* e = rl_mixer_create(48000, 1); rl_mixer_set(e, 0, RL_PASS, 0, 0); AudioTimeStamp t{};
        rl_ioproc(0, &t, &ib, &t, o, &t, e); float first = 0, second = 0, rest = 0;
        for (int b = 0, idx = 0; b < l.bufs; b++) for (int c = 0; c < l.ch; c++, idx++) for (UInt32 i = 0; i < F; i++) { float v = std::fabs(d[b][i * l.ch + c]); (idx == 0 ? first : idx == 1 ? second : rest) = std::max(idx == 0 ? first : idx == 1 ? second : rest, v); }
        CHECK(first > 0.2 && rest == 0 && (l.bufs * l.ch == 1 || second > 0.2), "%d x %d ch: %.2f %.2f %.2f", l.bufs, l.ch, first, second, rest);
        ib.mBuffers[0].mData = nullptr; rl_ioproc(0, &t, &ib, &t, o, &t, e); CHECK(d[0][0] == 0 && rl_mixer_stats(e).badLayout == 1, "missing input must give silence"); rl_mixer_destroy(e);
    }
}
// Runs a mixer over several stereo inputs.
static Sig mixdown(std::vector<Sig> in, std::function<void(Mixer*)> setup) {
    auto* m = rl_mixer_create(48000, int(in.size())); setup(m); Sig out(in[0].size()); AudioTimeStamp t{};
    std::vector<char> mem(sizeof(AudioBufferList) + 16 * sizeof(AudioBuffer)); auto* l = (AudioBufferList*)mem.data(); l->mNumberBuffers = UInt32(in.size());
    for (size_t at = 0; at + 1024 <= out.size(); at += 1024) {
        for (size_t i = 0; i < in.size(); i++) l->mBuffers[i] = {2, 4096, &in[i][at]};
        AudioBufferList o{1, {{2, 4096, &out[at]}}}; rl_ioproc(0, &t, l, &t, &o, &t, m);
    }
    rl_mixer_destroy(m); return out;
}
static void mixer() {
    auto a = tone(500, -40, 48000, 6), b = tone(2000, -40, 48000, 6);
    auto go = [&](float offB, float boost, int mode) { return mixdown({a, b}, [=](Mixer* m) { rl_mixer_set(m, 0, mode, boost, 0); rl_mixer_set(m, 1, mode, boost, offB); }); };
    auto flat = go(0, 0, RL_FULL); CHECK(fabs(level(flat, 500) + 40) < 0.05 && fabs(level(flat, 2000) + 40) < 0.05, "%.2f %.2f", level(flat, 500), level(flat, 2000));
    for (float off : {-24.f, -6.f, 6.f, 12.f}) for (float boost : {0.f, 6.f}) {
        auto x = go(off, boost, RL_FULL), base = go(0, boost, RL_FULL); double other = level(x, 500) - level(base, 500), own = level(x, 2000) - level(base, 2000);
        CHECK(fabs(other) < 0.1, "offset %.0f moved the other app by %.2f dB", off, other);
        CHECK(off < 0 ? fabs(own - off) < 0.1 : own > off * 0.9, "offset %.0f gave %.2f dB", off, own);
    }
    auto loud = mixdown({hard(5, 48000, 2), hard(0, 48000, 2), hard(2, 48000, 2)}, [](Mixer* m) { for (int i = 0; i < 3; i++) rl_mixer_set(m, i, RL_SPEAKER, 24, 12); });
    CHECK(truePeakDB(loud) <= -1, "three loud apps together: %.2f dBTP", truePeakDB(loud));
}
// The loudness readout must match an offline meter, and the fair A/B must land on the original's loudness.
static void readout() {
    for (float boost : {6.f, 24.f}) {
        auto in = hard(0, 48000, 8); for (float& v : in) v *= 0.1f;
        auto go = [&](float trim) { RLStats s{}; auto* m = rl_mixer_create(48000, 1); float flat[4] = {}; rl_set_shape(rl_mixer_engine(m, 0), flat, trim); rl_mixer_set(m, 0, RL_SPEAKER, boost, 0);
            Sig o(1024); AudioTimeStamp t{}; for (size_t at = 0; at + 1024 <= in.size(); at += 1024) { AudioBufferList i{1, {{2, 4096, &in[at]}}}, b{1, {{2, 4096, o.data()}}}; rl_ioproc(0, &t, &i, &t, &b, &t, m); }
            s = rl_mixer_stats(m); rl_mixer_destroy(m); return s; };
        auto a = go(0); float gain = a.lufsOut - a.lufsIn; auto b = go(-gain); Sig tail(in.end() - 2 * 48000 * 3, in.end());
        CHECK(fabs(a.lufsIn - lufs(tail)) < 0.5, "input reads %.2f, offline %.2f", a.lufsIn, lufs(tail));
        CHECK(gain > 3, "boost %.0f reads %+.2f dB", boost, gain); CHECK(fabs(b.lufsOut - b.lufsIn) < 0.2, "A/B sides differ by %.2f dB", b.lufsOut - b.lufsIn);
    }
}
static void calibration() {
    const double sr = 48000; const int M = 48000 * 3, L = M + 48000; Sig swp(M); cal_sweep(swp.data(), M, sr);
    // Simulated speaker: weak bass, a 1 kHz resonance, 150 ms delay, one room echo, noise.
    auto record = [&](double noiseLevel, unsigned seed) { srand(seed); Sig r(L); Biquad hp[2], pk; for (auto& h : hp) h.set(Biquad::HP, sr, 200, M_SQRT1_2); pk.set(Biquad::PEAK, sr, 1000, 1, 8);
        std::vector<double> d(L); for (int i = 0; i < M; i++) d[i] = 0.1 * pk.run(hp[1].run(hp[0].run(swp[i], 0), 0), 0);
        for (int i = 0; i < L; i++) r[i] = float((i >= 7200 ? d[i - 7200] : 0) + (i >= 16800 ? 0.3 * d[i - 16800] : 0) + noiseLevel * noise()); return r; };
    float db[CAL_BANDS], db2[CAL_BANDS], snr[CAL_BANDS]; auto r = record(0.001, 1); CHECK(cal_analyze(r.data(), L, swp.data(), M, sr, db, snr), "no peak");
    for (int b = 2; b < CAL_BANDS; b++) { double f = cal::bandHz(b), want = 0; Biquad h; h.set(Biquad::HP, sr, 200, M_SQRT1_2); Biquad p; p.set(Biquad::PEAK, sr, 1000, 1, 8);
        auto mag = [&](const Biquad& q) { cal::C z = std::polar(1., -2 * M_PI * f / sr); return 20 * log10(std::abs((q.b0 + q.b1 * z + q.b2 * z * z) / (1. + q.a1 * z + q.a2 * z * z))); };
        want = -20 + 2 * mag(h) + mag(p); CHECK(fabs(db[b] - want) < 1, "%.0f Hz: measured %.1f, true %.1f", f, db[b], want); CHECK(snr[b] > 10, "%.0f Hz SNR %.0f", f, snr[b]); }
    r = record(0.001, 9); cal_analyze(r.data(), L, swp.data(), M, sr, db2, snr); for (int b = 2; b < CAL_BANDS; b++) CHECK(fabs(db[b] - db2[b]) < 1, "repeat differs by %.1f at %.0f Hz", db[b] - db2[b], cal::bandHz(b));
    float lc, hz; cal_derive(db, &lc, &hz); CHECK(lc >= 120 && lc <= 260, "low cut %.0f", lc); CHECK(hz >= 790 && hz <= 1300, "boost at %.0f", hz);
    Sig junk(L); for (auto& v : junk) v = float(0.05 * noise()); bool ok = cal_analyze(junk.data(), L, swp.data(), M, sr, db, snr); float worst = 99; for (int b = 4; b < 20; b++) worst = std::min(worst, snr[b]); CHECK(!ok || worst < 10, "noise alone must be rejected, SNR %.0f", worst);
}
static void cpu() { for (double sr : {48000., 192000.}) { auto in = hard(5, sr, 4); auto t = std::chrono::steady_clock::now(); run(in, 3, 24, sr); double p = 100 * std::chrono::duration<double>(std::chrono::steady_clock::now() - t).count() / 4; printf("  load at %.0f kHz: %.1f%% of one core\n", sr / 1000, p); if (sr == 48000) CHECK(p < 5, "%.1f", p); } }

int main(int c, char** v) {
    if (c == 7 || c == 8) {
        auto* e = rl_create(48000); loadFit(e, v[4]); rl_set(e, atoi(v[2]), atof(v[3]));
        float b[5] = {}; if (c == 8 && sscanf(v[7], "%f,%f,%f,%f,%f", b, b + 1, b + 2, b + 3, b + 4) == 5) rl_set_shape(e, b, b[4]);
        FILE *i = fopen(v[5], "rb"), *o = fopen(v[6], "wb"); if (!i || !o) return 1; float a[1024], o2[1024]; size_t n;
        while ((n = fread(a, 8, 512, i))) { rl_process(e, a, o2, int(n)); fwrite(o2, 8, n, o); }
        fclose(o); return 0;
    }
    std::pair<const char*, void (*)()> all[] = {{"1 level match", stage1}, {"2 loudness and auto gain", stage2}, {"3 low cut", stage3}, {"4 bass illusion", stage4}, {"5 speaker EQ", stage5}, {"6 four-band compressor", stage6}, {"7 soft clipper", stage7}, {"8 true-peak limiter", stage8}, {"whole engine", whole}, {"device layouts", layouts}, {"per-app mixing", mixer}, {"loudness readout", readout}, {"speaker calibration", calibration}, {"processor load", cpu}};
    for (auto& [name, f] : all) { int before = failures; f(); printf("%s  %s\n", failures == before ? "ok  " : "FAIL", name); fflush(stdout); }
    return failures ? 1 : 0;
}
