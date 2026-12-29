#include "codecs_shim.h"

#include <setjmp.h>
#include <stdlib.h>
#include <string.h>

#include <png.h>
#include <turbojpeg.h>
#include <webp/decode.h>

/* ---------------- JPEG (TurboJPEG API) ---------------- */

static int choose_scaling_factor(int target_num, int target_den,
                                 tjscalingfactor *chosen) {
    int nfactors = 0;
    tjscalingfactor *factors = tjGetScalingFactors(&nfactors);
    if (!factors || nfactors <= 0) return -1;

    double target_ratio = (target_den > 0) ? ((double)target_num / (double)target_den) : 1.0;
    double best_diff = 1e9;
    tjscalingfactor best = {1, 1};
    for (int i = 0; i < nfactors; i++) {
        double r = (double)factors[i].num / (double)factors[i].denom;
        double diff = r - target_ratio;
        if (diff < 0.0) diff = -diff;
        if (diff < best_diff) {
            best_diff = diff;
            best = factors[i];
        }
    }
    *chosen = best;
    return 0;
}

int lumen_jpeg_probe(const uint8_t *data, size_t len, LumenImageHeader *out) {
    if (!data || len == 0 || !out) return -1;
    tjhandle h = tjInitDecompress();
    if (!h) return -2;

    int w = 0, ht = 0, subsamp = 0, colorspace = 0;
    int rc = tjDecompressHeader3(h, data, (unsigned long)len, &w, &ht, &subsamp, &colorspace);
    tjDestroy(h);
    if (rc != 0 || w <= 0 || ht <= 0) return -3;

    out->width = (uint32_t)w;
    out->height = (uint32_t)ht;
    out->channels = (colorspace == TJCS_GRAY) ? 1 : 3;
    out->bit_depth = 8;
    out->has_alpha = 0;
    out->subsampling = (uint8_t)subsamp;
    return 0;
}

int lumen_jpeg_scaled_dims(const uint8_t *data, size_t len,
                           int target_num, int target_den,
                           uint32_t *out_w, uint32_t *out_h) {
    if (!data || len == 0 || !out_w || !out_h) return -1;
    tjhandle h = tjInitDecompress();
    if (!h) return -2;

    int w = 0, ht = 0, subsamp = 0, colorspace = 0;
    if (tjDecompressHeader3(h, data, (unsigned long)len, &w, &ht, &subsamp, &colorspace) != 0) {
        tjDestroy(h);
        return -3;
    }
    tjDestroy(h);
    if (w <= 0 || ht <= 0) return -4;

    tjscalingfactor sf = {1, 1};
    if (target_num > 0 && target_den > 0) {
        (void)choose_scaling_factor(target_num, target_den, &sf);
    }
    *out_w = (uint32_t)TJSCALED(w, sf);
    *out_h = (uint32_t)TJSCALED(ht, sf);
    return 0;
}

int lumen_jpeg_decode_rgba(const uint8_t *data, size_t len,
                           int target_num, int target_den,
                           int fast_dct,
                           uint8_t *out_rgba, size_t out_cap,
                           uint32_t *out_w, uint32_t *out_h) {
    if (!data || len == 0 || !out_rgba || !out_w || !out_h) return -1;
    tjhandle h = tjInitDecompress();
    if (!h) return -2;

    int w = 0, ht = 0, subsamp = 0, colorspace = 0;
    if (tjDecompressHeader3(h, data, (unsigned long)len, &w, &ht, &subsamp, &colorspace) != 0) {
        tjDestroy(h);
        return -3;
    }
    if (w <= 0 || ht <= 0) {
        tjDestroy(h);
        return -4;
    }

    tjscalingfactor sf = {1, 1};
    if (target_num > 0 && target_den > 0) {
        (void)choose_scaling_factor(target_num, target_den, &sf);
    }
    int sw = TJSCALED(w, sf);
    int sh = TJSCALED(ht, sf);
    if (sw <= 0 || sh <= 0) {
        tjDestroy(h);
        return -5;
    }
    size_t need = (size_t)sw * (size_t)sh * 4;
    if (out_cap < need) {
        tjDestroy(h);
        return -6;
    }

    int flags = fast_dct ? (TJFLAG_FASTDCT | TJFLAG_FASTUPSAMPLE) : TJFLAG_ACCURATEDCT;
    int rc = tjDecompress2(h, data, (unsigned long)len, out_rgba, sw, sw * 4, sh, TJPF_RGBA, flags);
    tjDestroy(h);
    if (rc != 0) return -7;

    *out_w = (uint32_t)sw;
    *out_h = (uint32_t)sh;
    return 0;
}

