// The eight engine stages. Each is independent, allocation-free while running, and tested on its own in test.cpp.
#pragma once
#include <algorithm>
#include <array>
#include <cmath>
#include <vector>

inline float db2lin(float d) { return std::pow(10.f, d / 20.f); }
inline float lin2db(float x) { return 20 * std::log10(x + 1e-9f); }
inline double onePole(double ms, double sr) { return 1 - std::exp(-1000. / (ms * sr)); }

struct Biquad {
    double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0, z1[2] = {}, z2[2] = {};
    enum Kind { LP, HP, AP, PEAK };
    void set(Kind k, double sr, double f, double q, double db = 0) {
        f = std::min(f, 0.45 * sr);  // Bluetooth call mode can run as low as 8 kHz
        double w = 2 * M_PI * f / sr, c = cos(w), al = sin(w) / (2 * q), A = pow(10, db / 40), a0 = 1 + al;
        a1 = -2 * c; a2 = 1 - al;
        switch (k) {
            case LP: b0 = b2 = (1 - c) / 2; b1 = 1 - c; break;
            case HP: b0 = b2 = (1 + c) / 2; b1 = -(1 + c); break;
            case AP: b0 = 1 - al; b1 = -2 * c; b2 = 1 + al; break;
            case PEAK: b0 = 1 + al * A; b1 = -2 * c; b2 = 1 - al * A; a0 = 1 + al / A; a2 = 1 - al / A; break;
        }
        b0 /= a0; b1 /= a0; b2 /= a0; a1 /= a0; a2 /= a0;
    }
    double run(double x, int ch) {
        double y = b0 * x + z1[ch];
        z1[ch] = b1 * x - a1 * y + z2[ch];
        z2[ch] = b2 * x - a2 * y;
        return y;
    }
};

// 1. Level match: undoes a known fixed attenuation of the captured signal.
struct LevelMatch { float gain = 1; void run(float s[2]) { s[0] *= gain; s[1] *= gain; } };

// 2. Loudness meter (ITU-R BS.1770 weighting, 3 s window, gated) and slow automatic gain.
struct Loudness {
    static constexpr int BLOCKS = 30;  // of 100 ms
    Biquad shelf, high; double acc = 0; int n = 0, len = 4800, count = 0, pos = 0; std::array<double, BLOCKS> p{};
    float lufs = -120, block = -120;
    void set(double sr) {
        len = int(sr / 10);
        double K = tan(M_PI * 1681.974450955533 / sr), Q = 0.7071752369554196, Vh = pow(10, 3.999843853973347 / 20), Vb = pow(Vh, 0.4996667741545416), a0 = 1 + K / Q + K * K;
        shelf.b0 = (Vh + Vb * K / Q + K * K) / a0; shelf.b1 = 2 * (K * K - Vh) / a0; shelf.b2 = (Vh - Vb * K / Q + K * K) / a0;
        shelf.a1 = 2 * (K * K - 1) / a0; shelf.a2 = (1 - K / Q + K * K) / a0;
        K = tan(M_PI * 38.13547087602444 / sr); Q = 0.5003270373238773; a0 = 1 + K / Q + K * K;
        high.b0 = 1; high.b1 = -2; high.b2 = 1; high.a1 = 2 * (K * K - 1) / a0; high.a2 = (1 - K / Q + K * K) / a0;
    }
    static float toLufs(double power) { return float(-0.691 + 10 * std::log10(power + 1e-12)); }
    bool run(const float s[2]) {  // true when a new block is ready
        for (int ch = 0; ch < 2; ch++) { double y = high.run(shelf.run(s[ch], ch), ch); acc += y * y; }
        if (++n < len) return false;
        block = toLufs(acc / n); p[pos] = acc / n; pos = (pos + 1) % BLOCKS; count = std::min(count + 1, BLOCKS); acc = 0; n = 0;
        auto mean = [&](float gate) { double t = 0; int k = 0; for (int i = 0; i < count; i++) if (toLufs(p[i]) > gate) { t += p[i]; k++; } return k ? toLufs(t / k) : -120.f; };
        float ungated = mean(-70); lufs = mean(std::max(-70.f, ungated - 10));
        return true;
    }
};
struct AutoGain {
    static constexpr float TARGET = -16, MAX = 12;
    Loudness meter; float db = 0, lin = 1;
    void run(float s[2], float boostDB) {
        // Hold during silence, so a pause in a film does not pump the noise floor up.
        if (meter.run(s) && meter.count >= 4 && meter.block > -60) {
            float want = std::clamp(TARGET - meter.lufs, 0.f, std::min(MAX, boostDB));
            db += std::clamp(want - db, -2.0f, 0.4f);  // per 100 ms: up 4 dB/s, down 20 dB/s
            target = db2lin(db);
        }
        lin += 0.001f * (target - lin); s[0] *= lin; s[1] *= lin;
    }
    float target = 1;
};

