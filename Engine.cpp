#include "Engine.h"
#include "Stages.h"
#include "Calibrate.h"
#include <CoreAudio/HostTime.h>
#include <atomic>
#include <cstring>

struct Redline {
    double sr;
    std::atomic<int> mode{RL_PASS}; std::atomic<float> boost{0};
    std::atomic<float> shape[4] = {}, trimOut{0};
    LevelMatch trim; AutoGain ag; LowCut low; BassIllusion bass; FitEQ eq; FourBand bands; SoftClip clip; Limiter lim;
    int active = RL_PASS; float boostNow = 0, makeup = 1, wet = 0, level = 0, post = 1; int control = 0, hold = 0;  // level starts at 0: fade in
    std::vector<float> dry; int dpos = 0;
    std::atomic<unsigned long long> frames{0}, nonzero{0};
    std::atomic<float> inPeak{0}, outPeak{0}, lufs{-120}, autoDB{0};
};

Redline* rl_create(double sr) {
    auto* e = new Redline; e->sr = sr;
    e->ag.meter.set(sr); e->low.set(sr, 130); e->bass.set(sr, 130); e->bands.set(sr); e->lim.set(sr);
    e->dry.assign(2 * rl_latency(e), 0);
    return e;
}
void rl_destroy(Redline* e) { delete e; }
void rl_set(Redline* e, int m, float b) { e->boost = std::isfinite(b) ? std::clamp(b, 0.f, 30.f) : 0; e->mode = m; }
void rl_set_fit(Redline* e, float lc, const float* f, const float* d, const float* q, int n) {
    e->low.set(e->sr, lc); e->bass.set(e->sr, lc); e->eq.n = std::clamp(n, 0, 8);
    for (int i = 0; i < e->eq.n; i++) e->eq.b[i].set(Biquad::PEAK, e->sr, f[i], q[i], d[i]);
}
void rl_set_trim(Redline* e, float db) { e->trim.gain = db2lin(db); }
void rl_set_autogain(Redline* e, float db) { e->ag.db = std::clamp(db, 0.f, AutoGain::MAX); e->ag.target = e->ag.lin = db2lin(e->ag.db); }
int rl_latency(Redline* e) { return SoftClip::DELAY + e->lim.delay(); }
void rl_set_shape(Redline* e, const float* b, float o) { for (int i = 0; i < 4; i++) e->shape[i] = b[i]; e->trimOut = o; }

void rl_process(Redline* e, const float* in, float* out, int n) {
    const int wanted = e->mode; const float postTo = db2lin(e->trimOut);
    // At zero boost the engine steps aside completely.
    const float boost = e->boost, k = float(onePole(10, e->sr)), step = float(100 / e->sr);
    float ip = 0, op = 0; unsigned long long nz = 0;
    for (int i = 0; i < n; i++) {
        // Changing mode: fade out, switch, wait for the old sound to leave the delay lines, fade in.
        if (e->active != wanted && e->level <= 0) { e->active = wanted; e->hold = rl_latency(e) + int(e->sr / 100); e->wet = wanted == RL_PASS || boost <= 0 ? 0 : 1; }
        const int mode = e->active; const bool engine = mode == RL_FULL || mode == RL_SPEAKER;
        const float wetTo = mode == RL_PASS || boost <= 0 ? 0 : 1, levelTo = mode == RL_MUTE || mode != wanted || e->hold > 0 ? 0 : 1;
        if (e->hold > 0) e->hold--;
        float s[2] = {in[2 * i], in[2 * i + 1]};
        for (float& v : s) v = !std::isfinite(v) ? 0 : std::clamp(v, -8.f, 8.f);
        ip = std::max(ip, std::max(std::fabs(s[0]), std::fabs(s[1]))); nz += s[0] != 0 || s[1] != 0;
        float d[2] = {e->dry[2 * e->dpos], e->dry[2 * e->dpos + 1]};
        e->dry[2 * e->dpos] = s[0]; e->dry[2 * e->dpos + 1] = s[1]; e->dpos = (e->dpos + 1) % int(e->dry.size() / 2);
        if (e->control++ % 16 == 0) { e->boostNow += 16 * k * (boost - e->boostNow); e->makeup = db2lin(e->boostNow);
            const float tilt = mode == RL_SPEAKER ? std::min(1.f, e->boostNow / 6) : 0;
            for (int j = 0; j < 4; j++) e->bands.trim[j] = db2lin(std::min(1.f, e->boostNow / 6) * e->shape[j] + tilt * FourBand::speakerTilt[j]); }

        e->trim.run(s);
        if (engine) {
            e->ag.run(s, e->boostNow);
            if (mode == RL_SPEAKER) {
                float h = e->bass.run(s); e->low.run(s); s[0] += h; s[1] += h;
                e->eq.run(s);
            }
            e->bands.run(s, e->boostNow);
        }
        s[0] *= e->makeup; s[1] *= e->makeup;
        e->clip.enabled = engine; e->clip.run(s);
        e->lim.run(s);

        e->post += k * (postTo - e->post); e->wet += k * (wetTo - e->wet); e->level += std::clamp(levelTo - e->level, -step, step);
        if (std::fabs(wetTo - e->wet) < 1e-4f) e->wet = wetTo;
        for (int ch = 0; ch < 2; ch++) { float v = e->level * (d[ch] + e->wet * (s[ch] * e->post - d[ch])); out[2 * i + ch] = v; op = std::max(op, std::fabs(v)); }
    }
    e->nonzero += nz; e->frames += n;
    e->lufs = e->ag.meter.lufs; e->autoDB = e->ag.db;
    if (ip > e->inPeak) e->inPeak = ip;
    if (op > e->outPeak) e->outPeak = op;
}
RLStats rl_stats(Redline* e) { return {0, e->frames, e->nonzero, 0, 0, e->inPeak.exchange(0), e->outPeak.exchange(0), e->lufs, e->autoDB, 0, -120, -120}; }

