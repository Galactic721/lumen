#ifndef LUMEN_WL_GL_SHIM_H
#define LUMEN_WL_GL_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LumenWl LumenWl;
typedef struct LumenGl LumenGl;

typedef struct LumenWlCallbacks {
    void *ctx;
    void (*on_resize)(void *ctx, int32_t width, int32_t height);
    void (*on_close)(void *ctx);
    void (*on_key)(void *ctx, uint32_t keysym, int shift, int pressed, int repeats);
    void (*on_scroll)(void *ctx, float dy, float cursor_x, float cursor_y);
    void (*on_drag_pan)(void *ctx, float dx, float dy);
    void (*on_pinch_zoom)(void *ctx, float scale_delta, float cursor_x, float cursor_y);
    void (*on_pointer_pos)(void *ctx, float cursor_x, float cursor_y);
    void (*on_pointer_button)(void *ctx, uint32_t button, int pressed, float cursor_x, float cursor_y);
    void (*on_repeat_info)(void *ctx, int32_t rate_hz, int32_t delay_ms);
} LumenWlCallbacks;

LumenWl *lumen_wl_create(uint32_t width, uint32_t height, const char *title, LumenWlCallbacks cbs);
void lumen_wl_destroy(LumenWl *wl);
int lumen_wl_fd(LumenWl *wl);
int32_t lumen_wl_buffer_width(LumenWl *wl);
int32_t lumen_wl_buffer_height(LumenWl *wl);
int32_t lumen_wl_width(LumenWl *wl);
int32_t lumen_wl_height(LumenWl *wl);
float lumen_wl_scale(LumenWl *wl);
void lumen_wl_sync_egl_size(LumenWl *wl);
void lumen_wl_set_title(LumenWl *wl, const char *title);
void lumen_wl_toggle_fullscreen(LumenWl *wl);
void lumen_wl_copy_clipboard(LumenWl *wl, const uint8_t *data, size_t len);
void lumen_wl_flush(LumenWl *wl);
int lumen_wl_dispatch(LumenWl *wl, int has_input);

typedef struct LumenTileRect {
    uint32_t x;
    uint32_t y;
    uint32_t w;
    uint32_t h;
} LumenTileRect;

typedef struct LumenUiVertex {
    float x, y;
    float u, v;
    float r, g, b, a;
} LumenUiVertex;

LumenGl *lumen_gl_create(LumenWl *wl, const uint8_t *sdf_atlas, uint32_t atlas_w, uint32_t atlas_h);
void lumen_gl_destroy(LumenGl *gl);
uint32_t lumen_gl_max_tex_size(LumenGl *gl);
void lumen_gl_clear_tiles(LumenGl *gl);
int lumen_gl_upload_tile(LumenGl *gl, const uint8_t *pixels, uint32_t img_w, uint32_t img_h,
                         LumenTileRect rect, int is_tiled);
void lumen_gl_render(LumenGl *gl,
                     int32_t win_w, int32_t win_h, float scale_factor,
                     int32_t backdrop_mode,
                     uint32_t img_w, uint32_t img_h,
                     float pan_x, float pan_y, float zoom_scale,
                     const float uv_mat[4],
                     const LumenUiVertex *rects, size_t rect_count,
                     const LumenUiVertex *text_verts, size_t text_count);

#ifdef __cplusplus
}
#endif

#endif /* LUMEN_WL_GL_SHIM_H */