// 3. Low cut: removes bass the speaker cannot play (24 dB per octave).
struct LowCut {
    Biquad b[2];
    void set(double sr, float hz) { for (auto& x : b) x.set(Biquad::HP, sr, hz, M_SQRT1_2); }
    void run(float s[2]) { for (int ch = 0; ch < 2; ch++) s[ch] = float(b[1].run(b[0].run(s[ch], ch), ch)); }
};

// 4. Bass illusion: replaces removed bass with its 2nd and 3rd harmonics; the ear fills in the missing note.
struct BassIllusion {
    Biquad lo[2], keepHi[2], keepLo; double env = 0, att = 0, rel = 0; float amount = 0.5f;
    void set(double sr, float cutHz) {
        for (auto& x : lo) x.set(Biquad::LP, sr, cutHz, M_SQRT1_2);
        for (auto& x : keepHi) x.set(Biquad::HP, sr, cutHz * 0.8, M_SQRT1_2);
        keepLo.set(Biquad::LP, sr, cutHz * 3.5, M_SQRT1_2);
        att = onePole(3, sr); rel = onePole(60, sr);
    }
    float run(const float s[2]) {  // feed the signal from BEFORE the low cut; add the result after it
        double x = lo[1].run(lo[0].run(0.5 * (s[0] + s[1]), 0), 0), a = std::fabs(x);
        env += (a > env ? att : rel) * (a - env);
        double u = env > 1e-6 ? std::clamp(x / env, -1., 1.) : 0;
        double h = env * (0.6 * (2 * u * u - 1) + 0.4 * (4 * u * u * u - 3 * u));
        return amount * float(keepLo.run(keepHi[1].run(keepHi[0].run(h, 0), 0), 0));
    }
};

// 5. Speaker Fit EQ.
struct FitEQ {
    Biquad b[8]; int n = 0;
    void run(float s[2]) { for (int ch = 0; ch < 2; ch++) for (int i = 0; i < n; i++) s[ch] = float(b[i].run(s[ch], ch)); }
};

// 6. Four-band compressor. Thresholds follow the boost, so it only holds back what the boost would push over the top.
struct FourBand {
    struct Split {  // Linkwitz-Riley: low + high sums to an allpass
        Biquad l[2], h[2];
        void set(double sr, double f) { for (int i = 0; i < 2; i++) { l[i].set(Biquad::LP, sr, f, M_SQRT1_2); h[i].set(Biquad::HP, sr, f, M_SQRT1_2); } }
        void run(double x, int ch, double& lo, double& hi) { lo = l[1].run(l[0].run(x, ch), ch); hi = h[1].run(h[0].run(x, ch), ch); }
    } x1, x2, x3;
    Biquad ap1, ap3; double env[4] = {}, att[4], rel[4]; float trim[4] = {1, 1, 1, 1};
    static constexpr float below[4] = {12, 12, 14, 16}, slope[4] = {2 / 3.f, 0.75f, 0.75f, 2 / 3.f};
    static constexpr float speakerTilt[4] = {-2, 0, 1.5f, 0};  // dB; measured +0.2 to +0.8 dB louder in the room on all three clips
    void set(double sr) {
        x1.set(sr, 300); x2.set(sr, 1200); x3.set(sr, 4500);
        ap1.set(Biquad::AP, sr, 300, M_SQRT1_2); ap3.set(Biquad::AP, sr, 4500, M_SQRT1_2);
        const double a[4] = {15, 8, 4, 2}, r[4] = {150, 100, 80, 60};
        for (int i = 0; i < 4; i++) { att[i] = onePole(a[i], sr); rel[i] = onePole(r[i], sr); }
    }
    void run(float s[2], float boostDB) {
        double b[4][2], lo, hi;
        for (int ch = 0; ch < 2; ch++) {
            x2.run(s[ch], ch, lo, hi);
            x1.run(ap3.run(lo, ch), ch, b[0][ch], b[1][ch]);
            x3.run(ap1.run(hi, ch), ch, b[2][ch], b[3][ch]);
        }
        double o[2] = {}; const float strength = std::min(1.f, boostDB / 6);
        for (int j = 0; j < 4; j++) {
            double p = std::max(std::fabs(b[j][0]), std::fabs(b[j][1]));
            env[j] += (p > env[j] ? att[j] : rel[j]) * (p - env[j]);
            float over = lin2db(float(env[j])) + boostDB + below[j];
            double g = over > 0 ? db2lin(-over * slope[j] * strength) : 1; g *= trim[j];
            o[0] += b[j][0] * g; o[1] += b[j][1] * g;
        }
        s[0] = float(o[0]); s[1] = float(o[1]);
    }
};

