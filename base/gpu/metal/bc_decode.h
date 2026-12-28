#pragma once

#include <stdbool.h>
#include <stdint.h>

// Software BC1-BC7 block decoder for iOS Metal (where BCn pixel formats are unavailable).
// AmdGpu::DataFormat numeric values for BC formats:
//   FormatBc1 = 35, FormatBc2 = 36, FormatBc3 = 37,
//   FormatBc4 = 38, FormatBc5 = 39, FormatBc6 = 40, FormatBc7 = 41.

uint32_t bc_decoded_bpp(uint32_t data_format);

void bc_decode_slice(uint32_t data_format, bool is_signed,
                     uint32_t width, uint32_t height,
                     const uint8_t *src, uint64_t src_row_bytes,
                     uint8_t *dst, uint64_t dst_row_bytes);