struct Mixer {
    double sr; int n; Redline* e[RL_SOURCES] = {}; std::atomic<float> level[RL_SOURCES] = {}; float now[RL_SOURCES] = {};
    Limiter lim; Loudness heardIn, heardOut; std::atomic<float> lufsIn{-120}, lufsOut{-120}, lufsNow{-120};  // the whole mix, before and after
    std::atomic<bool> silent{false}, zero{false};
    std::atomic<unsigned long long> callbacks{0}, bad{0}, drops{0}; std::atomic<float> outPeak{0}, delayMs{0}; double nextTime = -1;
};
Mixer* rl_mixer_create(double sr, int n) {
    auto* m = new Mixer; m->sr = sr; m->n = std::clamp(n, 1, int(RL_SOURCES)); m->lim.set(sr); m->heardIn.set(sr); m->heardOut.set(sr);
    for (int i = 0; i < m->n; i++) { m->e[i] = rl_create(sr); m->level[i] = 1; m->now[i] = 1; }
    return m;
}
void rl_mixer_destroy(Mixer* m) { for (auto* e : m->e) delete e; delete m; }
Redline* rl_mixer_engine(Mixer* m, int i) { return m->e[std::clamp(i, 0, m->n - 1)]; }
void rl_mixer_set(Mixer* m, int i, int mode, float boost, float offset) {
    if (i < 0 || i >= m->n || !std::isfinite(offset)) return;
    // An app can be boosted while everything else stays original.
    const bool own = mode == RL_PASS ? false : offset > 0; rl_set(m->e[i], mode, own ? boost + offset : boost);
    m->level[i] = db2lin(std::min(offset, 0.f));
}
void rl_test_hooks(Mixer* m, bool s, bool z) { m->silent = s; m->zero = z; }
RLStats rl_mixer_stats(Mixer* m) { return {m->callbacks, 0, 0, m->bad, m->drops, 0, m->outPeak.exchange(0), m->lufsIn, 0, m->delayMs, m->lufsOut, m->lufsNow}; }

