// Private copy of the parts of the dav1d public ABI (API major version 7,
// dav1d 1.x) that the shim touches. Nothing here is visible to Swift.
//
// Why a copy instead of #include <dav1d/dav1d.h>: the app loads the library at
// run time (dlopen), so it must build on a machine without dav1d's headers.
// The structs below are transcribed from dav1d 1.5.3's include/dav1d/*.h
// (BSD-2-Clause, (c) VideoLAN and dav1d authors). Field order and types are
// kept exactly; tools/dav1d-layoutcheck.c compares every offset and size used here
// against the real headers, and the static asserts at the bottom pin the
// sizes for arm64.
//
// Only structs that cross the library boundary *by value into our memory*
// must be complete (Settings, Data, DataProps, Picture). Structs that dav1d
// owns and we only read through a pointer (sequence header, HDR metadata)
// are declared as prefixes: just the leading fields we read.

#ifndef MG_DAV1D_ABI_H
#define MG_DAV1D_ABI_H

#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>
#include <errno.h>

#define MGD_ERR(e) (-(e))           // DAV1D_ERR on POSIX: negated errno
#define MGD_API_MAJOR_EXPECTED 7    // DAV1D_API_VERSION_MAJOR this file matches

struct Dav1dRef;                    // opaque in the public API
typedef struct Dav1dContext Dav1dContext;

// common.h
typedef struct MGD_UserData {
    const uint8_t *data;
    struct Dav1dRef *ref;
} MGD_UserData;

typedef struct MGD_DataProps {
    int64_t timestamp;              // container timestamp, INT64_MIN if unknown
    int64_t duration;
    int64_t offset;
    size_t size;
    MGD_UserData user_data;
} MGD_DataProps;

// data.h
typedef struct MGD_Data {
    const uint8_t *data;
    size_t sz;
    struct Dav1dRef *ref;
    MGD_DataProps m;
} MGD_Data;

// headers.h, prefix only (dav1d owns it; we read these fields).
typedef struct MGD_SequenceHeaderPrefix {
    uint8_t profile;
    int max_width, max_height;
    int layout;                     // enum Dav1dPixelLayout
    int pri;                        // enum Dav1dColorPrimaries (H.273 code points)
    int trc;                        // enum Dav1dTransferCharacteristics
    int mtrx;                       // enum Dav1dMatrixCoefficients
    int chr;                        // enum Dav1dChromaSamplePosition
    uint8_t hbd;                    // 0, 1, 2 = 8, 10, 12 bits
    uint8_t color_range;            // 1 = full ("JPEG") range
} MGD_SequenceHeaderPrefix;

typedef struct MGD_ContentLightLevel {
    uint16_t max_content_light_level;
    uint16_t max_frame_average_light_level;
} MGD_ContentLightLevel;

typedef struct MGD_MasteringDisplay {
    uint16_t primaries[3][2];       // 0.16 fixed point, order R, G, B
    uint16_t white_point[2];        // 0.16 fixed point
    uint32_t max_luminance;         // 24.8 fixed point, cd/m2
    uint32_t min_luminance;         // 18.14 fixed point, cd/m2
} MGD_MasteringDisplay;

// picture.h
typedef struct MGD_PictureParameters {
    int w, h;
    int layout;                     // enum Dav1dPixelLayout
    int bpc;                        // 8 or 10 (12 for profile 2)
} MGD_PictureParameters;

typedef struct MGD_Picture {
    MGD_SequenceHeaderPrefix *seq_hdr;
    void *frame_hdr;
    void *data[3];
    ptrdiff_t stride[2];
    MGD_PictureParameters p;
    MGD_DataProps m;
    MGD_ContentLightLevel *content_light;
    MGD_MasteringDisplay *mastering_display;
    void *itut_t35;
    size_t n_itut_t35;
    uintptr_t reserved[4];
    struct Dav1dRef *frame_hdr_ref;
    struct Dav1dRef *seq_hdr_ref;
    struct Dav1dRef *content_light_ref;
    struct Dav1dRef *mastering_display_ref;
    struct Dav1dRef *itut_t35_ref;
    uintptr_t reserved_ref[4];
    struct Dav1dRef *ref;
    void *allocator_data;
} MGD_Picture;

typedef struct MGD_PicAllocator {
    void *cookie;
    int (*alloc_picture_callback)(MGD_Picture *pic, void *cookie);
    void (*release_picture_callback)(MGD_Picture *pic, void *cookie);
} MGD_PicAllocator;

// dav1d.h
typedef struct MGD_Logger {
    void *cookie;
    void (*callback)(void *cookie, const char *format, va_list ap);
} MGD_Logger;

typedef struct MGD_Settings {
    int n_threads;                  // 0 = number of logical cores
    int max_frame_delay;            // 0 = ceil(sqrt(n_threads))
    int apply_grain;
    int operating_point;
    int all_layers;
    unsigned frame_size_limit;
    MGD_PicAllocator allocator;
    MGD_Logger logger;
    int strict_std_compliance;
    int output_invisible_frames;
    int inloop_filters;             // enum Dav1dInloopFilterType
    int decode_frame_type;          // enum Dav1dDecodeFrameType
    uint8_t reserved[16];
} MGD_Settings;

#define MGD_EVENT_FLAG_NEW_SEQUENCE 1

// Sizes on arm64/x86_64 (LP64). A mismatch here means this file drifted from
// the headers it was transcribed from; tools/dav1d-layoutcheck.c says where.
_Static_assert(sizeof(MGD_DataProps) == 48, "Dav1dDataProps size");
_Static_assert(sizeof(MGD_Data) == 72, "Dav1dData size");
_Static_assert(sizeof(MGD_Picture) == 272, "Dav1dPicture size");
_Static_assert(sizeof(MGD_Settings) == 96, "Dav1dSettings size");
_Static_assert(offsetof(MGD_Picture, p) == 56, "Dav1dPicture.p offset");
_Static_assert(offsetof(MGD_Picture, m) == 72, "Dav1dPicture.m offset");
_Static_assert(offsetof(MGD_Picture, content_light) == 120, "Dav1dPicture.content_light offset");
_Static_assert(offsetof(MGD_SequenceHeaderPrefix, color_range) == 33, "Dav1dSequenceHeader.color_range offset");

#endif
