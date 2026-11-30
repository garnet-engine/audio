// The native playback callback consumes stereo PCM from a single-producer ring.
#define MA_NO_ENCODING
#define MA_NO_ENGINE
#define MA_NO_NODE_GRAPH
#define MA_NO_RESOURCE_MANAGER
#define MA_NO_NULL
#define MINIAUDIO_IMPLEMENTATION
#include "vendor/miniaudio/miniaudio.h"

#include <stdatomic.h>
#include <stdint.h>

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
    *result = ma_device_init(NULL, &config, &state->device);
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
