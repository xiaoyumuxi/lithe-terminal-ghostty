// Decodes the PNG files that programs send. Everything else the library decodes itself.
#include "session.h"

#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

enum { MAX_SIDE = 10000 }; // the protocol's own limit

static bool decode(void *user, const GhosttyAllocator *allocator, const uint8_t *data, size_t len, GhosttySysImage *out) {
    (void)user;
    static const uint8_t signature[] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'};
    if (len < 33 || memcmp(data, signature, sizeof signature)) return false; // no other format may slip in
    // The size stands in the first chunk, so an enormous picture is refused before it is unpacked.
    uint32_t w = (uint32_t)data[16] << 24 | data[17] << 16 | data[18] << 8 | data[19];
    uint32_t h = (uint32_t)data[20] << 24 | data[21] << 16 | data[22] << 8 | data[23];
    if (!w || !h || w > MAX_SIDE || h > MAX_SIDE || (size_t)w * h * 4 > IMAGE_STORAGE) return false;
    @autoreleasepool {
        NSData *file = [NSData dataWithBytesNoCopy:(void *)data length:len freeWhenDone:NO];
        NSDictionary *options = @{(id)kCGImageSourceTypeIdentifierHint: @"public.png", (id)kCGImageSourceShouldCache: @NO};
        CGImageSourceRef source = CGImageSourceCreateWithData((CFDataRef)file, (CFDictionaryRef)options);
        CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, (CFDictionaryRef)options) : NULL;
        if (source) CFRelease(source);
        if (!image) return false;
        size_t size = (size_t)w * h * 4;
        uint8_t *pixels = CGImageGetWidth(image) == w && CGImageGetHeight(image) == h ? ghostty_alloc(allocator, size) : NULL;
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef context = NULL;
        if (pixels) {
            memset(pixels, 0, size);
            context = CGBitmapContextCreate(pixels, w, h, 8, (size_t)w * 4, space,
                                            (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        }
        if (context) {
            CGContextSetBlendMode(context, kCGBlendModeCopy);
            CGContextDrawImage(context, CGRectMake(0, 0, w, h), image);
            CGContextRelease(context);
            for (uint8_t *p = pixels; p < pixels + size; p += 4)
                for (int i = 0; p[3] && p[3] < 255 && i < 3; i++) p[i] = (uint8_t)MIN(255, (p[i] * 255 + p[3] / 2) / p[3]);
            *out = (GhosttySysImage){.width = w, .height = h, .data = pixels, .data_len = size};
        } else if (pixels) {
            ghostty_free(allocator, pixels, size);
        }
        CGColorSpaceRelease(space);
        CGImageRelease(image);
        return context != NULL;
    }
}

void image_setup(void) {
    static bool done;
    if (done) return; // one setting for the process, and all terminals live on the UI thread
    done = true;
    ghostty_sys_set(GHOSTTY_SYS_OPT_DECODE_PNG, (const void *)decode);
}
