#ifndef LUMEN_CODECS_SHIM_H
#define LUMEN_CODECS_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LumenImageHeader {
    uint32_t width;
    uint32_t height;
    uint8_t channels;
    uint8_t bit_depth;
    uint8_t has_alpha;
    uint8_t subsampling; /* TurboJPEG subsamp enum or 0 */
} LumenImageHeader;

/* Returns 0 on success, non-zero on error. */
int lumen_jpeg_probe(const uint8_t *data, size_t len, LumenImageHeader *out);
int lumen_jpeg_decode_rgba(const uint8_t *data, size_t len,
                           int target_num, int target_den,
                           int fast_dct,
                           uint8_t *out_rgba, size_t out_cap,
                           uint32_t *out_w, uint32_t *out_h);
int lumen_jpeg_scaled_dims(const uint8_t *data, size_t len,
                           int target_num, int target_den,
                           uint32_t *out_w, uint32_t *out_h);

int lumen_png_probe(const uint8_t *data, size_t len, LumenImageHeader *out);
int lumen_png_decode_rgba(const uint8_t *data, size_t len,
                          uint8_t *out_rgba, size_t out_cap,
                          uint32_t *out_w, uint32_t *out_h);

int lumen_webp_probe(const uint8_t *data, size_t len, LumenImageHeader *out);
int lumen_webp_decode_rgba(const uint8_t *data, size_t len,
                           uint8_t *out_rgba, size_t out_cap,
                           uint32_t *out_w, uint32_t *out_h);

#ifdef __cplusplus
}
#endif

#endif /* LUMEN_CODECS_SHIM_H */
