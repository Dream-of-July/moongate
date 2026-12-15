// See include/CDav1dShim.h. The dav1d ABI used here is in dav1d_abi.h.

#include "CDav1dShim.h"
#include "dav1d_abi.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// MARK: - Library loading

typedef const char *(*fn_version)(void);
typedef unsigned (*fn_version_api)(void);
typedef void (*fn_default_settings)(MGD_Settings *);
typedef int (*fn_open)(Dav1dContext **, const MGD_Settings *);
typedef int (*fn_send_data)(Dav1dContext *, MGD_Data *);
typedef int (*fn_get_picture)(Dav1dContext *, MGD_Picture *);
typedef void (*fn_close)(Dav1dContext **);
typedef void (*fn_flush)(Dav1dContext *);
typedef uint8_t *(*fn_data_create)(MGD_Data *, size_t);
typedef void (*fn_data_unref)(MGD_Data *);
typedef void (*fn_picture_unref)(MGD_Picture *);
typedef int (*fn_get_event_flags)(Dav1dContext *, int *);

static struct {
    void *handle;
    fn_version version;
    fn_version_api version_api;
    fn_default_settings default_settings;
    fn_open open;
    fn_send_data send_data;
    fn_get_picture get_picture;
    fn_close close;
    fn_flush flush;
    fn_data_create data_create;
    fn_data_unref data_unref;
    fn_picture_unref picture_unref;
    fn_get_event_flags get_event_flags;
} lib;

static pthread_mutex_t load_lock = PTHREAD_MUTEX_INITIALIZER;

int mg_dav1d_load(const char *path, char *error, size_t error_size) {
    pthread_mutex_lock(&load_lock);
    if (lib.handle) { pthread_mutex_unlock(&load_lock); return MG_OK; }
    // RTLD_LOCAL: dav1d's symbols stay out of the global namespace, so they
    // cannot collide with another copy (e.g. one inside a linked FFmpeg).
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        if (error) snprintf(error, error_size, "%s", dlerror());
        pthread_mutex_unlock(&load_lock);
        return MG_ERR_NOT_LOADED;
    }
#define RESOLVE(field, name) \
    lib.field = (__typeof__(lib.field))dlsym(h, name); \
    if (!lib.field) { \
        if (error) snprintf(error, error_size, "missing symbol %s", name); \
        dlclose(h); memset(&lib, 0, sizeof lib); \
        pthread_mutex_unlock(&load_lock); return MG_ERR_NOT_LOADED; }
    RESOLVE(version, "dav1d_version")
    RESOLVE(version_api, "dav1d_version_api")
    RESOLVE(default_settings, "dav1d_default_settings")
    RESOLVE(open, "dav1d_open")
    RESOLVE(send_data, "dav1d_send_data")
    RESOLVE(get_picture, "dav1d_get_picture")
    RESOLVE(close, "dav1d_close")
    RESOLVE(flush, "dav1d_flush")
    RESOLVE(data_create, "dav1d_data_create")
    RESOLVE(data_unref, "dav1d_data_unref")
    RESOLVE(picture_unref, "dav1d_picture_unref")
    RESOLVE(get_event_flags, "dav1d_get_event_flags")
#undef RESOLVE
    unsigned api = lib.version_api();
    if ((api >> 16) != MGD_API_MAJOR_EXPECTED) {
        if (error) snprintf(error, error_size, "libdav1d API %u.%u.%u, expected major %d",
                            api >> 16, (api >> 8) & 0xff, api & 0xff, MGD_API_MAJOR_EXPECTED);
        dlclose(h); memset(&lib, 0, sizeof lib);
        pthread_mutex_unlock(&load_lock);
        return MG_ERR_ABI;
    }
    lib.handle = h;
    pthread_mutex_unlock(&load_lock);
    return MG_OK;
}

bool mg_dav1d_is_loaded(void) { return lib.handle != NULL; }
const char *mg_dav1d_version(void) { return lib.handle ? lib.version() : NULL; }
unsigned mg_dav1d_api_version(void) { return lib.handle ? lib.version_api() : 0; }

// MARK: - Decoder

struct MGDecoder {
    Dav1dContext *ctx;
    MGD_Data pending;       // a unit dav1d has not taken yet (sz > 0)
};

