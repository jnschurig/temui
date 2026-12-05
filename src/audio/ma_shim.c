/* miniaudio's implementation and the narrow C ABI temui uses (src/audio/ma.zig).
 * Zig declares these functions with `extern fn`, so the ~97k-line header is
 * never translated. See vendor/miniaudio/README.md for the options below.
 *
 * Callbacks into Zig are function pointers passed in, never `extern` symbols,
 * so every module that links this library (temui, its tests, temui-bench)
 * links without defining them. */

#define MA_NO_DECODING
#define MA_NO_ENCODING
#define MA_NO_GENERATION
#define MA_NO_RESOURCE_MANAGER
#define MA_NO_NODE_GRAPH
#define MA_NO_ENGINE
#define MA_NO_NULL
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

/* miniaudio's version, "0.11.26". */
const char *temui_ma_version(void)
{
   return ma_version_string();
}

const char *temui_ma_result_description(int result)
{
   return ma_result_description((ma_result)result);
}

/* ---- Playback device ---------------------------------------------------- */

/* Interleaved stereo f32: fill all `frames` frames of `out`. Called on the
 * device's real-time thread. */
typedef void (*temui_audio_data_fn)(void *user, float *out, ma_uint32 frames);
/* A temui_audio_event. Called on a miniaudio or backend thread. */
typedef void (*temui_audio_event_fn)(void *user, int event);
/* A warning (2) or error (1) from miniaudio, NUL-terminated, often ending in
 * a newline. Called on whichever thread hit it, never temui's data callback. */
typedef void (*temui_audio_log_fn)(void *user, int level, const char *msg);

enum temui_audio_event {
   TEMUI_AUDIO_STOPPED = 0,
   TEMUI_AUDIO_REROUTED = 1,
   TEMUI_AUDIO_INTERRUPTION_BEGAN = 2,
   TEMUI_AUDIO_INTERRUPTION_ENDED = 3,
};

typedef struct {
   temui_audio_data_fn on_data;
   temui_audio_event_fn on_event;
   temui_audio_log_fn on_log;
   void *user;
   /* Requested period, a hint: backends may grant more. */
   ma_uint32 period_ms;
} temui_audio_config;

typedef struct {
   char backend[32];
   char device[MA_MAX_DEVICE_NAME_LENGTH + 1];
   ma_uint32 sample_rate;
   ma_uint32 period_frames;
   ma_uint32 periods;
} temui_audio_info;

typedef struct {
   ma_log log;
   ma_context context;
   ma_device device;
   temui_audio_config config;
} temui_audio;

static void temui_audio_on_log(void *user, ma_uint32 level, const char *msg)
{
   temui_audio_config *config = (temui_audio_config *)user;
   if (level == MA_LOG_LEVEL_ERROR || level == MA_LOG_LEVEL_WARNING)
      config->on_log(config->user, (int)level, msg);
}

static void temui_audio_on_data(ma_device *device, void *out, const void *in, ma_uint32 frames)
{
   temui_audio *a = (temui_audio *)device->pUserData;
   (void)in;
   a->config.on_data(a->config.user, (float *)out, frames);
}

static void temui_audio_on_notification(const ma_device_notification *n)
{
   temui_audio *a = (temui_audio *)n->pDevice->pUserData;
   int event;
   switch (n->type) {
   case ma_device_notification_type_stopped: event = TEMUI_AUDIO_STOPPED; break;
   case ma_device_notification_type_rerouted: event = TEMUI_AUDIO_REROUTED; break;
   case ma_device_notification_type_interruption_began: event = TEMUI_AUDIO_INTERRUPTION_BEGAN; break;
   case ma_device_notification_type_interruption_ended: event = TEMUI_AUDIO_INTERRUPTION_ENDED; break;
   default: return;
   }
   a->config.on_event(a->config.user, event);
}

static void temui_copy_name(char *dst, size_t cap, const char *src)
{
   size_t i = 0;
   if (src)
      for (; i + 1 < cap && src[i]; i++)
         dst[i] = src[i];
   dst[i] = '\0';
}

/* Opens the default playback device (f32, stereo, its native rate), stopped.
 * On success stores the handle in *out and fills *info; otherwise returns
 * miniaudio's result code and leaves *out NULL. */
