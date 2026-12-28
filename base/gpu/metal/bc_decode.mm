#include "bc_decode.h"

#if HOST_IOS

#include <algorithm>
#include <stdint.h>
#include <string.h>

#define BCDEC_IMPLEMENTATION
#define BCDEC_STATIC
#define BCDEC_BC4BC5_PRECISE
#include "../../third_party/bcdec/bcdec.h"

namespace {

enum {
    FMT_BC1 = 35,
    FMT_BC2 = 36,
    FMT_BC3 = 37,
    FMT_BC4 = 38,
    FMT_BC5 = 39,
    FMT_BC6 = 40,
    FMT_BC7 = 41,
};

} // namespace

uint32_t bc_decoded_bpp(uint32_t data_format) {
    switch (data_format) {
    case FMT_BC4: return 1;
    case FMT_BC5: return 2;
    case FMT_BC6: return 8;
    default: return 4;
    }
}

void bc_decode_slice(uint32_t data_format, bool is_signed,
                     uint32_t width, uint32_t height,
                     const uint8_t *src, uint64_t src_row_bytes,
                     uint8_t *dst, uint64_t dst_row_bytes) {
    const uint32_t bw = (width + 3u) >> 2;
    const uint32_t bh = (height + 3u) >> 2;
    const uint32_t block_bytes = (data_format == FMT_BC1 || data_format == FMT_BC4) ? 8u : 16u;
    const int sgn = is_signed ? 1 : 0;

    for (uint32_t by = 0; by < bh; ++by) {
        const uint8_t *row_src = src + by * src_row_bytes;
        const uint32_t py0 = by << 2;
        const uint32_t max_y = std::min(4u, height - py0);

        for (uint32_t bx = 0; bx < bw; ++bx) {
            const uint8_t *blk = row_src + bx * block_bytes;
            const uint32_t px0 = bx << 2;
            const uint32_t max_x = std::min(4u, width - px0);
            const bool full = (max_x == 4u && max_y == 4u);

            if (data_format == FMT_BC4) {
                if (full) {
                    bcdec_bc4(blk, dst + py0 * dst_row_bytes + px0, (int)dst_row_bytes, sgn);
                } else {
                    uint8_t tmp[16];
                    bcdec_bc4(blk, tmp, 4, sgn);
                    for (uint32_t y = 0; y < max_y; ++y)
                        memcpy(dst + (py0 + y) * dst_row_bytes + px0, tmp + y * 4, max_x);
                }
            } else if (data_format == FMT_BC5) {
                if (full) {
                    bcdec_bc5(blk, dst + py0 * dst_row_bytes + px0 * 2, (int)dst_row_bytes, sgn);
                } else {
                    uint8_t tmp[32];
                    bcdec_bc5(blk, tmp, 8, sgn);
                    for (uint32_t y = 0; y < max_y; ++y)
                        memcpy(dst + (py0 + y) * dst_row_bytes + px0 * 2, tmp + y * 8, max_x * 2);
                }
            } else if (data_format == FMT_BC6) {
                // bcdec_bc6h_half outputs RGB16F (3 uint16_t per pixel, pitch in uint16_t units).
                // Expand to RGBA16F (A = 0x3C00 = 1.0h) for Metal MTLPixelFormatRGBA16Float.
                uint16_t rgb[16 * 3];
                bcdec_bc6h_half(blk, rgb, 4 * 3, sgn);
                for (uint32_t y = 0; y < max_y; ++y) {
                    uint16_t *line = (uint16_t *)(dst + (py0 + y) * dst_row_bytes + px0 * 8);
                    for (uint32_t x = 0; x < max_x; ++x) {
                        const uint16_t *s = &rgb[(y * 4 + x) * 3];
                        line[x * 4 + 0] = s[0];
                        line[x * 4 + 1] = s[1];
                        line[x * 4 + 2] = s[2];
                        line[x * 4 + 3] = 0x3C00u;
                    }
                }
            } else {
                if (full) {
                    uint8_t *out_ptr = dst + py0 * dst_row_bytes + px0 * 4;
                    if (data_format == FMT_BC1) bcdec_bc1(blk, out_ptr, (int)dst_row_bytes);
                    else if (data_format == FMT_BC2) bcdec_bc2(blk, out_ptr, (int)dst_row_bytes);
                    else if (data_format == FMT_BC3) bcdec_bc3(blk, out_ptr, (int)dst_row_bytes);
                    else bcdec_bc7(blk, out_ptr, (int)dst_row_bytes);
                } else {
                    uint8_t tmp[64];
                    if (data_format == FMT_BC1) bcdec_bc1(blk, tmp, 16);
                    else if (data_format == FMT_BC2) bcdec_bc2(blk, tmp, 16);
                    else if (data_format == FMT_BC3) bcdec_bc3(blk, tmp, 16);
                    else bcdec_bc7(blk, tmp, 16);
                    for (uint32_t y = 0; y < max_y; ++y)
                        memcpy(dst + (py0 + y) * dst_row_bytes + px0 * 4, tmp + y * 16, max_x * 4);
                }
            }
        }
    }
}

#endif