/* ---------------- PNG (libpng decode-only) ---------------- */

typedef struct PngMemReader {
    const uint8_t *data;
    size_t len;
    size_t pos;
} PngMemReader;

static void png_mem_read_cb(png_structp png_ptr, png_bytep dst, size_t count) {
    PngMemReader *r = (PngMemReader *)png_get_io_ptr(png_ptr);
    if (!r || r->pos + count > r->len) {
        png_error(png_ptr, "truncated PNG buffer");
        return;
    }
    memcpy(dst, r->data + r->pos, count);
    r->pos += count;
}

static void png_quiet_error(png_structp png_ptr, png_const_charp msg) {
    (void)msg;
    longjmp(png_jmpbuf(png_ptr), 1);
}

static void png_quiet_warn(png_structp png_ptr, png_const_charp msg) {
    (void)png_ptr;
    (void)msg;
}

int lumen_png_probe(const uint8_t *data, size_t len, LumenImageHeader *out) {
    if (!data || len < 24 || !out) return -1;
    if (png_sig_cmp(data, 0, 8) != 0) return -2;

    png_structp png_ptr = png_create_read_struct(PNG_LIBPNG_VER_STRING, NULL, png_quiet_error, png_quiet_warn);
    if (!png_ptr) return -3;
    png_infop info_ptr = png_create_info_struct(png_ptr);
    if (!info_ptr) {
        png_destroy_read_struct(&png_ptr, NULL, NULL);
        return -4;
    }
    if (setjmp(png_jmpbuf(png_ptr))) {
        png_destroy_read_struct(&png_ptr, &info_ptr, NULL);
        return -5;
    }

    PngMemReader reader = {data, len, 0};
    png_set_read_fn(png_ptr, &reader, png_mem_read_cb);
    png_read_info(png_ptr, info_ptr);

    png_uint_32 w = 0, h = 0;
    int bit_depth = 0, color_type = 0;
    png_get_IHDR(png_ptr, info_ptr, &w, &h, &bit_depth, &color_type, NULL, NULL, NULL);
    int has_trns = png_get_valid(png_ptr, info_ptr, PNG_INFO_tRNS) ? 1 : 0;

    out->width = (uint32_t)w;
    out->height = (uint32_t)h;
    out->bit_depth = (uint8_t)bit_depth;
    out->channels = (uint8_t)png_get_channels(png_ptr, info_ptr);
    out->has_alpha = ((color_type & PNG_COLOR_MASK_ALPHA) || has_trns) ? 1 : 0;
    out->subsampling = 0;

    png_destroy_read_struct(&png_ptr, &info_ptr, NULL);
    return 0;
}

