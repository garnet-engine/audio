// The native playback callback consumes stereo PCM from a single-producer ring;
// the capture callback produces interleaved Float32 PCM into another one.
//
// The null backend is compiled in only so callers can ask for it explicitly
// (headless specs, CI without audio hardware). `ga_backends` keeps it out of
// the system backend list, so a machine without audio still fails to open a
// device instead of silently playing into nothing.
#define MA_NO_ENCODING
#define MA_NO_ENGINE
#define MA_NO_NODE_GRAPH
#define MA_NO_RESOURCE_MANAGER
#define MINIAUDIO_IMPLEMENTATION
#include "vendor/miniaudio/miniaudio.h"

#include <stdatomic.h>
#include <stdint.h>

enum { GA_BACKEND_SYSTEM = 0, GA_BACKEND_NULL = 1 };

// Fills *backends* with the backends to try for *selection* and returns how
// many there are (zero for an unknown selection).
static ma_uint32 ga_backends(int selection, ma_backend backends[MA_BACKEND_COUNT])
{
    if (selection == GA_BACKEND_NULL) {
        backends[0] = ma_backend_null;
        return 1;
    }
    if (selection != GA_BACKEND_SYSTEM) {
        return 0;
    }
    ma_backend enabled[MA_BACKEND_COUNT];
    size_t count = 0;
    if (ma_get_enabled_backends(enabled, MA_BACKEND_COUNT, &count) != MA_SUCCESS) {
        return 0;
    }
    ma_uint32 kept = 0;
    for (size_t i = 0; i < count; ++i) {
        if (enabled[i] != ma_backend_null) {
            backends[kept++] = enabled[i];
        }
    }
    return kept;
}

typedef struct {
    ma_device device;
    ma_pcm_rb pcm;
    _Atomic uint64_t consumed;
    _Atomic uint64_t underrun;
} ga_output;

typedef struct {
    ma_decoder decoder;
    uint8_t bytes[];
} ga_decoder;

void *ga_decoder_open(const uint8_t *data, size_t size, uint32_t rate, int *result)
{
    if (!size || size > SIZE_MAX - sizeof(ga_decoder)) {
        *result = MA_INVALID_ARGS;
        return NULL;
    }
    ga_decoder *state = malloc(sizeof(*state) + size);
    if (!state) {
        *result = MA_OUT_OF_MEMORY;
        return NULL;
    }
    memcpy(state->bytes, data, size);
    ma_decoder_config config = ma_decoder_config_init(ma_format_f32, 2, rate);
    *result = ma_decoder_init_memory(state->bytes, size, &config, &state->decoder);
    if (*result != MA_SUCCESS) {
        free(state);
        return NULL;
    }
    return state;
}

void *ga_decoder_open_file(const char *path, uint32_t rate, int *result)
{
    ga_decoder *state = malloc(sizeof(*state));
    if (!state) {
        *result = MA_OUT_OF_MEMORY;
        return NULL;
    }
    ma_decoder_config config = ma_decoder_config_init(ma_format_f32, 2, rate);
    *result = ma_decoder_init_file(path, &config, &state->decoder);
    if (*result != MA_SUCCESS) {
        free(state);
        return NULL;
    }
    return state;
}

int ga_decoder_seek(void *decoder, uint64_t frame)
{
    ga_decoder *state = decoder;
    return ma_decoder_seek_to_pcm_frame(&state->decoder, frame);
}

int ga_decoder_read(void *decoder, float *samples, uint32_t frames, uint32_t *count)
{
    ga_decoder *state = decoder;
    ma_uint64 decoded = 0;
    ma_result result = ma_decoder_read_pcm_frames(&state->decoder, samples, frames, &decoded);
    *count = (uint32_t)decoded;
    return result == MA_AT_END ? MA_SUCCESS : result;
}

void ga_decoder_close(void *decoder)
{
    ga_decoder *state = decoder;
    ma_decoder_uninit(&state->decoder);
    free(state);
}

