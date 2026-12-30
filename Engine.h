#pragma once
#include <CoreAudio/CoreAudio.h>
#ifdef __cplusplus
extern "C" {
#endif
CF_ASSUME_NONNULL_BEGIN
// PASS: original. SIMPLE: gain and limiter, for comparison. FULL: engine without speaker stages (headphones, external
// speakers). SPEAKER: all eight stages. MUTE: silence.
enum { RL_PASS = 0, RL_SIMPLE = 1, RL_FULL = 2, RL_SPEAKER = 3, RL_MUTE = 4 };
typedef struct Redline Redline;
Redline* rl_create(double sampleRate);
void rl_destroy(Redline*);
void rl_set(Redline*, int mode, float boostDB);  // any thread
// Before audio starts only:
void rl_set_fit(Redline*, float lowCutHz, const float* hz, const float* db, const float* q, int count);
void rl_set_trim(Redline*, float db);
// Tone shape: level change per compressor band (fades in over the first 6 dB of boost), and of the finished signal, in dB. Any time.
void rl_set_shape(Redline*, const float* bands4, float output);
void rl_set_autogain(Redline*, float db);  // continue from an earlier engine; before audio starts only
int rl_latency(Redline*);  // samples, engine only
void rl_process(Redline*, const float* inLR, float* outLR, int frames);
// Up to RL_SOURCES captured streams, each with its own engine, mixed and limited together.
// Source 0 is "everything else"; the rest are apps with their own level.
enum { RL_SOURCES = 9 };
typedef struct Mixer Mixer;
Mixer* rl_mixer_create(double sampleRate, int sources);
void rl_mixer_destroy(Mixer*);  // also destroys its engines
Redline* rl_mixer_engine(Mixer*, int source);
// Offset against the main boost: below zero turns the app down, above zero boosts it further. Any thread.
void rl_mixer_set(Mixer*, int source, int mode, float boostDB, float offsetDB);
typedef struct {
    unsigned long long callbacks, frames, nonzeroFrames, badLayout, dropouts;
    float inPeak, outPeak;       // since last read
    float lufsIn, autoGainDB, pathDelayMs;  // delay: capture to speaker plus engine
    float lufsOut;               // mixer only: loudness of the finished mix; lufsIn is the original mix
    float lufsNow;               // mixer only: loudness of the last 100 ms
} RLStats;
RLStats rl_stats(Redline*);              // levels and frames of one source
RLStats rl_mixer_stats(Mixer*);          // callbacks, bad layouts, dropouts, delay, output peak, loudness
// Test hooks: process normally but send silence to the device; pretend the tap delivers zeros.
void rl_test_hooks(Mixer*, bool silentOutput, bool zeroInput);
OSStatus rl_ioproc(AudioObjectID, const AudioTimeStamp*, const AudioBufferList*, const AudioTimeStamp*, AudioBufferList*, const AudioTimeStamp*, void* _Nullable mixer);

// Speaker Fit. Responses are 23 third-octave bands, 100 Hz to 16 kHz.
enum { CAL_BANDS = 23 };
void cal_sweep(float* out, int frames, double sampleRate);
bool cal_analyze(const float* recording, int frames, const float* sweep, int sweepFrames, double sampleRate, float* db, float* snr);
void cal_derive(const float* db, float* lowCutHz, float* boostHz);

typedef struct MicRec MicRec;
MicRec* mic_create(int capacityFrames);
void mic_arm(MicRec*);
int mic_stop(MicRec*, const float* _Nullable * _Nonnull samples);  // returns frame count, channel 0
OSStatus mic_ioproc(AudioObjectID, const AudioTimeStamp*, const AudioBufferList*, const AudioTimeStamp*, AudioBufferList*, const AudioTimeStamp*, void* _Nullable micrec);

// Plays a mono signal once on every channel.
typedef struct SweepPlayer SweepPlayer;
SweepPlayer* sweep_create(const float* samples, int frames, float gain);
void sweep_destroy(SweepPlayer*);
OSStatus sweep_ioproc(AudioObjectID, const AudioTimeStamp*, const AudioBufferList*, const AudioTimeStamp*, AudioBufferList*, const AudioTimeStamp*, void* _Nullable player);
CF_ASSUME_NONNULL_END
#ifdef __cplusplus
}
#endif