int mg_decoder_open(const MGDecoderConfig *config, MGDecoder **out) {
    if (!lib.handle) return MG_ERR_NOT_LOADED;
    MGD_Settings s;
    lib.default_settings(&s);
    s.n_threads = config->threads;
    s.max_frame_delay = config->max_frame_delay;
    s.apply_grain = config->apply_grain;
    s.decode_frame_type = config->decode_frame_type;
    s.frame_size_limit = config->frame_size_limit;
    // One picture per temporal unit: for a scalable stream only the highest
    // spatial layer of the operating point (what the dav1d tool and FFmpeg do).
    s.all_layers = 0;
    MGDecoder *d = calloc(1, sizeof *d);
    if (!d) return MG_ERR_NOMEM;
    int r = lib.open(&d->ctx, &s);
    if (r < 0) { free(d); return r; }
    *out = d;
    return MG_OK;
}

static void drop_pending(MGDecoder *d) {
    if (d->pending.sz || d->pending.ref) lib.data_unref(&d->pending);
    memset(&d->pending, 0, sizeof d->pending);
}

void mg_decoder_close(MGDecoder *d) {
    if (!d) return;
    drop_pending(d);
    lib.close(&d->ctx);
    free(d);
}

void mg_decoder_flush(MGDecoder *d) {
    drop_pending(d);
    lib.flush(d->ctx);
}

int mg_decoder_send_pending(MGDecoder *d) {
    if (d->pending.sz == 0) return MG_OK;
    int r = lib.send_data(d->ctx, &d->pending);
    if (r == MGD_ERR(EAGAIN)) return MG_AGAIN;
    if (r < 0) { drop_pending(d); return r; }   // the reference stays ours on error
    // Success: dav1d took the reference (and zeroed sz) or consumed part of it.
    return d->pending.sz ? MG_AGAIN : MG_OK;
}

int mg_decoder_send(MGDecoder *d, const uint8_t *bytes, size_t size,
                    int64_t timestamp, int64_t duration) {
    if (d->pending.sz) return MG_ERR_BUSY;
    uint8_t *dst = lib.data_create(&d->pending, size);
    if (!dst) return MG_ERR_NOMEM;
    memcpy(dst, bytes, size);
    d->pending.m.timestamp = timestamp;
    d->pending.m.duration = duration;
    return mg_decoder_send_pending(d);
}

bool mg_decoder_has_pending(const MGDecoder *d) { return d->pending.sz != 0; }

int mg_decoder_get_picture(MGDecoder *d, MGPicture *out) {
    MGD_Picture *pic = calloc(1, sizeof *pic);
    if (!pic) return MG_ERR_NOMEM;
    int r = lib.get_picture(d->ctx, pic);
    if (r == MGD_ERR(EAGAIN)) { free(pic); return MG_AGAIN; }
    if (r < 0) { free(pic); return r; }

    memset(out, 0, sizeof *out);
    for (int i = 0; i < 3; i++) out->planes[i] = pic->data[i];
    out->luma_stride = pic->stride[0];
    out->chroma_stride = pic->stride[1];
    out->width = pic->p.w;
    out->height = pic->p.h;
    out->bits_per_component = pic->p.bpc;
    out->layout = pic->p.layout;
    out->timestamp = pic->m.timestamp;
    out->duration = pic->m.duration;
    const MGD_SequenceHeaderPrefix *sh = pic->seq_hdr;
    out->color_primaries = sh ? sh->pri : 2;
    out->transfer = sh ? sh->trc : 2;
    out->matrix = sh ? sh->mtrx : 2;
    out->full_range = sh ? sh->color_range : 0;
    out->chroma_position = sh ? sh->chr : 0;
    if (pic->content_light) {
        out->has_content_light = true;
        out->max_content_light = pic->content_light->max_content_light_level;
        out->max_frame_average_light = pic->content_light->max_frame_average_light_level;
    }
    if (pic->mastering_display) {
        out->has_mastering_display = true;
        memcpy(out->display_primaries, pic->mastering_display->primaries, sizeof out->display_primaries);
        memcpy(out->white_point, pic->mastering_display->white_point, sizeof out->white_point);
        out->max_luminance = pic->mastering_display->max_luminance;
        out->min_luminance = pic->mastering_display->min_luminance;
    }
    int flags = 0;
    if (lib.get_event_flags(d->ctx, &flags) == 0)
        out->new_sequence = (flags & MGD_EVENT_FLAG_NEW_SEQUENCE) != 0;
    out->handle = pic;
    return MG_OK;
}