static void ga_callback(ma_device *device, void *output, const void *input, ma_uint32 frames)
{
    (void)input;
    ga_output *state = device->pUserData;
    float *samples = output;
    ma_uint32 consumed = 0;
    while (consumed < frames) {
        ma_uint32 count = frames - consumed;
        void *data = NULL;
        if (ma_pcm_rb_acquire_read(&state->pcm, &count, &data) != MA_SUCCESS || count == 0) {
            break;
        }
        memcpy(samples + 2 * consumed, data, 2 * count * sizeof(float));
        ma_pcm_rb_commit_read(&state->pcm, count);
        consumed += count;
    }
    if (consumed < frames) {
        memset(samples + 2 * consumed, 0, 2 * (frames - consumed) * sizeof(float));
        atomic_fetch_add_explicit(&state->underrun, frames - consumed, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&state->consumed, consumed, memory_order_relaxed);
}

void *ga_output_open(uint32_t rate, uint32_t capacity, int *result)
{
    ga_output *state = calloc(1, sizeof(*state));
    if (!state) {
        *result = MA_OUT_OF_MEMORY;
        return NULL;
    }
    atomic_init(&state->consumed, 0);
    atomic_init(&state->underrun, 0);
    *result = ma_pcm_rb_init(ma_format_f32, 2, capacity, NULL, NULL, &state->pcm);
    if (*result != MA_SUCCESS) {
        free(state);
        return NULL;
    }
    ma_device_config config = ma_device_config_init(ma_device_type_playback);
    config.playback.format = ma_format_f32;
    config.playback.channels = 2;
    config.sampleRate = rate;
    config.dataCallback = ga_callback;
    config.pUserData = state;
    ma_backend backends[MA_BACKEND_COUNT];
    ma_uint32 backend_count = ga_backends(GA_BACKEND_SYSTEM, backends);
    *result = backend_count ? ma_device_init_ex(backends, backend_count, NULL, &config, &state->device) : MA_NO_BACKEND;
    if (*result != MA_SUCCESS) {
        ma_pcm_rb_uninit(&state->pcm);
        free(state);
        return NULL;
    }
    return state;
}

int ga_output_start(void *output)
{
    ga_output *state = output;
    return ma_device_is_started(&state->device) ? MA_SUCCESS : ma_device_start(&state->device);
}

int ga_output_stop(void *output)
{
    ga_output *state = output;
    return ma_device_is_started(&state->device) ? ma_device_stop(&state->device) : MA_SUCCESS;
}

uint32_t ga_output_available(void *output)
{
    ga_output *state = output;
    return ma_pcm_rb_available_write(&state->pcm);
}

uint32_t ga_output_write(void *output, const float *samples, uint32_t frames)
{
    ga_output *state = output;
    ma_uint32 written = 0;
    while (written < frames) {
        ma_uint32 count = frames - written;
        void *data = NULL;
        if (ma_pcm_rb_acquire_write(&state->pcm, &count, &data) != MA_SUCCESS || count == 0) {
            break;
        }
        memcpy(data, samples + 2 * written, 2 * count * sizeof(float));
        ma_pcm_rb_commit_write(&state->pcm, count);
        written += count;
    }
    return written;
}

void ga_output_stats(void *output, uint64_t *consumed, uint64_t *underrun)
{
    ga_output *state = output;
    *consumed = atomic_load_explicit(&state->consumed, memory_order_relaxed);
    *underrun = atomic_load_explicit(&state->underrun, memory_order_relaxed);
}

void ga_output_close(void *output)
{
    ga_output *state = output;
    ma_device_uninit(&state->device);
    ma_pcm_rb_uninit(&state->pcm);
    free(state);
}

// Device enumeration ---------------------------------------------------------

typedef struct {
    ma_uint32 count;
    ma_device_info infos[];
} ga_device_list;

size_t ga_device_id_size(void)
{
    return sizeof(ma_device_id);
}

// Enumerates the playback (type 1) or capture (type 2) devices of *backend*
// and queries each one's native formats. Returns NULL with *result* set when
// no context could be created.
void *ga_devices_open(int type, int backend, int *result)
{
    if (type != ma_device_type_playback && type != ma_device_type_capture) {
        *result = MA_INVALID_ARGS;
        return NULL;
    }
    ma_backend backends[MA_BACKEND_COUNT];
    ma_uint32 backend_count = ga_backends(backend, backends);
    if (!backend_count) {
        *result = MA_INVALID_ARGS;
        return NULL;
    }
    ma_context context;
    *result = ma_context_init(backends, backend_count, NULL, &context);
    if (*result != MA_SUCCESS) {
        return NULL;
    }
    ma_device_info *playback = NULL, *capture = NULL;
    ma_uint32 playback_count = 0, capture_count = 0;
    *result = ma_context_get_devices(&context, &playback, &playback_count, &capture, &capture_count);
    if (*result != MA_SUCCESS) {
        ma_context_uninit(&context);
        return NULL;
    }
    ma_device_info *source = type == ma_device_type_playback ? playback : capture;
    ma_uint32 count = type == ma_device_type_playback ? playback_count : capture_count;
    ga_device_list *list = malloc(sizeof(*list) + (size_t)count * sizeof(ma_device_info));
    if (!list) {
        ma_context_uninit(&context);
        *result = MA_OUT_OF_MEMORY;
        return NULL;
    }
    list->count = count;
    for (ma_uint32 i = 0; i < count; ++i) {
        list->infos[i] = source[i];
        ma_device_info detail;
        MA_ZERO_OBJECT(&detail);
        // Enumeration only guarantees id, name and default flag; formats need
        // a per-device query. A device that refuses the query keeps none.
        if (ma_context_get_device_info(&context, (ma_device_type)type, &source[i].id, &detail) == MA_SUCCESS) {
            list->infos[i].nativeDataFormatCount = detail.nativeDataFormatCount;
            memcpy(list->infos[i].nativeDataFormats, detail.nativeDataFormats, sizeof(detail.nativeDataFormats));
        } else {
            list->infos[i].nativeDataFormatCount = 0;
        }
    }
    ma_context_uninit(&context);
    *result = MA_SUCCESS;
    return list;
}

uint32_t ga_devices_count(void *devices)
{
    return ((ga_device_list *)devices)->count;
}

const char *ga_devices_name(void *devices, uint32_t index)
{
    return ((ga_device_list *)devices)->infos[index].name;
}

int ga_devices_is_default(void *devices, uint32_t index)
{
    return ((ga_device_list *)devices)->infos[index].isDefault ? 1 : 0;
}

const void *ga_devices_id(void *devices, uint32_t index)
{
    return &((ga_device_list *)devices)->infos[index].id;
}

uint32_t ga_devices_format_count(void *devices, uint32_t index)
{
    return ((ga_device_list *)devices)->infos[index].nativeDataFormatCount;
}

void ga_devices_format(void *devices, uint32_t index, uint32_t format_index, int *format, uint32_t *channels,
    uint32_t *rate, uint32_t *flags)
{
    ma_device_info *info = &((ga_device_list *)devices)->infos[index];
    *format = info->nativeDataFormats[format_index].format;
    *channels = info->nativeDataFormats[format_index].channels;
    *rate = info->nativeDataFormats[format_index].sampleRate;
    *flags = info->nativeDataFormats[format_index].flags;
}

void ga_devices_close(void *devices)
{
    free(devices);
}

// Capture --------------------------------------------------------------------
//
// The realtime callback (or `ga_capture_inject` for headless input) is the
// single producer of the PCM ring and the meter; the owner thread is the
// single consumer. Nothing on the producer path allocates or locks.

typedef struct {
    ma_device device;
    int has_device;
    uint32_t channels;
    uint32_t rate;
    ma_pcm_rb pcm;
    _Atomic int running;
    _Atomic uint64_t captured;
    _Atomic uint64_t overrun;
    // Peak magnitude since the last meter read, as IEEE-754 bits. Bit order
    // matches value order for non-negative floats, so a CAS max works.
    _Atomic uint32_t peak;
    // Running totals published through a sequence lock: `square_sum` holds
    // double bits, `metered` the frames behind it.
    _Atomic uint32_t sequence;
    _Atomic uint64_t square_sum;
    _Atomic uint64_t metered;
} ga_capture;

static uint32_t ga_float_bits(float value)
{
    uint32_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static float ga_bits_float(uint32_t bits)
{
    float value;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static uint64_t ga_double_bits(double value)
{
    uint64_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static double ga_bits_double(uint64_t bits)
{
    double value;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static uint32_t ga_capture_process(ga_capture *state, const float *samples, uint32_t frames)
{
    if (!atomic_load_explicit(&state->running, memory_order_acquire) || frames == 0) {
        return 0;
    }
    uint32_t channels = state->channels;
    float peak = 0.0f;
    double squares = 0.0;
    size_t total = (size_t)frames * channels;
    for (size_t i = 0; i < total; ++i) {
        float sample = samples[i];
        float magnitude = sample < 0.0f ? -sample : sample;
        // NaN compares false, so a nonfinite sample never becomes the peak.
        if (magnitude > peak) {
            peak = magnitude;
        }
        if (magnitude == magnitude) {
            squares += (double)sample * (double)sample;
        }
    }

    uint32_t written = 0;
    while (written < frames) {
        ma_uint32 count = frames - written;
        void *data = NULL;
        if (ma_pcm_rb_acquire_write(&state->pcm, &count, &data) != MA_SUCCESS || count == 0) {
            break;
        }
        memcpy(data, samples + (size_t)written * channels, (size_t)count * channels * sizeof(float));
        ma_pcm_rb_commit_write(&state->pcm, count);
        written += count;
    }
    if (written < frames) {
        atomic_fetch_add_explicit(&state->overrun, frames - written, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&state->captured, frames, memory_order_relaxed);

    uint32_t bits = ga_float_bits(peak);
    uint32_t current = atomic_load_explicit(&state->peak, memory_order_relaxed);
    while (bits > current &&
        !atomic_compare_exchange_weak_explicit(&state->peak, &current, bits, memory_order_relaxed, memory_order_relaxed)) {
    }

    uint32_t sequence = atomic_load_explicit(&state->sequence, memory_order_relaxed);
    atomic_store_explicit(&state->sequence, sequence + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    double sum = ga_bits_double(atomic_load_explicit(&state->square_sum, memory_order_relaxed)) + squares;
    atomic_store_explicit(&state->square_sum, ga_double_bits(sum), memory_order_relaxed);
    atomic_store_explicit(&state->metered, atomic_load_explicit(&state->metered, memory_order_relaxed) + frames,
        memory_order_relaxed);
    atomic_store_explicit(&state->sequence, sequence + 2, memory_order_release);
    return written;
}

static void ga_capture_callback(ma_device *device, void *output, const void *input, ma_uint32 frames)
{
    (void)output;
    ga_capture_process(device->pUserData, input, frames);
}

static ga_capture *ga_capture_alloc(void)
{
    ga_capture *state = calloc(1, sizeof(*state));
    if (!state) {
        return NULL;
    }
    atomic_init(&state->running, 0);
    atomic_init(&state->captured, 0);
    atomic_init(&state->overrun, 0);
    atomic_init(&state->peak, 0);
    atomic_init(&state->sequence, 0);
    atomic_init(&state->square_sum, ga_double_bits(0.0));
    atomic_init(&state->metered, 0);
    return state;
}

// Opens a capture device. *device_id* is NULL for the backend's default
// device, otherwise `ga_device_id_size()` bytes from `ga_devices_id`. A zero
// *rate* or *channels* keeps the device's native value; the result is read
// back with `ga_capture_format`.
void *ga_capture_open(int backend, const void *device_id, uint32_t rate, uint32_t channels, uint32_t capacity,
    int *result)
{
    ma_backend backends[MA_BACKEND_COUNT];
    ma_uint32 backend_count = ga_backends(backend, backends);
    if (!backend_count || capacity == 0) {
        *result = MA_INVALID_ARGS;
        return NULL;
    }
    ga_capture *state = ga_capture_alloc();
    if (!state) {
        *result = MA_OUT_OF_MEMORY;
        return NULL;
    }
    ma_device_config config = ma_device_config_init(ma_device_type_capture);
    config.capture.format = ma_format_f32;
    config.capture.channels = channels;
    config.capture.pDeviceID = (const ma_device_id *)device_id;
    config.sampleRate = rate;
    config.dataCallback = ga_capture_callback;
    config.pUserData = state;
    *result = ma_device_init_ex(backends, backend_count, NULL, &config, &state->device);
    if (*result != MA_SUCCESS) {
        free(state);
        return NULL;
    }
    state->has_device = 1;
    state->channels = state->device.capture.channels;
    state->rate = state->device.sampleRate;
    // The callback only runs once the device starts, so the ring can follow
    // the device: its channel count is known only now.
    *result = ma_pcm_rb_init(ma_format_f32, state->channels, capacity, NULL, NULL, &state->pcm);
    if (*result != MA_SUCCESS) {
        ma_device_uninit(&state->device);
        free(state);
        return NULL;
    }
    return state;
}

// A capture with no device: `ga_capture_inject` feeds the same producer path
// the realtime callback uses.
void *ga_capture_open_headless(uint32_t rate, uint32_t channels, uint32_t capacity, int *result)
{
    if (rate == 0 || channels == 0 || channels > MA_MAX_CHANNELS || capacity == 0) {
        *result = MA_INVALID_ARGS;
        return NULL;
    }
    ga_capture *state = ga_capture_alloc();
    if (!state) {
        *result = MA_OUT_OF_MEMORY;
        return NULL;
    }
    state->channels = channels;
    state->rate = rate;
    *result = ma_pcm_rb_init(ma_format_f32, channels, capacity, NULL, NULL, &state->pcm);
    if (*result != MA_SUCCESS) {
        free(state);
        return NULL;
    }
    return state;
}

void ga_capture_format(void *capture, uint32_t *rate, uint32_t *channels, int *device_format,
    uint32_t *device_channels, uint32_t *device_rate)
{
    ga_capture *state = capture;
    *rate = state->rate;
    *channels = state->channels;
    if (state->has_device) {
        *device_format = state->device.capture.internalFormat;
        *device_channels = state->device.capture.internalChannels;
        *device_rate = state->device.capture.internalSampleRate;
    } else {
        *device_format = ma_format_f32;
        *device_channels = state->channels;
        *device_rate = state->rate;
    }
}

int ga_capture_start(void *capture)
{
    ga_capture *state = capture;
    atomic_store_explicit(&state->running, 1, memory_order_release);
    if (!state->has_device || ma_device_is_started(&state->device)) {
        return MA_SUCCESS;
    }
    ma_result result = ma_device_start(&state->device);
    if (result != MA_SUCCESS) {
        atomic_store_explicit(&state->running, 0, memory_order_release);
    }
    return result;
}

int ga_capture_stop(void *capture)
{
    ga_capture *state = capture;
    atomic_store_explicit(&state->running, 0, memory_order_release);
    if (!state->has_device || !ma_device_is_started(&state->device)) {
        return MA_SUCCESS;
    }
    return ma_device_stop(&state->device);
}

int ga_capture_is_started(void *capture)
{
    return atomic_load_explicit(&((ga_capture *)capture)->running, memory_order_acquire);
}

uint32_t ga_capture_inject(void *capture, const float *samples, uint32_t frames)
{
    return ga_capture_process(capture, samples, frames);
}

uint32_t ga_capture_available(void *capture)
{
    return ma_pcm_rb_available_read(&((ga_capture *)capture)->pcm);
}

uint32_t ga_capture_read(void *capture, float *samples, uint32_t frames)
{
    ga_capture *state = capture;
    uint32_t read = 0;
    while (read < frames) {
        ma_uint32 count = frames - read;
        void *data = NULL;
        if (ma_pcm_rb_acquire_read(&state->pcm, &count, &data) != MA_SUCCESS || count == 0) {
            break;
        }
        memcpy(samples + (size_t)read * state->channels, data, (size_t)count * state->channels * sizeof(float));
        ma_pcm_rb_commit_read(&state->pcm, count);
        read += count;
    }
    return read;
}

void ga_capture_stats(void *capture, uint64_t *captured, uint64_t *overrun)
{
    ga_capture *state = capture;
    *captured = atomic_load_explicit(&state->captured, memory_order_relaxed);
    *overrun = atomic_load_explicit(&state->overrun, memory_order_relaxed);
}

// Returns the peak since the previous call (and resets it) plus the running
// square sum and frame totals; the caller differences the totals per window.
void ga_capture_meter(void *capture, float *peak, double *square_sum, uint64_t *frames)
{
    ga_capture *state = capture;
    *peak = ga_bits_float(atomic_exchange_explicit(&state->peak, 0, memory_order_relaxed));
    uint32_t before, after;
    do {
        before = atomic_load_explicit(&state->sequence, memory_order_acquire);
        *square_sum = ga_bits_double(atomic_load_explicit(&state->square_sum, memory_order_relaxed));
        *frames = atomic_load_explicit(&state->metered, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        after = atomic_load_explicit(&state->sequence, memory_order_relaxed);
    } while ((before & 1u) || before != after);
}

void ga_capture_close(void *capture)
{
    ga_capture *state = capture;
    if (state->has_device) {
        ma_device_uninit(&state->device);
    }
    ma_pcm_rb_uninit(&state->pcm);
    free(state);
}
