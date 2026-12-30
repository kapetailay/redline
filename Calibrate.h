// Speaker Fit: works out how the speaker responds from a recorded sweep. Offline maths, tested in test.cpp.
#pragma once
#include <algorithm>
#include <cmath>
#include <complex>
#include <vector>

namespace cal {
using C = std::complex<double>;
constexpr int BANDS = 23; constexpr double F1 = 60, F2 = 18000;
inline double bandHz(int b) { return 1000 * std::pow(2., (b - 10) / 3.); }  // third octaves, 100 Hz to 16 kHz

inline void fft(std::vector<C>& a, bool inverse) {
    const size_t n = a.size();
    for (size_t i = 1, j = 0; i < n; i++) { size_t bit = n >> 1; for (; j & bit; bit >>= 1) j ^= bit; j ^= bit; if (i < j) std::swap(a[i], a[j]); }
    for (size_t len = 2; len <= n; len <<= 1) {
        const double w = (inverse ? 2 : -2) * M_PI / double(len); std::vector<C> t(len / 2); for (size_t k = 0; k < len / 2; k++) t[k] = std::polar(1., w * double(k));
        for (size_t i = 0; i < n; i += len) for (size_t k = 0; k < len / 2; k++) { C u = a[i + k], v = a[i + k + len / 2] * t[k]; a[i + k] = u + v; a[i + k + len / 2] = u - v; }
    }
    if (inverse) for (auto& x : a) x /= double(n);
}
inline void sweep(float* out, int n, double sr) {
    const double T = n / sr, f2 = std::min(F2, 0.45 * sr), L = std::log(f2 / F1);
    for (int i = 0; i < n; i++) {
        double t = i / sr, fade = std::min({1., t / 0.05, (T - t) / 0.02});
        out[i] = float(fade * std::sin(2 * M_PI * F1 * T / L * (std::exp(t / T * L) - 1)));
    }
}
// Response per band in dB, and how far it stands above room noise. Echoes after 80 ms are cut away.
inline bool analyze(const float* rec, int n, const float* swp, int m, double sr, float* db, float* snr) {
    size_t N = 1; while (N < size_t(n + m)) N <<= 1;
    std::vector<C> x(N), y(N); for (int i = 0; i < m; i++) x[i] = swp[i]; for (int i = 0; i < n; i++) y[i] = rec[i];
    fft(x, false); fft(y, false); double top = 0; for (auto& v : x) top = std::max(top, std::norm(v));
    for (size_t i = 0; i < N; i++) y[i] = y[i] * std::conj(x[i]) / (std::norm(x[i]) + 1e-6 * top);
    fft(y, true);
    size_t peak = 0; for (size_t i = 0; i < size_t(n); i++) if (std::abs(y[i].real()) > std::abs(y[peak].real())) peak = i;
    const size_t pre = size_t(sr * 0.005), len = size_t(sr * 0.085), back = size_t(sr * 0.2); if (y[peak] == C()) return false;
    auto spectrum = [&](size_t from) { size_t F = 1; while (F < 4 * len) F <<= 1; std::vector<C> s(F); for (size_t i = 0; i < len; i++) s[i] = y[(from + i) % N].real() * std::min(1., double(len - i) / (0.2 * double(len))); fft(s, false); return s; };
    auto good = spectrum(peak + N - pre), noise = spectrum(peak + N - back);
    for (int b = 0; b < BANDS; b++) {
        size_t lo = size_t(bandHz(b) / 1.122 * double(good.size()) / sr), hi = std::max(lo + 1, size_t(bandHz(b) * 1.122 * double(good.size()) / sr)); double g = 0, q = 0;
        for (size_t i = lo; i < hi && i < good.size() / 2; i++) { g += std::norm(good[i]); q += std::norm(noise[i]); }
        db[b] = float(10 * std::log10(g / double(hi - lo) + 1e-20)); snr[b] = float(10 * std::log10((g + 1e-20) / (q + 1e-20)));
    }
    return true;
}
// Turns a response into the engine's tuning: where the speaker gives up on bass, and where it turns power into
// loudness best. Deliberately gentle, because one microphone position also hears the desk and the room.
inline void derive(const float* db, float* lowCut, float* hz) {
    std::vector<float> mid(db + 5, db + 16); std::nth_element(mid.begin(), mid.begin() + 5, mid.end());  // 315 Hz to 3.15 kHz
    int b = 7; while (b > 0 && db[b - 1] > mid[5] - 8) b--;
    *lowCut = float(std::clamp(bandHz(b), 100., 300.));
    auto A = [](double f) { double g = f * f; return 20 * std::log10(12194. * 12194 * g * g / ((g + 424.4) * std::sqrt((g + 11599.3) * (g + 544496.4)) * (g + 148693636.)) / 0.79434); };
    int best = 8; double top = -1e9; for (int i = 8; i <= 15; i++) { double v = (db[i - 1] + db[i] + db[i + 1]) / 3 + A(bandHz(i)); if (v > top) { top = v; best = i; } }
    *hz = float(bandHz(best));
}
}
