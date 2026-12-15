// A small C surface over libdav1d for Swift.
//
// libdav1d is not linked: mg_dav1d_load() opens it with dlopen and resolves
// the dozen functions used. Swift never sees a dav1d struct; it sees
// MGPicture, a flat copy of what a frame needs (planes, size, timestamp,
// colour), and an opaque handle that keeps dav1d's picture alive until
// mg_picture_release().
//
// Threading: one MGDecoder is used from one thread at a time (dav1d's own
// worker threads are internal). Loading is idempotent and thread-safe.

#ifndef MG_CDAV1D_SHIM_H
#define MG_CDAV1D_SHIM_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Result codes besides 0 (success). Negative values from dav1d itself are
/// negated POSIX errors and are passed through unchanged.
enum {
    MG_OK = 0,
    /// Decoder needs mg_dav1d_get_picture() before it takes more data, or has
    /// no picture ready yet.
    MG_AGAIN = 1,
    MG_ERR_NOT_LOADED = -10001,
    MG_ERR_ABI = -10002,
    MG_ERR_BUSY = -10003,
    MG_ERR_NOMEM = -10004,
};

/// Opens the library at `path` (or returns at once if a library is already
/// loaded) and checks that its API major version is the one this shim was
/// written for. On failure writes a message into `error` and returns nonzero.
int mg_dav1d_load(const char *path, char *error, size_t error_size);
bool mg_dav1d_is_loaded(void);
/// e.g. "1.5.3"; NULL until loaded.
const char *mg_dav1d_version(void);
/// (major << 16) | (minor << 8) | patch of the loaded library's API.
unsigned mg_dav1d_api_version(void);

typedef struct MGDecoder MGDecoder;

typedef struct MGDecoderConfig {
    int threads;            ///< 0 = all logical cores
    int max_frame_delay;    ///< 0 = dav1d default (ceil(sqrt(threads)))
    int apply_grain;        ///< 1 = apply film grain (dav1d default)
    int decode_frame_type;  ///< 0 all, 1 reference only, 2 intra only, 3 key only
    unsigned frame_size_limit; ///< largest picture accepted, in pixels; 0 = no limit
} MGDecoderConfig;

int mg_decoder_open(const MGDecoderConfig *config, MGDecoder **out);
void mg_decoder_close(MGDecoder *decoder);
/// Drops all queued data and pictures (for a seek). Keeps the context.
void mg_decoder_flush(MGDecoder *decoder);

/// Hands one temporal unit (one MP4 sample) to the decoder. The bytes are
/// copied. Returns MG_OK when consumed, MG_AGAIN when the decoder holds it as
/// pending (call mg_decoder_get_picture(), then mg_decoder_send_pending()),
/// MG_ERR_BUSY if a previous unit is still pending, or a negative error.
int mg_decoder_send(MGDecoder *decoder, const uint8_t *bytes, size_t size,
                    int64_t timestamp, int64_t duration);
/// Retries the pending unit. MG_OK when it was consumed (or nothing pending).
int mg_decoder_send_pending(MGDecoder *decoder);
bool mg_decoder_has_pending(const MGDecoder *decoder);
// There is no "end of stream" call: dav1d drains the frames in flight when
// mg_decoder_get_picture() is called again without new data in between.

/// One decoded picture, flattened.
typedef struct MGPicture {
    const void *planes[3];      ///< Y, U, V; bytes (8-bit) or uint16 LSB-aligned
    ptrdiff_t luma_stride;      ///< bytes
    ptrdiff_t chroma_stride;    ///< bytes, shared by U and V
    int width, height;
    int bits_per_component;     ///< 8, 10 or 12
    int layout;                 ///< 0 = 4:0:0, 1 = 4:2:0, 2 = 4:2:2, 3 = 4:4:4
    int64_t timestamp;          ///< as given to mg_decoder_send
    int64_t duration;
    // Colour from the sequence header, as ITU-T H.273 code points
    // (2 = unspecified for all three).
    int color_primaries;
    int transfer;
    int matrix;
    int full_range;
    int chroma_position;        ///< 0 unknown, 1 vertical (left), 2 colocated (top-left)
    // HDR metadata from metadata OBUs, when present.
    bool has_content_light;
    uint16_t max_content_light;
    uint16_t max_frame_average_light;
    bool has_mastering_display;
    uint16_t display_primaries[3][2]; ///< AV1 order R, G, B; 0.16 fixed point
    uint16_t white_point[2];          ///< 0.16 fixed point
    uint32_t max_luminance;           ///< 24.8 fixed point
    uint32_t min_luminance;           ///< 18.14 fixed point
    bool new_sequence;          ///< first picture of a new coded sequence
    void *handle;               ///< owns dav1d's picture; see mg_picture_release
} MGPicture;

/// MG_OK and a filled picture, MG_AGAIN if none is ready, or a negative error.
int mg_decoder_get_picture(MGDecoder *decoder, MGPicture *out);
void mg_picture_release(MGPicture *picture);

// Plane copies into a bi-planar CVPixelBuffer (Y plane + interleaved CbCr).
// Only 4:2:0 is supported; the caller checks `layout` first.

/// 8-bit 4:2:0 -> '420v'/'420f' (NV12).
void mg_copy_nv12(const MGPicture *picture,
                  uint8_t *y, size_t y_stride, uint8_t *uv, size_t uv_stride);
/// 10-bit 4:2:0 -> 'x420'/'xf20': 16-bit samples, value in the top 10 bits.
void mg_copy_x420(const MGPicture *picture,
                  uint8_t *y, size_t y_stride, uint8_t *uv, size_t uv_stride);

#ifdef __cplusplus
}
#endif

#endif