int temui_audio_open(const temui_audio_config *config, temui_audio_info *info, temui_audio **out)
{
   temui_audio *a;
   ma_context_config ccfg;
   ma_device_config dcfg;
   ma_result r;

   *out = NULL;
   a = (temui_audio *)ma_calloc(sizeof *a, NULL);
   if (!a)
      return MA_OUT_OF_MEMORY;
   a->config = *config;

   /* Our own log, so the callback sees messages from context init on. */
   r = ma_log_init(NULL, &a->log);
   if (r != MA_SUCCESS)
      goto fail_free;
   r = ma_log_register_callback(&a->log, ma_log_callback_init(temui_audio_on_log, &a->config));
   if (r != MA_SUCCESS)
      goto fail_log;

   ccfg = ma_context_config_init();
   ccfg.pLog = &a->log;
   r = ma_context_init(NULL, 0, &ccfg, &a->context);
   if (r != MA_SUCCESS)
      goto fail_log;

   dcfg = ma_device_config_init(ma_device_type_playback);
   dcfg.playback.format = ma_format_f32;
   dcfg.playback.channels = 2;
   dcfg.sampleRate = 0; /* the device's native rate */
   dcfg.performanceProfile = ma_performance_profile_low_latency;
   dcfg.periodSizeInMilliseconds = config->period_ms;
   dcfg.noPreSilencedOutputBuffer = MA_TRUE; /* the callback writes every frame */
   dcfg.noFixedSizedCallback = MA_TRUE;      /* any frame count; saves a period of latency */
   dcfg.dataCallback = temui_audio_on_data;
   dcfg.notificationCallback = temui_audio_on_notification;
   dcfg.pUserData = a;
   r = ma_device_init(&a->context, &dcfg, &a->device);
   if (r != MA_SUCCESS)
      goto fail_context;

   temui_copy_name(info->backend, sizeof info->backend, ma_get_backend_name(a->context.backend));
   temui_copy_name(info->device, sizeof info->device, a->device.playback.name);
   info->sample_rate = a->device.sampleRate;
   info->period_frames = a->device.playback.internalPeriodSizeInFrames;
   info->periods = a->device.playback.internalPeriods;
   *out = a;
   return MA_SUCCESS;

fail_context:
   ma_context_uninit(&a->context);
fail_log:
   ma_log_uninit(&a->log);
fail_free:
   ma_free(a, NULL);
   return r;
}

int temui_audio_start(temui_audio *a)
{
   return ma_device_start(&a->device);
}

int temui_audio_stop(temui_audio *a)
{
   return ma_device_stop(&a->device);
}

/* Stops the device if it's running and frees everything. */
void temui_audio_close(temui_audio *a)
{
   ma_device_uninit(&a->device);
   ma_context_uninit(&a->context);
   ma_log_uninit(&a->log);
   ma_free(a, NULL);
}

/* ---- Resampler ---------------------------------------------------------- */

/* Linear, interleaved stereo f32, with miniaudio's default low-pass order.
 * Rates may be scaled by a common factor to express a fractional rate
 * (32040.5 Hz → 32040500 / 48000000); miniaudio reduces them. Returns NULL
 * with *result set on failure. */
ma_resampler *temui_resampler_init(ma_uint32 rate_in, ma_uint32 rate_out, int *result)
{
   ma_resampler_config cfg;
   ma_resampler *r;
   ma_result res;

   r = (ma_resampler *)ma_malloc(sizeof *r, NULL);
   if (!r) {
      *result = MA_OUT_OF_MEMORY;
      return NULL;
   }
   cfg = ma_resampler_config_init(ma_format_f32, 2, rate_in, rate_out, ma_resample_algorithm_linear);
   res = ma_resampler_init(&cfg, NULL, r);
   if (res != MA_SUCCESS) {
      ma_free(r, NULL);
      *result = res;
      return NULL;
   }
   *result = MA_SUCCESS;
   return r;
}

/* On return *in_frames is the input consumed and *out_frames the output
 * written (at most their values on entry). */
int temui_resampler_process(ma_resampler *r, const float *in, ma_uint64 *in_frames, float *out, ma_uint64 *out_frames)
{
   return ma_resampler_process_pcm_frames(r, in, in_frames, out, out_frames);
}

/* Output frames that `in_frames` more input will produce. */
ma_uint64 temui_resampler_expected_output(const ma_resampler *r, ma_uint64 in_frames)
{
   ma_uint64 n = 0;
   if (ma_resampler_get_expected_output_frame_count(r, in_frames, &n) != MA_SUCCESS)
      return 0;
   return n;
}

void temui_resampler_uninit(ma_resampler *r)
{
   ma_resampler_uninit(r, NULL);
   ma_free(r, NULL);
}
