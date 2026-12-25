#ifndef temperplayer_h
#define temperplayer_h

#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <stdint.h>

#pragma clang assume_nonnull begin

// MARK: Stream
//
// Stereo audio on its way to the device. Samples are addressed by an index that
// only grows. Unless noted, functions belong to one engine thread at a time.

typedef struct tp_stream tp_stream;

tp_stream *_Nullable tp_stream_create(double sample_rate);
/// The device must have stopped calling back.
void tp_stream_destroy(tp_stream *s);

/// Samples before a starting point that should be appended with it, if they exist.
int32_t tp_stream_preroll(const tp_stream *s);
/// Starts over with different audio. The old audio plays on until `pump` has
/// enough of the new.
void tp_stream_cue(tp_stream *s, int32_t preroll);
int32_t tp_stream_room(const tp_stream *s);
/// Returns how many samples were taken.
int32_t tp_stream_append(tp_stream *s, const float *left, const float *right, int32_t count);
/// Nothing more will be appended.
void tp_stream_end_input(tp_stream *s);
/// Forgets samples from `count` after the cue onward, so something else can
/// follow. False if it is too late.
bool tp_stream_truncate(tp_stream *s, int64_t count);
/// Samples appended since the cue, not counting the preroll.
int64_t tp_stream_appended(const tp_stream *s);
/// Index of the cue's first sample. False while the cue is not in place yet.
bool tp_stream_origin(const tp_stream *s, int64_t *origin);
/// Renders up to `ahead` samples before the reader. True if it needs more input.
bool tp_stream_pump(tp_stream *s, int32_t ahead);
void tp_stream_set_cents(tp_stream *s, double cents);
void tp_stream_set_playing(tp_stream *s, bool playing);
/// Call after the device has stopped.
void tp_stream_detach(tp_stream *s);

// Any thread.
void tp_stream_set_volume(tp_stream *s, float gain);
void tp_stream_set_mono(tp_stream *s, bool mono);
int64_t tp_stream_read_index(const tp_stream *s);
bool tp_stream_finished(const tp_stream *s);
bool tp_stream_idle(const tp_stream *s);
uint32_t tp_stream_callbacks(const tp_stream *s);
uint32_t tp_stream_underruns(const tp_stream *s);
/// Lowest limiter gain since the last call.
float tp_stream_take_lowest_gain(tp_stream *s);
/// Index leaving the device at a host time in seconds.
double tp_stream_position_at(const tp_stream *s, double seconds);

/// Render callback for an output unit with two deinterleaved float channels.
/// The context is the stream.
OSStatus tp_stream_render(void *context, AudioUnitRenderActionFlags *flags,
                          const AudioTimeStamp *time, UInt32 bus, UInt32 frames,
                          AudioBufferList *_Nullable buffers);

// MARK: Meters
//
// Not thread safe. The stream they read may keep playing.

#define TP_BANDS 3
#define TP_HISTORY 2048
#define TP_SPECTROGRAM_ROWS 512
#define TP_LOW_HZ 20.0
#define TP_HIGH_HZ 20000.0

typedef struct tp_meters tp_meters;

typedef struct {
    float lowest, highest;
    /// Bass, middle, treble as root mean square.
    float band[TP_BANDS];
} tp_column;

typedef struct {
    /// LUFS, minus infinity for silence.
    float momentary, short_term, integrated, max_momentary, max_short_term;
    /// LU.
    float range;
    /// dBTP since the track began.
    float true_peak[2];
    /// dBFS.
    float peak[2], rms[2];
    /// Bass, middle, treble, all.
    float correlation[TP_BANDS + 1];
} tp_levels;

typedef struct {
    int32_t window;
    float tilt;
    float fall;
} tp_spectrum_options;

typedef struct {
    float hz, db;
} tp_tone;

tp_meters *_Nullable tp_meters_create(double sample_rate);
void tp_meters_destroy(tp_meters *m);
/// Continues another meter's loudness measurement of the same track.
void tp_meters_inherit(tp_meters *m, const tp_meters *other);
/// Processes audio up to `position`. The track being heard began at `program`.
void tp_meters_advance(tp_meters *m, const tp_stream *s, int64_t position, int64_t program);
void tp_meters_levels(tp_meters *m, float elapsed, tp_levels *out);

/// The scrolling waveform and spectrogram share these columns, about 5 ms each.
int32_t tp_meters_column_len(const tp_meters *m);
int64_t tp_meters_newest_column(const tp_meters *m);
void tp_meters_column(const tp_meters *m, int64_t index, tp_column *out);

/// A negative `elapsed` forgets earlier curves.
bool tp_meters_spectrum(tp_meters *m, const tp_stream *s, int64_t position,
                        const tp_spectrum_options *options, float elapsed,
                        float *curve, float *held, int32_t width, tp_tone *loudest);
/// Returns the newest complete column.
int64_t tp_meters_spectrogram(tp_meters *m, const tp_stream *s, int64_t position, bool classic);
/// Writes TP_SPECTROGRAM_ROWS half floats in dBFS, lowest pitch first.
void tp_meters_spectrogram_column(tp_meters *m, int64_t index, uint16_t *out);
/// Returns the seconds drawn. `hz` is 0 when no pitch is being followed.
double tp_meters_scope(tp_meters *m, const tp_stream *s, int64_t position,
                       float *out, int32_t count, double *hz);
/// Writes `count` samples of left and right for each band, oldest first.
void tp_meters_stereo(const tp_meters *m, float *out, int32_t count);

// MARK: File scan

typedef struct tp_scan tp_scan;

typedef struct {
    double integrated, range, true_peak, sample_peak, dynamics, correlation, dc_offset;
} tp_report;

tp_scan *_Nullable tp_scan_create(double sample_rate, int64_t total, int32_t columns);
void tp_scan_destroy(tp_scan *scan);
void tp_scan_push(tp_scan *scan, const float *left, const float *right, int32_t count);
void tp_scan_report(const tp_scan *scan, tp_report *out);
void tp_scan_column(const tp_scan *scan, int32_t index, tp_column *out);

#pragma clang assume_nonnull end

#endif