OSStatus rl_ioproc(AudioObjectID, const AudioTimeStamp*, const AudioBufferList* in, const AudioTimeStamp* inT, AudioBufferList* out, const AudioTimeStamp* outT, void* p) {
    auto* m = static_cast<Mixer*>(p); m->callbacks++;
    for (UInt32 i = 0; i < out->mNumberBuffers; i++) if (out->mBuffers[i].mData) memset(out->mBuffers[i].mData, 0, out->mBuffers[i].mDataByteSize);
    // The taps are the last input streams, in source order, always stereo. Output may be mono (Bluetooth calls),
    // multichannel or split.
    const int n = m->n; float* dst[2] = {}; int step[2] = {}, found = 0; UInt32 frames = UINT32_MAX;
    for (UInt32 i = 0; i < out->mNumberBuffers && found < 2; i++) {
        AudioBuffer& o = out->mBuffers[i]; if (!o.mData || !o.mNumberChannels) continue;
        for (UInt32 c = 0; c < o.mNumberChannels && found < 2; c++, found++) { dst[found] = (float*)o.mData + c; step[found] = o.mNumberChannels; }
        frames = std::min(frames, UInt32(o.mDataByteSize / 4 / o.mNumberChannels));
    }
    bool ok = found && in->mNumberBuffers >= UInt32(n); const AudioBuffer* src = ok ? &in->mBuffers[in->mNumberBuffers - n] : nullptr;
    for (int i = 0; ok && i < n; i++) { ok = src[i].mData && src[i].mNumberChannels == 2; frames = std::min(frames, src[i].mDataByteSize / 8); }
    if (!ok) { m->bad++; return 0; }
    if (inT && outT && (inT->mFlags & outT->mFlags & kAudioTimeStampHostTimeValid) && outT->mHostTime > inT->mHostTime)
        m->delayMs = float(AudioConvertHostTimeToNanos(outT->mHostTime - inT->mHostTime) / 1e6 + 1000. * (rl_latency(m->e[0]) + (n > 1 ? m->lim.delay() : 0)) / m->sr);
    // Output time must advance by exactly one buffer per call; a jump means the speaker ran dry.
    if (outT && outT->mFlags & kAudioTimeStampSampleTimeValid) {
        if (m->nextTime >= 0 && std::fabs(outT->mSampleTime - m->nextTime) > 1) m->drops++;
        m->nextTime = outT->mSampleTime + frames;
    }
    const bool silent = m->silent, zero = m->zero; const float k = float(onePole(10, m->sr)); static const float none[2 * 256] = {};
    float tmp[2 * 256], mix[2 * 256], raw[2 * 256], peak = 0;
    for (UInt32 at = 0; at < frames; at += 256) {
        const int f = int(std::min<UInt32>(256, frames - at)); memset(mix, 0, sizeof mix); memset(raw, 0, sizeof raw);
        for (int s = 0; s < n; s++) {
            const float* from = zero ? none : (const float*)src[s].mData + 2 * at; for (int i = 0; i < 2 * f; i++) raw[i] += from[i];
            rl_process(m->e[s], from, tmp, f); const float to = m->level[s];
            for (int i = 0; i < f; i++) { m->now[s] += k * (to - m->now[s]); mix[2 * i] += tmp[2 * i] * m->now[s]; mix[2 * i + 1] += tmp[2 * i + 1] * m->now[s]; }
        }
        for (int i = 0; i < f; i++) { if (n > 1) m->lim.run(&mix[2 * i]); peak = std::max(peak, std::max(std::fabs(mix[2 * i]), std::fabs(mix[2 * i + 1]))); m->heardIn.run(&raw[2 * i]); m->heardOut.run(&mix[2 * i]); }
        if (silent) continue;
        for (int i = 0; i < f; i++) {
            if (found == 1) dst[0][(at + i) * step[0]] = 0.5f * (mix[2 * i] + mix[2 * i + 1]);
            else for (int c = 0; c < 2; c++) dst[c][(at + i) * step[c]] = mix[2 * i + c];
        }
    }
    if (peak > m->outPeak) m->outPeak = peak;
    m->lufsIn = m->heardIn.lufs; m->lufsOut = m->heardOut.lufs; m->lufsNow = m->heardOut.block;
    return 0;
}

static_assert(int(CAL_BANDS) == cal::BANDS);
void cal_sweep(float* o, int n, double sr) { cal::sweep(o, n, sr); }
bool cal_analyze(const float* r, int n, const float* s, int m, double sr, float* db, float* snr) { return cal::analyze(r, n, s, m, sr, db, snr); }
void cal_derive(const float* db, float* lc, float* hz) { cal::derive(db, lc, hz); }

struct MicRec { std::vector<float> buf; std::atomic<int> n{0}; std::atomic<bool> on{false}; };
MicRec* mic_create(int cap) { auto* m = new MicRec; m->buf.resize(cap); return m; }
void mic_arm(MicRec* m) { m->n = 0; m->on = true; }
int mic_stop(MicRec* m, const float** s) { m->on = false; *s = m->buf.data(); return m->n; }
OSStatus mic_ioproc(AudioObjectID, const AudioTimeStamp*, const AudioBufferList* in, const AudioTimeStamp*, AudioBufferList*, const AudioTimeStamp*, void* p) {
    auto* m = static_cast<MicRec*>(p);
    if (!m->on || !in->mNumberBuffers || !in->mBuffers[0].mData) return 0;
    const AudioBuffer& b = in->mBuffers[0]; int ch = b.mNumberChannels, f = int(b.mDataByteSize / 4 / ch), n = m->n;
    const float* d = (const float*)b.mData;
    for (int i = 0; i < f && n < (int)m->buf.size(); i++) m->buf[n++] = d[i * ch];
    m->n = n; return 0;
}

struct SweepPlayer { std::vector<float> s; size_t at = 0; };
SweepPlayer* sweep_create(const float* s, int n, float g) { auto* p = new SweepPlayer; p->s.assign(s, s + n); for (float& v : p->s) v *= g; return p; }
void sweep_destroy(SweepPlayer* p) { delete p; }
OSStatus sweep_ioproc(AudioObjectID, const AudioTimeStamp*, const AudioBufferList*, const AudioTimeStamp*, AudioBufferList* out, const AudioTimeStamp*, void* c) {
    auto* p = static_cast<SweepPlayer*>(c); size_t used = 0;
    for (UInt32 b = 0; b < out->mNumberBuffers; b++) {
        AudioBuffer& o = out->mBuffers[b]; if (!o.mData || !o.mNumberChannels) continue;
        const size_t f = o.mDataByteSize / 4 / o.mNumberChannels; used = std::max(used, f);
        for (size_t i = 0; i < f; i++) for (UInt32 ch = 0; ch < o.mNumberChannels; ch++) ((float*)o.mData)[i * o.mNumberChannels + ch] = p->at + i < p->s.size() ? p->s[p->at + i] : 0;
    }
    p->at += used; return 0;
}
