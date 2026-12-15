// Compares the shim's transcribed dav1d ABI (Sources/CDav1dShim/dav1d_abi.h)
// with the real dav1d headers, field by field. Build and run:
//   clang -I/opt/homebrew/opt/dav1d/include -ISources/CDav1dShim \
//         tools/dav1d-layoutcheck.c -o /tmp/dav1d-layoutcheck && /tmp/dav1d-layoutcheck
// Any mismatch fails at compile time (static assert) and names the field.

#include <dav1d/dav1d.h>
#include "dav1d_abi.h"
#include <stdio.h>

#define SAME_SIZE(ours, theirs) \
    _Static_assert(sizeof(ours) == sizeof(theirs), #theirs " size")
#define SAME_FIELD(ours, theirs, field) \
    _Static_assert(offsetof(ours, field) == offsetof(theirs, field), #theirs "." #field " offset"); \
    _Static_assert(sizeof(((ours *)0)->field) == sizeof(((theirs *)0)->field), #theirs "." #field " size")

SAME_SIZE(MGD_DataProps, Dav1dDataProps);
SAME_FIELD(MGD_DataProps, Dav1dDataProps, timestamp);
SAME_FIELD(MGD_DataProps, Dav1dDataProps, duration);
SAME_FIELD(MGD_DataProps, Dav1dDataProps, offset);
SAME_FIELD(MGD_DataProps, Dav1dDataProps, size);
SAME_FIELD(MGD_DataProps, Dav1dDataProps, user_data);

SAME_SIZE(MGD_Data, Dav1dData);
SAME_FIELD(MGD_Data, Dav1dData, data);
SAME_FIELD(MGD_Data, Dav1dData, sz);
SAME_FIELD(MGD_Data, Dav1dData, ref);
SAME_FIELD(MGD_Data, Dav1dData, m);

SAME_SIZE(MGD_PictureParameters, Dav1dPictureParameters);
SAME_FIELD(MGD_PictureParameters, Dav1dPictureParameters, w);
SAME_FIELD(MGD_PictureParameters, Dav1dPictureParameters, h);
SAME_FIELD(MGD_PictureParameters, Dav1dPictureParameters, layout);
SAME_FIELD(MGD_PictureParameters, Dav1dPictureParameters, bpc);

SAME_SIZE(MGD_Picture, Dav1dPicture);
SAME_FIELD(MGD_Picture, Dav1dPicture, seq_hdr);
SAME_FIELD(MGD_Picture, Dav1dPicture, frame_hdr);
SAME_FIELD(MGD_Picture, Dav1dPicture, data);
SAME_FIELD(MGD_Picture, Dav1dPicture, stride);
SAME_FIELD(MGD_Picture, Dav1dPicture, p);
SAME_FIELD(MGD_Picture, Dav1dPicture, m);
SAME_FIELD(MGD_Picture, Dav1dPicture, content_light);
SAME_FIELD(MGD_Picture, Dav1dPicture, mastering_display);
SAME_FIELD(MGD_Picture, Dav1dPicture, itut_t35);
SAME_FIELD(MGD_Picture, Dav1dPicture, n_itut_t35);
SAME_FIELD(MGD_Picture, Dav1dPicture, reserved);
SAME_FIELD(MGD_Picture, Dav1dPicture, frame_hdr_ref);
SAME_FIELD(MGD_Picture, Dav1dPicture, seq_hdr_ref);
SAME_FIELD(MGD_Picture, Dav1dPicture, content_light_ref);
SAME_FIELD(MGD_Picture, Dav1dPicture, mastering_display_ref);
SAME_FIELD(MGD_Picture, Dav1dPicture, itut_t35_ref);
SAME_FIELD(MGD_Picture, Dav1dPicture, reserved_ref);
SAME_FIELD(MGD_Picture, Dav1dPicture, ref);
SAME_FIELD(MGD_Picture, Dav1dPicture, allocator_data);

SAME_SIZE(MGD_PicAllocator, Dav1dPicAllocator);
SAME_SIZE(MGD_Logger, Dav1dLogger);

SAME_SIZE(MGD_Settings, Dav1dSettings);
SAME_FIELD(MGD_Settings, Dav1dSettings, n_threads);
SAME_FIELD(MGD_Settings, Dav1dSettings, max_frame_delay);
SAME_FIELD(MGD_Settings, Dav1dSettings, apply_grain);
SAME_FIELD(MGD_Settings, Dav1dSettings, operating_point);
SAME_FIELD(MGD_Settings, Dav1dSettings, all_layers);
SAME_FIELD(MGD_Settings, Dav1dSettings, frame_size_limit);
SAME_FIELD(MGD_Settings, Dav1dSettings, allocator);
SAME_FIELD(MGD_Settings, Dav1dSettings, logger);
SAME_FIELD(MGD_Settings, Dav1dSettings, strict_std_compliance);
SAME_FIELD(MGD_Settings, Dav1dSettings, output_invisible_frames);
SAME_FIELD(MGD_Settings, Dav1dSettings, inloop_filters);
SAME_FIELD(MGD_Settings, Dav1dSettings, decode_frame_type);
SAME_FIELD(MGD_Settings, Dav1dSettings, reserved);

// Prefix structs: every field we declare sits where the real one does.
SAME_FIELD(MGD_SequenceHeaderPrefix, Dav1dSequenceHeader, profile);
SAME_FIELD(MGD_SequenceHeaderPrefix, Dav1dSequenceHeader, max_width);
SAME_FIELD(MGD_SequenceHeaderPrefix, Dav1dSequenceHeader, max_height);
SAME_FIELD(MGD_SequenceHeaderPrefix, Dav1dSequenceHeader, layout);
SAME_FIELD(MGD_SequenceHeaderPrefix, Dav1dSequenceHeader, pri);
SAME_FIELD(MGD_SequenceHeaderPrefix, Dav1dSequenceHeader, trc);
SAME_FIELD(MGD_SequenceHeaderPrefix, Dav1dSequenceHeader, mtrx);
SAME_FIELD(MGD_SequenceHeaderPrefix, Dav1dSequenceHeader, chr);
SAME_FIELD(MGD_SequenceHeaderPrefix, Dav1dSequenceHeader, hbd);
SAME_FIELD(MGD_SequenceHeaderPrefix, Dav1dSequenceHeader, color_range);

SAME_SIZE(MGD_ContentLightLevel, Dav1dContentLightLevel);
SAME_FIELD(MGD_ContentLightLevel, Dav1dContentLightLevel, max_content_light_level);
SAME_FIELD(MGD_ContentLightLevel, Dav1dContentLightLevel, max_frame_average_light_level);
SAME_SIZE(MGD_MasteringDisplay, Dav1dMasteringDisplay);
SAME_FIELD(MGD_MasteringDisplay, Dav1dMasteringDisplay, primaries);
SAME_FIELD(MGD_MasteringDisplay, Dav1dMasteringDisplay, white_point);
SAME_FIELD(MGD_MasteringDisplay, Dav1dMasteringDisplay, max_luminance);
SAME_FIELD(MGD_MasteringDisplay, Dav1dMasteringDisplay, min_luminance);

// Enum values the shim relies on.
_Static_assert(DAV1D_ERR(EAGAIN) == MGD_ERR(EAGAIN), "EAGAIN");
_Static_assert(DAV1D_EVENT_FLAG_NEW_SEQUENCE == MGD_EVENT_FLAG_NEW_SEQUENCE, "event flag");
_Static_assert(DAV1D_API_VERSION_MAJOR == MGD_API_MAJOR_EXPECTED, "API major");
_Static_assert(sizeof(enum Dav1dPixelLayout) == sizeof(int), "enum size");
_Static_assert(sizeof(enum Dav1dDecodeFrameType) == sizeof(int), "enum size");
_Static_assert(DAV1D_PIXEL_LAYOUT_I420 == 1, "I420");

int main(void) {
    printf("dav1d ABI layout matches (Picture %zu, Settings %zu, Data %zu bytes)\n",
           sizeof(Dav1dPicture), sizeof(Dav1dSettings), sizeof(Dav1dData));
    return 0;
}
