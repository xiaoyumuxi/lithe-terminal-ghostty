// The checksums of a PNG file: from the system on macOS, from Wuffs elsewhere.
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __APPLE__
#include <zlib.h>
static inline uint32_t png_crc(const uint8_t *data, size_t len) { return (uint32_t)crc32(0, data, (uInt)len); }
static inline uint32_t png_adler(uint32_t sum, const uint8_t *data, size_t len) { return (uint32_t)adler32(sum, data, (uInt)len); }
#else
uint32_t png_crc(const uint8_t *data, size_t len);
uint32_t png_adler(uint32_t sum, const uint8_t *data, size_t len);
#endif