int lumen_png_decode_rgba(const uint8_t *data, size_t len,
                          uint8_t *out_rgba, size_t out_cap,
                          uint32_t *out_w, uint32_t *out_h) {
    if (!data || len < 24 || !out_rgba || !out_w || !out_h) return -1;
    if (png_sig_cmp(data, 0, 8) != 0) return -2;

    png_structp png_ptr = png_create_read_struct(PNG_LIBPNG_VER_STRING, NULL, png_quiet_error, png_quiet_warn);
    if (!png_ptr) return -3;
    png_infop info_ptr = png_create_info_struct(png_ptr);
    if (!info_ptr) {
        png_destroy_read_struct(&png_ptr, NULL, NULL);
        return -4;
    }

    png_bytep *volatile rows = NULL;
    if (setjmp(png_jmpbuf(png_ptr))) {
        if (rows) free(rows);
        png_destroy_read_struct(&png_ptr, &info_ptr, NULL);
        return -5;
    }

    PngMemReader reader = {data, len, 0};
    png_set_read_fn(png_ptr, &reader, png_mem_read_cb);
    png_read_info(png_ptr, info_ptr);

    png_uint_32 w = 0, h = 0;
    int bit_depth = 0, color_type = 0;
    png_get_IHDR(png_ptr, info_ptr, &w, &h, &bit_depth, &color_type, NULL, NULL, NULL);
    if (w == 0 || h == 0) {
        png_destroy_read_struct(&png_ptr, &info_ptr, NULL);
        return -6;
    }
    size_t rowbytes = (size_t)w * 4;
    size_t need = rowbytes * (size_t)h;
    if (out_cap < need) {
        png_destroy_read_struct(&png_ptr, &info_ptr, NULL);
        return -7;
    }

    if (bit_depth == 16) png_set_strip_16(png_ptr);
    if (color_type == PNG_COLOR_TYPE_PALETTE) png_set_palette_to_rgb(png_ptr);
    if (color_type == PNG_COLOR_TYPE_GRAY && bit_depth < 8) png_set_expand_gray_1_2_4_to_8(png_ptr);
    if (png_get_valid(png_ptr, info_ptr, PNG_INFO_tRNS)) png_set_tRNS_to_alpha(png_ptr);
    if (color_type == PNG_COLOR_TYPE_GRAY || color_type == PNG_COLOR_TYPE_GRAY_ALPHA) {
        png_set_gray_to_rgb(png_ptr);
    }
    if ((color_type == PNG_COLOR_TYPE_RGB || color_type == PNG_COLOR_TYPE_GRAY || color_type == PNG_COLOR_TYPE_PALETTE) &&
        !png_get_valid(png_ptr, info_ptr, PNG_INFO_tRNS)) {
        png_set_filler(png_ptr, 0xFF, PNG_FILLER_AFTER);
    }
    png_set_interlace_handling(png_ptr);
    png_read_update_info(png_ptr, info_ptr);

    rows = (png_bytep *)malloc(sizeof(png_bytep) * (size_t)h);
    if (!rows) {
        png_destroy_read_struct(&png_ptr, &info_ptr, NULL);
        return -8;
    }
    for (png_uint_32 y = 0; y < h; y++) {
        rows[y] = out_rgba + (size_t)y * rowbytes;
    }
    png_read_image(png_ptr, rows);
    png_read_end(png_ptr, NULL);

    free(rows);
    png_destroy_read_struct(&png_ptr, &info_ptr, NULL);
    *out_w = (uint32_t)w;
    *out_h = (uint32_t)h;
    return 0;
}

/* ---------------- WebP (libwebp decode-only) ---------------- */

int lumen_webp_probe(const uint8_t *data, size_t len, LumenImageHeader *out) {
    if (!data || len < 16 || !out) return -1;
    WebPBitstreamFeatures feat;
    if (WebPGetFeatures(data, len, &feat) != VP8_STATUS_OK) return -2;
    if (feat.width <= 0 || feat.height <= 0) return -3;

    out->width = (uint32_t)feat.width;
    out->height = (uint32_t)feat.height;
    out->channels = feat.has_alpha ? 4 : 3;
    out->bit_depth = 8;
    out->has_alpha = feat.has_alpha ? 1 : 0;
    out->subsampling = (uint8_t)feat.format;
    return 0;
}

int lumen_webp_decode_rgba(const uint8_t *data, size_t len,
                           uint8_t *out_rgba, size_t out_cap,
                           uint32_t *out_w, uint32_t *out_h) {
    if (!data || len < 16 || !out_rgba || !out_w || !out_h) return -1;
    int w = 0, h = 0;
    if (!WebPGetInfo(data, len, &w, &h) || w <= 0 || h <= 0) return -2;
    size_t stride = (size_t)w * 4;
    size_t need = stride * (size_t)h;
    if (out_cap < need) return -3;
    if (!WebPDecodeRGBAInto(data, len, out_rgba, need, (int)stride)) return -4;

    *out_w = (uint32_t)w;
    *out_h = (uint32_t)h;
    return 0;
}
