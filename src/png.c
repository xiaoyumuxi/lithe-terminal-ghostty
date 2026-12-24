// Decodes the PNG files that programs send, with the decoder Ghostty itself uses. macOS has its own, see image.m.
#ifndef __APPLE__
#include "session.h"

// Only the declarations: libghostty-vt is built with this version, so its code is in there.
#include "wuffs-v0.4.c"

#include "png.h"

enum { MAX_SIDE = 10000 }; // the protocol's own limit

uint32_t png_crc(const uint8_t *data, size_t len) {
    wuffs_crc32__ieee_hasher *hasher = wuffs_crc32__ieee_hasher__alloc();
    uint32_t sum = hasher ? wuffs_crc32__ieee_hasher__update_u32(hasher, wuffs_base__make_slice_u8((uint8_t *)data, len)) : 0;
    free(hasher);
    return sum;
}

uint32_t png_adler(uint32_t sum, const uint8_t *data, size_t len) {
    uint32_t a = sum & 0xffff, b = sum >> 16;
    while (len) {
        size_t n = len < 5552 ? len : 5552; // as many as fit into 32 bits before the division
        len -= n;
        for (; n--; b += a) a += *data++;
        a %= 65521;
        b %= 65521;
    }
    return b << 16 | a;
}

static bool decode_with(wuffs_png__decoder *decoder, const GhosttyAllocator *allocator, const uint8_t *data, size_t len, GhosttySysImage *out) {
    wuffs_base__io_buffer source = wuffs_base__ptr_u8__reader((uint8_t *)data, len, true);
    wuffs_base__image_config config;
    if (wuffs_png__decoder__decode_image_config(decoder, &config, &source).repr) return false;
    uint32_t w = wuffs_base__pixel_config__width(&config.pixcfg), h = wuffs_base__pixel_config__height(&config.pixcfg);
    // An enormous picture is refused before it is unpacked.
    if (!w || !h || w > MAX_SIDE || h > MAX_SIDE || (size_t)w * h * 4 > IMAGE_STORAGE) return false;
    wuffs_base__pixel_config__set(&config.pixcfg, WUFFS_BASE__PIXEL_FORMAT__RGBA_NONPREMUL, WUFFS_BASE__PIXEL_SUBSAMPLING__NONE, w, h);
    size_t size = (size_t)w * h * 4, room = (size_t)wuffs_png__decoder__workbuf_len(decoder).max_incl;
    uint8_t *work = malloc(room ? room : 1), *pixels = work ? ghostty_alloc(allocator, size) : NULL;
    wuffs_base__pixel_buffer to;
    bool good = pixels && !wuffs_base__pixel_buffer__set_from_slice(&to, &config.pixcfg, wuffs_base__make_slice_u8(pixels, size)).repr &&
        !wuffs_png__decoder__decode_frame(decoder, &to, &source, WUFFS_BASE__PIXEL_BLEND__SRC, wuffs_base__make_slice_u8(work, room), NULL).repr;
    if (good) *out = (GhosttySysImage){.width = w, .height = h, .data = pixels, .data_len = size};
    else if (pixels) ghostty_free(allocator, pixels, size);
    free(work);
    return good;
}

static bool decode(void *user, const GhosttyAllocator *allocator, const uint8_t *data, size_t len, GhosttySysImage *out) {
    (void)user;
    wuffs_png__decoder *decoder = wuffs_png__decoder__alloc();
    bool good = decoder && decode_with(decoder, allocator, data, len, out);
    free(decoder);
    return good;
}

void image_setup(void) {
    static bool done;
    if (done) return; // one setting for the process, and all terminals live on the UI thread
    done = true;
    ghostty_sys_set(GHOSTTY_SYS_OPT_DECODE_PNG, (const void *)decode);
}
#endif