// Interpolation filter, P points per sample, shared by the clipper and the true-peak detector. Group delay: D samples.
template <int P, int D> struct Interp {
    static constexpr int H = 2 * D + 1, C = D * P, T = 2 * C + 1; float h[P][H] = {}; float x[2][2 * H] = {}; int pos = 0;
    Interp() {
        auto I0 = [](double v) { double s = 1, t = 1; for (int k = 1; k < 30; k++) { t *= (v / (2 * k)) * (v / (2 * k)); s += t; } return s; };
        for (int i = 0; i < T; i++) {
            double m = i - C, a = M_PI * m / P, sinc = m == 0 ? 1 : sin(a) / a, r = m / (C + 0.5);
            h[i % P][i / P] = float(sinc * I0(7 * sqrt(1 - r * r)) / I0(7));
        }
    }
    void push(float l, float r) { pos = (pos + H - 1) % H; x[0][pos] = x[0][pos + H] = l; x[1][pos] = x[1][pos + H] = r; }
    static float dot(const float* a, const float* b, int n) {
        #pragma clang fp reassociate(on)
        float s = 0; for (int k = 0; k < n; k++) s += a[k] * b[k]; return s;
    }
    float phase(int ch, int p) const { return dot(h[p], &x[ch][pos], H); }
};

// 7. Soft clipper at 4x rate: rounds short peaks; the high rate keeps its harmonics from folding back as harsh tones.
struct SoftClip {
    static constexpr int DELAY = 24;
    using Up = Interp<4, 12>; Up up; float hist[2][4][2 * Up::H] = {}; int pos = 0; bool enabled = true;
        float knee = db2lin(-1), top = db2lin(4);  // chosen with the compressor thresholds: harder settings gained 1-2 LU for 5-17% distortion
    float shape(float v) const { float a = std::fabs(v); return a <= knee ? v : std::copysign(knee + (top - knee) * std::tanh((a - knee) / (top - knee)), v); }
    void run(float s[2]) {
        constexpr int H = Up::H; up.push(s[0], s[1]); pos = (pos + H - 1) % H;
        for (int ch = 0; ch < 2; ch++) {
            for (int p = 0; p < 4; p++) { float v = up.phase(ch, p); if (enabled) v = shape(v); hist[ch][p][pos] = hist[ch][p][pos + H] = v; }
            // Decimate with the same filter; tap i of the 4x stream is phase (4 - i % 4) % 4.
            float y = Up::dot(up.h[0], &hist[ch][0][pos], H);
            for (int p = 1; p < 4; p++) y += Up::dot(up.h[p], &hist[ch][4 - p][pos + 1], H - 1);
            s[ch] = y / 4;
        }
    }
};

// 8. Look-ahead true-peak limiter, -1 dBTP. The ceiling sits 0.6 dB lower because detection reads up to 0.5 dB low
// on full-scale noise near the top of the band.
// Minimum-hold then moving average: gain is fully down before a peak arrives.
struct Limiter {
    static constexpr int DET = 24;
    int N = 1, hpos = 0, dpos = 0; long t = 0; int head = 0, tail = 0; float ceil = db2lin(-1.65f), rel = 1; double relCoef = 0, sum = 0;
    Interp<8, DET> det; std::vector<float> need, hold, dl, dr; std::vector<long> at;  // need/at: sliding-window minimum queue
    int delay() const { return N + DET; }
    void set(double sr) {
        N = std::max(8, int(sr * 0.004)); relCoef = onePole(60, sr);
        need.assign(N + 3, 1); at.assign(N + 3, 0); head = tail = 0; hold.assign(N, 1); dl.assign(delay(), 0); dr.assign(delay(), 0); sum = N;
    }
    void run(float s[2]) {
        det.push(s[0], s[1]); float p = 0; const int Q = N + 3;
        for (int ch = 0; ch < 2; ch++) {
            p = std::max(p, std::fabs(det.x[ch][det.pos + DET]));  // the sample itself
            for (int i = 0; i < 8; i++) p = std::max(p, std::fabs(det.phase(ch, i)));
        }
        const float want = p > ceil ? ceil / p : 1;
        while (tail != head && need[(tail + Q - 1) % Q] >= want) tail = (tail + Q - 1) % Q;
        need[tail] = want; at[tail] = t; tail = (tail + 1) % Q;
        if (at[head] <= t - (N + 2)) head = (head + 1) % Q;
        t++; const float m = need[head];
        rel = std::min(m, float(rel + relCoef * (m - rel)));
        sum += rel - hold[hpos]; hold[hpos] = rel; hpos = (hpos + 1) % N;
        float g = float(sum / N), l = dl[dpos], r = dr[dpos];
        dl[dpos] = s[0]; dr[dpos] = s[1]; dpos = (dpos + 1) % delay();
        s[0] = std::clamp(l * g, -ceil, ceil); s[1] = std::clamp(r * g, -ceil, ceil);
    }
};