void mg_picture_release(MGPicture *p) {
    if (!p || !p->handle) return;
    MGD_Picture *pic = p->handle;
    lib.picture_unref(pic);
    free(pic);
    p->handle = NULL;
}

// MARK: - Plane copies
//
// Written with NEON intrinsics on arm64, not left to the auto-vectoriser:
// SwiftPM's release configuration compiles C with -Os (measured: the
// swiftbuild backend passes "-Os"), and at -Os clang does not vectorise a
// loop that needs a run-time aliasing check. The plain loops then ran 4x
// slower (4.3 ms instead of 1.0 ms per 4K 10-bit frame). The scalar tails
// and the non-arm64 path carry `restrict`, which needs no such check.

#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

static inline void interleave8(const uint8_t *restrict u, const uint8_t *restrict v,
                               uint8_t *restrict d, int n) {
    int x = 0;
#if defined(__ARM_NEON)
    for (; x + 16 <= n; x += 16) {
        uint8x16x2_t uv = { { vld1q_u8(u + x), vld1q_u8(v + x) } };
        vst2q_u8(d + 2 * x, uv);
    }
#endif
    for (; x < n; x++) { d[2 * x] = u[x]; d[2 * x + 1] = v[x]; }
}

static inline void shift16(const uint16_t *restrict s, uint16_t *restrict d, int n, int shift) {
    int x = 0;
#if defined(__ARM_NEON)
    const int16x8_t by = vdupq_n_s16((int16_t)shift);
    for (; x + 8 <= n; x += 8) vst1q_u16(d + x, vshlq_u16(vld1q_u16(s + x), by));
#endif
    for (; x < n; x++) d[x] = (uint16_t)(s[x] << shift);
}

static inline void interleave_shift16(const uint16_t *restrict u, const uint16_t *restrict v,
                                      uint16_t *restrict d, int n, int shift) {
    int x = 0;
#if defined(__ARM_NEON)
    const int16x8_t by = vdupq_n_s16((int16_t)shift);
    for (; x + 8 <= n; x += 8) {
        uint16x8x2_t uv = { { vshlq_u16(vld1q_u16(u + x), by), vshlq_u16(vld1q_u16(v + x), by) } };
        vst2q_u16(d + 2 * x, uv);
    }
#endif
    for (; x < n; x++) { d[2 * x] = (uint16_t)(u[x] << shift); d[2 * x + 1] = (uint16_t)(v[x] << shift); }
}

void mg_copy_nv12(const MGPicture *p, uint8_t *y, size_t y_stride, uint8_t *uv, size_t uv_stride) {
    const int w = p->width, h = p->height;
    const int cw = (w + 1) >> 1, ch = (h + 1) >> 1;
    const uint8_t *sy = p->planes[0];
    for (int row = 0; row < h; row++)
        memcpy(y + (size_t)row * y_stride, sy + (ptrdiff_t)row * p->luma_stride, (size_t)w);
    const uint8_t *su = p->planes[1], *sv = p->planes[2];
    for (int row = 0; row < ch; row++)
        interleave8(su + (ptrdiff_t)row * p->chroma_stride, sv + (ptrdiff_t)row * p->chroma_stride,
                    uv + (size_t)row * uv_stride, cw);
}

void mg_copy_x420(const MGPicture *p, uint8_t *y, size_t y_stride, uint8_t *uv, size_t uv_stride) {
    const int w = p->width, h = p->height;
    const int cw = (w + 1) >> 1, ch = (h + 1) >> 1;
    const int shift = 16 - p->bits_per_component;   // 6 for 10-bit
    for (int row = 0; row < h; row++)
        shift16((const uint16_t *)((const uint8_t *)p->planes[0] + (ptrdiff_t)row * p->luma_stride),
                (uint16_t *)(y + (size_t)row * y_stride), w, shift);
    for (int row = 0; row < ch; row++)
        interleave_shift16((const uint16_t *)((const uint8_t *)p->planes[1] + (ptrdiff_t)row * p->chroma_stride),
                           (const uint16_t *)((const uint8_t *)p->planes[2] + (ptrdiff_t)row * p->chroma_stride),
                           (uint16_t *)(uv + (size_t)row * uv_stride), cw, shift);
}
