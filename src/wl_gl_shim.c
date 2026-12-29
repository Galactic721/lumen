#include "wl_gl_shim.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include <EGL/egl.h>
#include <GLES3/gl3.h>
#include <wayland-client.h>
#include <wayland-egl.h>
#include <xkbcommon/xkbcommon.h>

#include "xdg-shell-client-protocol.h"

#ifdef LUMEN_HAS_VIEWPORTER
#include "viewporter-client-protocol.h"
#endif

#ifdef LUMEN_HAS_FRACTIONAL_SCALE
#include "fractional-scale-v1-client-protocol.h"
#endif

#ifdef LUMEN_HAS_XDG_DECORATION
#include "xdg-decoration-unstable-v1-client-protocol.h"
#endif

#ifdef LUMEN_HAS_POINTER_GESTURES
#include "pointer-gestures-unstable-v1-client-protocol.h"
#endif

/* ======================================================================
 * Wayland Client
 * ====================================================================== */

struct LumenWl {
    LumenWlCallbacks cbs;
    struct wl_display *display;
    struct wl_registry *registry;
    struct wl_compositor *compositor;
    struct wl_seat *seat;
    struct wl_data_device_manager *data_dev_mgr;
    struct wl_data_device *data_dev;
    struct wl_data_source *data_src;
    struct xdg_wm_base *wm_base;

#ifdef LUMEN_HAS_VIEWPORTER
    struct wp_viewporter *viewporter;
    struct wp_viewport *viewport;
#endif
#ifdef LUMEN_HAS_FRACTIONAL_SCALE
    struct wp_fractional_scale_manager_v1 *frac_scale_mgr;
    struct wp_fractional_scale_v1 *frac_scale;
#endif
#ifdef LUMEN_HAS_XDG_DECORATION
    struct zxdg_decoration_manager_v1 *decor_mgr;
    struct zxdg_toplevel_decoration_v1 *toplevel_decor;
#endif
#ifdef LUMEN_HAS_POINTER_GESTURES
    struct zwp_pointer_gestures_v1 *ptr_gestures;
    struct zwp_pointer_gesture_pinch_v1 *pinch_gesture;
#endif

    struct wl_surface *surface;
    struct xdg_surface *xdg_surface;
    struct xdg_toplevel *xdg_toplevel;
    struct wl_egl_window *egl_window;

    struct wl_keyboard *keyboard;
    struct wl_pointer *pointer;
    struct xkb_context *xkb_ctx;
    struct xkb_keymap *xkb_keymap;
    struct xkb_state *xkb_state;

    int32_t width;
    int32_t height;
    float scale_factor;
    int configured;
    int fullscreen;
    float cursor_x;
    float cursor_y;
    int left_down;
    float last_pinch_scale;
    uint32_t last_serial;

    uint8_t *clipboard_data;
    size_t clipboard_len;
};

static void on_wm_ping(void *data, struct xdg_wm_base *wm, uint32_t serial) {
    (void)data;
    xdg_wm_base_pong(wm, serial);
}
static const struct xdg_wm_base_listener wm_base_listener = { .ping = on_wm_ping };

static void on_xdg_surface_configure(void *data, struct xdg_surface *xs, uint32_t serial) {
    LumenWl *wl = (LumenWl *)data;
    xdg_surface_ack_configure(xs, serial);
    wl->configured = 1;
    lumen_wl_sync_egl_size(wl);
}
static const struct xdg_surface_listener xdg_surface_listener = { .configure = on_xdg_surface_configure };

static void on_toplevel_configure(void *data, struct xdg_toplevel *tl, int32_t w, int32_t h, struct wl_array *states) {
    (void)tl; (void)states;
    LumenWl *wl = (LumenWl *)data;
    if (w > 0 && h > 0) {
        wl->width = w;
        wl->height = h;
        if (wl->cbs.on_resize) wl->cbs.on_resize(wl->cbs.ctx, w, h);
    }
}
static void on_toplevel_close(void *data, struct xdg_toplevel *tl) {
    (void)tl;
    LumenWl *wl = (LumenWl *)data;
    if (wl->cbs.on_close) wl->cbs.on_close(wl->cbs.ctx);
}
#ifdef XDG_TOPLEVEL_CONFIGURE_BOUNDS_SINCE_VERSION
static void on_toplevel_configure_bounds(void *data, struct xdg_toplevel *tl, int32_t w, int32_t h) {
    (void)data; (void)tl; (void)w; (void)h;
}
#endif
#ifdef XDG_TOPLEVEL_WM_CAPABILITIES_SINCE_VERSION
static void on_toplevel_wm_capabilities(void *data, struct xdg_toplevel *tl, struct wl_array *caps) {
    (void)data; (void)tl; (void)caps;
}
#endif
static const struct xdg_toplevel_listener toplevel_listener = {
    .configure = on_toplevel_configure,
    .close = on_toplevel_close,
#ifdef XDG_TOPLEVEL_CONFIGURE_BOUNDS_SINCE_VERSION
    .configure_bounds = on_toplevel_configure_bounds,
#endif
#ifdef XDG_TOPLEVEL_WM_CAPABILITIES_SINCE_VERSION
    .wm_capabilities = on_toplevel_wm_capabilities,
#endif
};

#ifdef LUMEN_HAS_XDG_DECORATION
static void on_toplevel_decor_configure(void *data, struct zxdg_toplevel_decoration_v1 *td, uint32_t mode) {
    (void)data; (void)td; (void)mode;
}
static const struct zxdg_toplevel_decoration_v1_listener toplevel_decor_listener = {
    .configure = on_toplevel_decor_configure,
};
#endif

#ifdef LUMEN_HAS_FRACTIONAL_SCALE
static void on_preferred_scale(void *data, struct wp_fractional_scale_v1 *fs, uint32_t scale_120) {
    (void)fs;
    LumenWl *wl = (LumenWl *)data;
    if (scale_120 > 0) {
        wl->scale_factor = (float)scale_120 / 120.0f;
        lumen_wl_sync_egl_size(wl);
        if (wl->cbs.on_resize) wl->cbs.on_resize(wl->cbs.ctx, wl->width, wl->height);
    }
}
static const struct wp_fractional_scale_v1_listener frac_scale_listener = { .preferred_scale = on_preferred_scale };
#endif

static void on_keymap(void *data, struct wl_keyboard *kb, uint32_t fmt, int32_t fd, uint32_t size) {
    (void)kb;
    LumenWl *wl = (LumenWl *)data;
    if (fmt != WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 || size == 0) {
        close(fd);
        return;
    }
    char *map = (char *)mmap(NULL, size, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (map == MAP_FAILED) return;
    struct xkb_keymap *km = xkb_keymap_new_from_string(wl->xkb_ctx, map, XKB_KEYMAP_FORMAT_TEXT_V1, XKB_KEYMAP_COMPILE_NO_FLAGS);
    munmap(map, size);
    if (!km) return;
    struct xkb_state *st = xkb_state_new(km);
    if (!st) {
        xkb_keymap_unref(km);
        return;
    }
    if (wl->xkb_state) xkb_state_unref(wl->xkb_state);
    if (wl->xkb_keymap) xkb_keymap_unref(wl->xkb_keymap);
    wl->xkb_keymap = km;
    wl->xkb_state = st;
}
static void on_kb_enter(void *d, struct wl_keyboard *kb, uint32_t s, struct wl_surface *sf, struct wl_array *k) {
    (void)d; (void)kb; (void)s; (void)sf; (void)k;
}
static void on_kb_leave(void *data, struct wl_keyboard *kb, uint32_t s, struct wl_surface *sf) {
    (void)kb; (void)s; (void)sf;
    LumenWl *wl = (LumenWl *)data;
    if (wl->cbs.on_key) wl->cbs.on_key(wl->cbs.ctx, 0, 0, 0, 0);
}
static void on_kb_key(void *data, struct wl_keyboard *kb, uint32_t serial, uint32_t time, uint32_t key, uint32_t state) {
    (void)kb; (void)time;
    LumenWl *wl = (LumenWl *)data;
    wl->last_serial = serial;
    if (!wl->xkb_state) return;
    uint32_t kc = key + 8;
    uint32_t sym = xkb_state_key_get_one_sym(wl->xkb_state, kc);
    int shift = xkb_state_mod_name_is_active(wl->xkb_state, XKB_MOD_NAME_SHIFT, XKB_STATE_MODS_EFFECTIVE) > 0;
    int repeats = wl->xkb_keymap ? xkb_keymap_key_repeats(wl->xkb_keymap, kc) : 0;
    if (wl->cbs.on_key) {
        wl->cbs.on_key(wl->cbs.ctx, sym, shift, state == WL_KEYBOARD_KEY_STATE_PRESSED ? 1 : 0, repeats);
    }
}
static void on_kb_mods(void *data, struct wl_keyboard *kb, uint32_t s, uint32_t dep, uint32_t lat, uint32_t loc, uint32_t grp) {
    (void)kb; (void)s;
    LumenWl *wl = (LumenWl *)data;
    if (wl->xkb_state) xkb_state_update_mask(wl->xkb_state, dep, lat, loc, 0, 0, grp);
}
static void on_kb_repeat(void *data, struct wl_keyboard *kb, int32_t rate, int32_t delay) {
    (void)kb;
    LumenWl *wl = (LumenWl *)data;
    if (wl->cbs.on_repeat_info) wl->cbs.on_repeat_info(wl->cbs.ctx, rate, delay);
}
static const struct wl_keyboard_listener kb_listener = {
    .keymap = on_keymap,
    .enter = on_kb_enter,
    .leave = on_kb_leave,
    .key = on_kb_key,
    .modifiers = on_kb_mods,
    .repeat_info = on_kb_repeat,
};

static void on_ptr_enter(void *data, struct wl_pointer *p, uint32_t s, struct wl_surface *sf, wl_fixed_t sx, wl_fixed_t sy) {
    (void)p; (void)sf;
    LumenWl *wl = (LumenWl *)data;
    wl->last_serial = s;
    wl->cursor_x = (float)(wl_fixed_to_double(sx) * wl->scale_factor);
    wl->cursor_y = (float)(wl_fixed_to_double(sy) * wl->scale_factor);
    if (wl->cbs.on_pointer_pos) wl->cbs.on_pointer_pos(wl->cbs.ctx, wl->cursor_x, wl->cursor_y);
}
static void on_ptr_leave(void *data, struct wl_pointer *p, uint32_t s, struct wl_surface *sf) {
    (void)p; (void)s; (void)sf;
    LumenWl *wl = (LumenWl *)data;
    wl->left_down = 0;
    if (wl->cbs.on_pointer_pos) wl->cbs.on_pointer_pos(wl->cbs.ctx, -1.0f, -1.0f);
    if (wl->cbs.on_pointer_button) wl->cbs.on_pointer_button(wl->cbs.ctx, 272, 0, -1.0f, -1.0f);
}
static void on_ptr_motion(void *data, struct wl_pointer *p, uint32_t t, wl_fixed_t sx, wl_fixed_t sy) {
    (void)p; (void)t;
    LumenWl *wl = (LumenWl *)data;
    float nx = (float)(wl_fixed_to_double(sx) * wl->scale_factor);
    float ny = (float)(wl_fixed_to_double(sy) * wl->scale_factor);
    if (wl->left_down && wl->cbs.on_drag_pan) {
        wl->cbs.on_drag_pan(wl->cbs.ctx, nx - wl->cursor_x, ny - wl->cursor_y);
    }
    wl->cursor_x = nx;
    wl->cursor_y = ny;
    if (wl->cbs.on_pointer_pos) wl->cbs.on_pointer_pos(wl->cbs.ctx, nx, ny);
}
static void on_ptr_button(void *data, struct wl_pointer *p, uint32_t s, uint32_t t, uint32_t btn, uint32_t st) {
    (void)p; (void)t;
    LumenWl *wl = (LumenWl *)data;
    wl->last_serial = s;
    int pressed = (st == WL_POINTER_BUTTON_STATE_PRESSED) ? 1 : 0;
    if (btn == 272) wl->left_down = pressed;
    if (wl->cbs.on_pointer_button) wl->cbs.on_pointer_button(wl->cbs.ctx, btn, pressed, wl->cursor_x, wl->cursor_y);
}
static void on_ptr_axis(void *data, struct wl_pointer *p, uint32_t t, uint32_t axis, wl_fixed_t val) {
    (void)p; (void)t;
    LumenWl *wl = (LumenWl *)data;
    if (axis == WL_POINTER_AXIS_VERTICAL_SCROLL && wl->cbs.on_scroll) {
        wl->cbs.on_scroll(wl->cbs.ctx, (float)wl_fixed_to_double(val), wl->cursor_x, wl->cursor_y);
    }
}
static void on_ptr_frame(void *d, struct wl_pointer *p) { (void)d; (void)p; }
static void on_ptr_axis_src(void *d, struct wl_pointer *p, uint32_t s) { (void)d; (void)p; (void)s; }
static void on_ptr_axis_stop(void *d, struct wl_pointer *p, uint32_t t, uint32_t a) { (void)d; (void)p; (void)t; (void)a; }
static void on_ptr_axis_disc(void *d, struct wl_pointer *p, uint32_t a, int32_t disc) { (void)d; (void)p; (void)a; (void)disc; }
#ifdef WL_POINTER_AXIS_VALUE120_SINCE_VERSION
static void on_ptr_axis_value120(void *d, struct wl_pointer *p, uint32_t a, int32_t v) { (void)d; (void)p; (void)a; (void)v; }
#endif
#ifdef WL_POINTER_AXIS_RELATIVE_DIRECTION_SINCE_VERSION
static void on_ptr_axis_rel_dir(void *d, struct wl_pointer *p, uint32_t a, uint32_t dir) { (void)d; (void)p; (void)a; (void)dir; }
#endif
#ifdef WL_POINTER_WARP_SINCE_VERSION
static void on_ptr_warp(void *d, struct wl_pointer *p, wl_fixed_t x, wl_fixed_t y) { (void)d; (void)p; (void)x; (void)y; }
#endif
static const struct wl_pointer_listener ptr_listener = {
    .enter = on_ptr_enter,
    .leave = on_ptr_leave,
    .motion = on_ptr_motion,
    .button = on_ptr_button,
    .axis = on_ptr_axis,
    .frame = on_ptr_frame,
    .axis_source = on_ptr_axis_src,
    .axis_stop = on_ptr_axis_stop,
    .axis_discrete = on_ptr_axis_disc,
#ifdef WL_POINTER_AXIS_VALUE120_SINCE_VERSION
    .axis_value120 = on_ptr_axis_value120,
#endif
#ifdef WL_POINTER_AXIS_RELATIVE_DIRECTION_SINCE_VERSION
    .axis_relative_direction = on_ptr_axis_rel_dir,
#endif
#ifdef WL_POINTER_WARP_SINCE_VERSION
    .warp = on_ptr_warp,
#endif
};

#ifdef LUMEN_HAS_POINTER_GESTURES
static void on_pinch_begin(void *data, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t s, uint32_t t, struct wl_surface *sf, uint32_t f) {
    (void)g; (void)s; (void)t; (void)sf; (void)f;
    ((LumenWl *)data)->last_pinch_scale = 1.0f;
}
static void on_pinch_update(void *data, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t t, wl_fixed_t dx, wl_fixed_t dy, wl_fixed_t scale, wl_fixed_t rot) {
    (void)g; (void)t; (void)dx; (void)dy; (void)rot;
    LumenWl *wl = (LumenWl *)data;
    float s = (float)wl_fixed_to_double(scale);
    if (s > 0.0f && wl->last_pinch_scale > 0.0f && wl->cbs.on_pinch_zoom) {
        wl->cbs.on_pinch_zoom(wl->cbs.ctx, s / wl->last_pinch_scale, wl->cursor_x, wl->cursor_y);
        wl->last_pinch_scale = s;
    }
}
static void on_pinch_end(void *d, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t s, uint32_t t, int32_t c) {
    (void)d; (void)g; (void)s; (void)t; (void)c;
}
static const struct zwp_pointer_gesture_pinch_v1_listener pinch_listener = {
    .begin = on_pinch_begin,
    .update = on_pinch_update,
    .end = on_pinch_end,
};
#endif

static void on_seat_caps(void *data, struct wl_seat *seat, uint32_t caps) {
    LumenWl *wl = (LumenWl *)data;
    if ((caps & WL_SEAT_CAPABILITY_KEYBOARD) && !wl->keyboard) {
        wl->keyboard = wl_seat_get_keyboard(seat);
        if (wl->keyboard) wl_keyboard_add_listener(wl->keyboard, &kb_listener, wl);
    }
    if ((caps & WL_SEAT_CAPABILITY_POINTER) && !wl->pointer) {
        wl->pointer = wl_seat_get_pointer(seat);
        if (wl->pointer) {
            wl_pointer_add_listener(wl->pointer, &ptr_listener, wl);
#ifdef LUMEN_HAS_POINTER_GESTURES
            if (wl->ptr_gestures) {
                wl->pinch_gesture = zwp_pointer_gestures_v1_get_pinch_gesture(wl->ptr_gestures, wl->pointer);
                if (wl->pinch_gesture) zwp_pointer_gesture_pinch_v1_add_listener(wl->pinch_gesture, &pinch_listener, wl);
            }
#endif
        }
    }
}
static void on_seat_name(void *d, struct wl_seat *s, const char *n) { (void)d; (void)s; (void)n; }
static const struct wl_seat_listener seat_listener = { .capabilities = on_seat_caps, .name = on_seat_name };

static void on_reg_global(void *data, struct wl_registry *reg, uint32_t name, const char *iface, uint32_t ver) {
    LumenWl *wl = (LumenWl *)data;
    if (strcmp(iface, "wl_compositor") == 0) {
        wl->compositor = (struct wl_compositor *)wl_registry_bind(reg, name, &wl_compositor_interface, ver < 5 ? ver : 5);
    } else if (strcmp(iface, "xdg_wm_base") == 0) {
        wl->wm_base = (struct xdg_wm_base *)wl_registry_bind(reg, name, &xdg_wm_base_interface, ver < 5 ? ver : 5);
    } else if (strcmp(iface, "wl_seat") == 0) {
        wl->seat = (struct wl_seat *)wl_registry_bind(reg, name, &wl_seat_interface, ver < 7 ? ver : 7);
        if (wl->seat) wl_seat_add_listener(wl->seat, &seat_listener, wl);
    } else if (strcmp(iface, "wl_data_device_manager") == 0) {
        wl->data_dev_mgr = (struct wl_data_device_manager *)wl_registry_bind(reg, name, &wl_data_device_manager_interface, ver < 3 ? ver : 3);
    }
#ifdef LUMEN_HAS_VIEWPORTER
    else if (strcmp(iface, "wp_viewporter") == 0) {
        wl->viewporter = (struct wp_viewporter *)wl_registry_bind(reg, name, &wp_viewporter_interface, 1);
    }
#endif
#ifdef LUMEN_HAS_FRACTIONAL_SCALE
    else if (strcmp(iface, "wp_fractional_scale_manager_v1") == 0) {
        wl->frac_scale_mgr = (struct wp_fractional_scale_manager_v1 *)wl_registry_bind(reg, name, &wp_fractional_scale_manager_v1_interface, 1);
    }
#endif
#ifdef LUMEN_HAS_XDG_DECORATION
    else if (strcmp(iface, "zxdg_decoration_manager_v1") == 0) {
        wl->decor_mgr = (struct zxdg_decoration_manager_v1 *)wl_registry_bind(reg, name, &zxdg_decoration_manager_v1_interface, 1);
    }
#endif
#ifdef LUMEN_HAS_POINTER_GESTURES
    else if (strcmp(iface, "zwp_pointer_gestures_v1") == 0) {
        wl->ptr_gestures = (struct zwp_pointer_gestures_v1 *)wl_registry_bind(reg, name, &zwp_pointer_gestures_v1_interface, ver < 2 ? ver : 2);
    }
#endif
}
static void on_reg_remove(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener reg_listener = { .global = on_reg_global, .global_remove = on_reg_remove };

static void on_ds_target(void *d, struct wl_data_source *s, const char *m) { (void)d; (void)s; (void)m; }
static void on_ds_send(void *data, struct wl_data_source *s, const char *mime, int32_t fd) {
    (void)s; (void)mime;
    LumenWl *wl = (LumenWl *)data;
    size_t off = 0;
    while (off < wl->clipboard_len) {
        ssize_t n = write(fd, wl->clipboard_data + off, wl->clipboard_len - off);
        if (n <= 0) break;
        off += (size_t)n;
    }
    close(fd);
}
static void on_ds_cancelled(void *data, struct wl_data_source *src) {
    LumenWl *wl = (LumenWl *)data;
    if (wl->data_src == src) {
        wl_data_source_destroy(src);
        wl->data_src = NULL;
    }
}
static void on_ds_dnd_drop(void *d, struct wl_data_source *s) { (void)d; (void)s; }
static void on_ds_dnd_finished(void *d, struct wl_data_source *s) { (void)d; (void)s; }
static void on_ds_action(void *d, struct wl_data_source *s, uint32_t a) { (void)d; (void)s; (void)a; }
static const struct wl_data_source_listener ds_listener = {
    .target = on_ds_target,
    .send = on_ds_send,
    .cancelled = on_ds_cancelled,
    .dnd_drop_performed = on_ds_dnd_drop,
    .dnd_finished = on_ds_dnd_finished,
    .action = on_ds_action,
};

static void on_dd_offer(void *d, struct wl_data_device *dd, struct wl_data_offer *id) {
    (void)d; (void)dd;
    if (id) wl_data_offer_destroy(id);
}
static void on_dd_enter(void *d, struct wl_data_device *dd, uint32_t s, struct wl_surface *sf, wl_fixed_t x, wl_fixed_t y, struct wl_data_offer *id) {
    (void)d; (void)dd; (void)s; (void)sf; (void)x; (void)y; (void)id;
}
static void on_dd_leave(void *d, struct wl_data_device *dd) { (void)d; (void)dd; }
static void on_dd_motion(void *d, struct wl_data_device *dd, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)dd; (void)t; (void)x; (void)y;
}
static void on_dd_drop(void *d, struct wl_data_device *dd) { (void)d; (void)dd; }
static void on_dd_selection(void *d, struct wl_data_device *dd, struct wl_data_offer *id) {
    (void)d; (void)dd; (void)id;
}
static const struct wl_data_device_listener dd_listener = {
    .data_offer = on_dd_offer,
    .enter = on_dd_enter,
    .leave = on_dd_leave,
    .motion = on_dd_motion,
    .drop = on_dd_drop,
    .selection = on_dd_selection,
};

LumenWl *lumen_wl_create(uint32_t width, uint32_t height, const char *title, LumenWlCallbacks cbs) {
    LumenWl *wl = (LumenWl *)calloc(1, sizeof(LumenWl));
    if (!wl) return NULL;
    wl->cbs = cbs;
    wl->width = (int32_t)(width < 320 ? 320 : width);
    wl->height = (int32_t)(height < 240 ? 240 : height);
    wl->scale_factor = 1.0f;
    wl->cursor_x = (float)wl->width * 0.5f;
    wl->cursor_y = (float)wl->height * 0.5f;
    wl->last_pinch_scale = 1.0f;

    wl->display = wl_display_connect(NULL);
    if (!wl->display) {
        free(wl);
        return NULL;
    }
    wl->xkb_ctx = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    wl->registry = wl_display_get_registry(wl->display);
    wl_registry_add_listener(wl->registry, &reg_listener, wl);
    wl_display_roundtrip(wl->display);

    if (!wl->compositor || !wl->wm_base) {
        lumen_wl_destroy(wl);
        return NULL;
    }
    xdg_wm_base_add_listener(wl->wm_base, &wm_base_listener, wl);
    wl->surface = wl_compositor_create_surface(wl->compositor);
    wl->xdg_surface = xdg_wm_base_get_xdg_surface(wl->wm_base, wl->surface);
    xdg_surface_add_listener(wl->xdg_surface, &xdg_surface_listener, wl);
    /* Safety invariant: verify no callback pointer in xdg_toplevel_listener is NULL. */
    if (!toplevel_listener.configure || !toplevel_listener.close
#ifdef XDG_TOPLEVEL_CONFIGURE_BOUNDS_SINCE_VERSION
        || !toplevel_listener.configure_bounds
#endif
#ifdef XDG_TOPLEVEL_WM_CAPABILITIES_SINCE_VERSION
        || !toplevel_listener.wm_capabilities
#endif
    ) {
        fprintf(stderr, "lumen: fatal: NULL callback in xdg_toplevel_listener\n");
        lumen_wl_destroy(wl);
        return NULL;
    }

    wl->xdg_toplevel = xdg_surface_get_toplevel(wl->xdg_surface);
    xdg_toplevel_add_listener(wl->xdg_toplevel, &toplevel_listener, wl);
    xdg_toplevel_set_app_id(wl->xdg_toplevel, "io.github.Galactic721.lumen");
    xdg_toplevel_set_title(wl->xdg_toplevel, title ? title : "lumen");

#ifdef LUMEN_HAS_XDG_DECORATION
    if (wl->decor_mgr) {
        wl->toplevel_decor = zxdg_decoration_manager_v1_get_toplevel_decoration(wl->decor_mgr, wl->xdg_toplevel);
        if (wl->toplevel_decor) {
            zxdg_toplevel_decoration_v1_add_listener(wl->toplevel_decor, &toplevel_decor_listener, wl);
            zxdg_toplevel_decoration_v1_set_mode(wl->toplevel_decor, ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
        }
    }
#endif
#ifdef LUMEN_HAS_VIEWPORTER
    if (wl->viewporter) wl->viewport = wp_viewporter_get_viewport(wl->viewporter, wl->surface);
#endif
#ifdef LUMEN_HAS_FRACTIONAL_SCALE
    if (wl->frac_scale_mgr) {
        wl->frac_scale = wp_fractional_scale_manager_v1_get_fractional_scale(wl->frac_scale_mgr, wl->surface);
        if (wl->frac_scale) wp_fractional_scale_v1_add_listener(wl->frac_scale, &frac_scale_listener, wl);
    }
#endif
    if (wl->seat && wl->data_dev_mgr) {
        wl->data_dev = wl_data_device_manager_get_data_device(wl->data_dev_mgr, wl->seat);
        if (wl->data_dev) wl_data_device_add_listener(wl->data_dev, &dd_listener, wl);
    }

    wl_surface_commit(wl->surface);
    while (!wl->configured) {
        if (wl_display_dispatch(wl->display) < 0) {
            lumen_wl_destroy(wl);
            return NULL;
        }
    }
    wl->egl_window = wl_egl_window_create(wl->surface, lumen_wl_buffer_width(wl), lumen_wl_buffer_height(wl));
    if (!wl->egl_window) {
        lumen_wl_destroy(wl);
        return NULL;
    }
    return wl;
}

void lumen_wl_destroy(LumenWl *wl) {
    if (!wl) return;
    free(wl->clipboard_data);
    if (wl->data_src) wl_data_source_destroy(wl->data_src);
    if (wl->data_dev) wl_data_device_destroy(wl->data_dev);
#ifdef LUMEN_HAS_POINTER_GESTURES
    if (wl->pinch_gesture) zwp_pointer_gesture_pinch_v1_destroy(wl->pinch_gesture);
#endif
    if (wl->pointer) wl_pointer_destroy(wl->pointer);
    if (wl->keyboard) wl_keyboard_destroy(wl->keyboard);
    if (wl->xkb_state) xkb_state_unref(wl->xkb_state);
    if (wl->xkb_keymap) xkb_keymap_unref(wl->xkb_keymap);
    if (wl->xkb_ctx) xkb_context_unref(wl->xkb_ctx);
    if (wl->egl_window) wl_egl_window_destroy(wl->egl_window);
#ifdef LUMEN_HAS_FRACTIONAL_SCALE
    if (wl->frac_scale) wp_fractional_scale_v1_destroy(wl->frac_scale);
#endif
#ifdef LUMEN_HAS_VIEWPORTER
    if (wl->viewport) wp_viewport_destroy(wl->viewport);
#endif
#ifdef LUMEN_HAS_XDG_DECORATION
    if (wl->toplevel_decor) zxdg_toplevel_decoration_v1_destroy(wl->toplevel_decor);
#endif
    if (wl->xdg_toplevel) xdg_toplevel_destroy(wl->xdg_toplevel);
    if (wl->xdg_surface) xdg_surface_destroy(wl->xdg_surface);
    if (wl->surface) wl_surface_destroy(wl->surface);
    if (wl->wm_base) xdg_wm_base_destroy(wl->wm_base);
    if (wl->data_dev_mgr) wl_data_device_manager_destroy(wl->data_dev_mgr);
    if (wl->seat) wl_seat_destroy(wl->seat);
    if (wl->compositor) wl_compositor_destroy(wl->compositor);
    if (wl->registry) wl_registry_destroy(wl->registry);
    if (wl->display) wl_display_disconnect(wl->display);
    free(wl);
}

int lumen_wl_fd(LumenWl *wl) { return wl_display_get_fd(wl->display); }
int32_t lumen_wl_width(LumenWl *wl) { return wl->width; }
int32_t lumen_wl_height(LumenWl *wl) { return wl->height; }
float lumen_wl_scale(LumenWl *wl) { return wl->scale_factor; }

int32_t lumen_wl_buffer_width(LumenWl *wl) {
    int32_t v = (int32_t)((float)wl->width * wl->scale_factor + 0.5f);
    return v < 1 ? 1 : v;
}
int32_t lumen_wl_buffer_height(LumenWl *wl) {
    int32_t v = (int32_t)((float)wl->height * wl->scale_factor + 0.5f);
    return v < 1 ? 1 : v;
}

void lumen_wl_sync_egl_size(LumenWl *wl) {
    if (wl->egl_window) {
        wl_egl_window_resize(wl->egl_window, lumen_wl_buffer_width(wl), lumen_wl_buffer_height(wl), 0, 0);
    }
#ifdef LUMEN_HAS_VIEWPORTER
    if (wl->viewport) {
        wp_viewport_set_destination(wl->viewport, wl->width, wl->height);
    }
#endif
}

void lumen_wl_set_title(LumenWl *wl, const char *title) {
    if (wl->xdg_toplevel) xdg_toplevel_set_title(wl->xdg_toplevel, title);
}

void lumen_wl_toggle_fullscreen(LumenWl *wl) {
    if (!wl->xdg_toplevel) return;
    wl->fullscreen = !wl->fullscreen;
    if (wl->fullscreen) xdg_toplevel_set_fullscreen(wl->xdg_toplevel, NULL);
    else xdg_toplevel_unset_fullscreen(wl->xdg_toplevel);
}

void lumen_wl_copy_clipboard(LumenWl *wl, const uint8_t *data, size_t len) {
    if (!wl->data_dev_mgr || !wl->data_dev) return;
    uint8_t *copy = (uint8_t *)malloc(len ? len : 1);
    if (!copy) return;
    if (len) memcpy(copy, data, len);
    free(wl->clipboard_data);
    wl->clipboard_data = copy;
    wl->clipboard_len = len;
    if (wl->data_src) {
        wl_data_source_destroy(wl->data_src);
        wl->data_src = NULL;
    }
    wl->data_src = wl_data_device_manager_create_data_source(wl->data_dev_mgr);
    if (!wl->data_src) return;
    wl_data_source_add_listener(wl->data_src, &ds_listener, wl);
    wl_data_source_offer(wl->data_src, "text/plain;charset=utf-8");
    wl_data_source_offer(wl->data_src, "text/plain");
    wl_data_device_set_selection(wl->data_dev, wl->data_src, wl->last_serial);
    wl_display_flush(wl->display);
}

void lumen_wl_flush(LumenWl *wl) { (void)wl_display_flush(wl->display); }
int lumen_wl_dispatch(LumenWl *wl, int has_input) {
    return has_input ? wl_display_dispatch(wl->display) : wl_display_dispatch_pending(wl->display);
}

/* ======================================================================
 * EGL + OpenGL ES 3.00 Renderer
 * ====================================================================== */

typedef struct GlTile {
    GLuint tex;
    LumenTileRect rect;
} GlTile;

struct LumenGl {
    EGLDisplay egl_display;
    EGLContext egl_context;
    EGLSurface egl_surface;
    uint32_t max_tex_size;

    GLuint bg_prog, img_prog, ui_prog;
    GLuint empty_vao, quad_vao, quad_vbo, ui_vao, ui_vbo;
    GLuint sdf_tex, upload_pbo;
    size_t upload_pbo_cap;

    GLint u_bg_mode, u_bg_cell;
    GLint u_img_view, u_img_size, u_img_tile_pos, u_img_tile_size, u_img_pan, u_img_scale, u_img_uv_mat, u_img_tex;
    GLint u_ui_view, u_ui_is_text, u_ui_atlas;

    GlTile *tiles;
    size_t tile_count;
    size_t tile_cap;
};

static const char *BG_VS =
    "#version 300 es\n"
    "precision mediump float;\n"
    "void main() {\n"
    "    vec2 p = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);\n"
    "    gl_Position = vec4(p, 0.0, 1.0);\n"
    "}\n";

static const char *BG_FS =
    "#version 300 es\n"
    "precision mediump float;\n"
    "uniform int u_mode;\n"
    "uniform float u_cell;\n"
    "out vec4 fragColor;\n"
    "void main() {\n"
    "    if (u_mode == 0) fragColor = vec4(0.0706, 0.0706, 0.0784, 1.0);\n"
    "    else if (u_mode == 1) fragColor = vec4(0.9490, 0.9490, 0.9569, 1.0);\n"
    "    else {\n"
    "        vec2 c = floor(gl_FragCoord.xy / max(u_cell, 4.0));\n"
    "        float t = mod(c.x + c.y, 2.0);\n"
    "        fragColor = vec4(mix(vec3(0.145, 0.145, 0.165), vec3(0.220, 0.220, 0.245), t), 1.0);\n"
    "    }\n"
    "}\n";

static const char *IMG_VS =
    "#version 300 es\n"
    "precision highp float;\n"
    "layout(location = 0) in vec2 a_corner;\n"
    "uniform vec2 u_view_size;\n"
    "uniform vec2 u_img_size;\n"
    "uniform vec2 u_tile_pos;\n"
    "uniform vec2 u_tile_size;\n"
    "uniform vec2 u_pan;\n"
    "uniform float u_scale;\n"
    "uniform vec4 u_uv_mat;\n"
    "out vec2 v_uv;\n"
    "void main() {\n"
    "    vec2 norm = (u_tile_pos + a_corner * u_tile_size) / u_img_size;\n"
    "    vec2 c_px = (norm - 0.5) * u_img_size;\n"
    "    vec2 rot_px = vec2(u_uv_mat.x * c_px.x + u_uv_mat.z * c_px.y, u_uv_mat.y * c_px.x + u_uv_mat.w * c_px.y);\n"
    "    vec2 screen_px = u_view_size * 0.5 + u_pan + rot_px * u_scale;\n"
    "    vec2 ndc = (screen_px / u_view_size) * 2.0 - 1.0;\n"
    "    ndc.y = -ndc.y;\n"
    "    gl_Position = vec4(ndc, 0.0, 1.0);\n"
    "    v_uv = a_corner;\n"
    "}\n";

static const char *IMG_FS =
    "#version 300 es\n"
    "precision mediump float;\n"
    "in vec2 v_uv;\n"
    "uniform sampler2D u_tex;\n"
    "out vec4 fragColor;\n"
    "void main() { fragColor = texture(u_tex, v_uv); }\n";

static const char *UI_VS =
    "#version 300 es\n"
    "precision highp float;\n"
    "layout(location = 0) in vec2 a_pos;\n"
    "layout(location = 1) in vec2 a_uv;\n"
    "layout(location = 2) in vec4 a_color;\n"
    "uniform vec2 u_view_size;\n"
    "out vec2 v_uv;\n"
    "out vec4 v_color;\n"
    "void main() {\n"
    "    vec2 ndc = (a_pos / u_view_size) * 2.0 - 1.0;\n"
    "    ndc.y = -ndc.y;\n"
    "    gl_Position = vec4(ndc, 0.0, 1.0);\n"
    "    v_uv = a_uv;\n"
    "    v_color = a_color;\n"
    "}\n";

static const char *UI_FS =
    "#version 300 es\n"
    "precision mediump float;\n"
    "in vec2 v_uv;\n"
    "in vec4 v_color;\n"
    "uniform sampler2D u_sdf_atlas;\n"
    "uniform int u_is_text;\n"
    "out vec4 fragColor;\n"
    "void main() {\n"
    "    if (u_is_text == 0) fragColor = v_color;\n"
    "    else {\n"
    "        float dist = texture(u_sdf_atlas, v_uv).r;\n"
    "        float aa = max(fwidth(dist), 0.05);\n"
    "        float alpha = smoothstep(0.5 - aa, 0.5 + aa, dist);\n"
    "        fragColor = vec4(v_color.rgb, v_color.a * alpha);\n"
    "    }\n"
    "}\n";

static GLuint compile_shader(GLenum kind, const char *src) {
    GLuint sh = glCreateShader(kind);
    if (!sh) return 0;
    glShaderSource(sh, 1, &src, NULL);
    glCompileShader(sh);
    GLint ok = 0;
    glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512];
        GLsizei len = 0;
        glGetShaderInfoLog(sh, sizeof(log), &len, log);
        fprintf(stderr, "lumen shader error: %.*s\n", (int)len, log);
        glDeleteShader(sh);
        return 0;
    }
    return sh;
}

static GLuint compile_program(const char *vs_src, const char *fs_src) {
    GLuint vs = compile_shader(GL_VERTEX_SHADER, vs_src);
    if (!vs) return 0;
    GLuint fs = compile_shader(GL_FRAGMENT_SHADER, fs_src);
    if (!fs) { glDeleteShader(vs); return 0; }
    GLuint p = glCreateProgram();
    glAttachShader(p, vs);
    glAttachShader(p, fs);
    glLinkProgram(p);
    glDeleteShader(vs);
    glDeleteShader(fs);
    GLint ok = 0;
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) {
        glDeleteProgram(p);
        return 0;
    }
    return p;
}

LumenGl *lumen_gl_create(LumenWl *wl, const uint8_t *sdf_atlas, uint32_t atlas_w, uint32_t atlas_h) {
    LumenGl *gl = (LumenGl *)calloc(1, sizeof(LumenGl));
    if (!gl) return NULL;

    gl->egl_display = eglGetDisplay((EGLNativeDisplayType)wl->display);
    if (gl->egl_display == EGL_NO_DISPLAY) goto fail;
    EGLint maj = 0, min = 0;
    if (!eglInitialize(gl->egl_display, &maj, &min)) goto fail;
    if (!eglBindAPI(EGL_OPENGL_ES_API)) goto fail;

    const EGLint cfg_attr[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_NONE
    };
    EGLConfig cfg = NULL;
    EGLint ncfg = 0;
    if (!eglChooseConfig(gl->egl_display, cfg_attr, &cfg, 1, &ncfg) || ncfg == 0) goto fail;

    const EGLint ctx_attr[] = { EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE };
    gl->egl_context = eglCreateContext(gl->egl_display, cfg, EGL_NO_CONTEXT, ctx_attr);
    if (gl->egl_context == EGL_NO_CONTEXT) goto fail;

    gl->egl_surface = eglCreateWindowSurface(gl->egl_display, cfg, (EGLNativeWindowType)wl->egl_window, NULL);
    if (gl->egl_surface == EGL_NO_SURFACE) goto fail;

    if (!eglMakeCurrent(gl->egl_display, gl->egl_surface, gl->egl_surface, gl->egl_context)) goto fail;
    eglSwapInterval(gl->egl_display, 1);

    GLint max_sz = 2048;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &max_sz);
    gl->max_tex_size = max_sz > 0 ? (uint32_t)max_sz : 2048;

    gl->bg_prog = compile_program(BG_VS, BG_FS);
    gl->img_prog = compile_program(IMG_VS, IMG_FS);
    gl->ui_prog = compile_program(UI_VS, UI_FS);
    if (!gl->bg_prog || !gl->img_prog || !gl->ui_prog) goto fail;

    gl->u_bg_mode = glGetUniformLocation(gl->bg_prog, "u_mode");
    gl->u_bg_cell = glGetUniformLocation(gl->bg_prog, "u_cell");
    gl->u_img_view = glGetUniformLocation(gl->img_prog, "u_view_size");
    gl->u_img_size = glGetUniformLocation(gl->img_prog, "u_img_size");
    gl->u_img_tile_pos = glGetUniformLocation(gl->img_prog, "u_tile_pos");
    gl->u_img_tile_size = glGetUniformLocation(gl->img_prog, "u_tile_size");
    gl->u_img_pan = glGetUniformLocation(gl->img_prog, "u_pan");
    gl->u_img_scale = glGetUniformLocation(gl->img_prog, "u_scale");
    gl->u_img_uv_mat = glGetUniformLocation(gl->img_prog, "u_uv_mat");
    gl->u_img_tex = glGetUniformLocation(gl->img_prog, "u_tex");
    gl->u_ui_view = glGetUniformLocation(gl->ui_prog, "u_view_size");
    gl->u_ui_is_text = glGetUniformLocation(gl->ui_prog, "u_is_text");
    gl->u_ui_atlas = glGetUniformLocation(gl->ui_prog, "u_sdf_atlas");

    glGenVertexArrays(1, &gl->empty_vao);

    static const float quad_verts[12] = { 0, 0, 1, 0, 1, 1, 0, 0, 1, 1, 0, 1 };
    glGenVertexArrays(1, &gl->quad_vao);
    glGenBuffers(1, &gl->quad_vbo);
    glBindVertexArray(gl->quad_vao);
    glBindBuffer(GL_ARRAY_BUFFER, gl->quad_vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(quad_verts), quad_verts, GL_STATIC_DRAW);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 2 * sizeof(float), NULL);

    glGenVertexArrays(1, &gl->ui_vao);
    glGenBuffers(1, &gl->ui_vbo);
    glBindVertexArray(gl->ui_vao);
    glBindBuffer(GL_ARRAY_BUFFER, gl->ui_vbo);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, sizeof(LumenUiVertex), (const void *)0);
    glEnableVertexAttribArray(1);
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, sizeof(LumenUiVertex), (const void *)8);
    glEnableVertexAttribArray(2);
    glVertexAttribPointer(2, 4, GL_FLOAT, GL_FALSE, sizeof(LumenUiVertex), (const void *)16);
    glBindVertexArray(0);

    glGenTextures(1, &gl->sdf_tex);
    glBindTexture(GL_TEXTURE_2D, gl->sdf_tex);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, (GLsizei)atlas_w, (GLsizei)atlas_h, 0, GL_RED, GL_UNSIGNED_BYTE, sdf_atlas);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);

    glGenBuffers(1, &gl->upload_pbo);
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    return gl;

fail:
    lumen_gl_destroy(gl);
    return NULL;
}

void lumen_gl_destroy(LumenGl *gl) {
    if (!gl) return;
    lumen_gl_clear_tiles(gl);
    free(gl->tiles);
    if (gl->egl_display) {
        if (gl->upload_pbo) glDeleteBuffers(1, &gl->upload_pbo);
        if (gl->sdf_tex) glDeleteTextures(1, &gl->sdf_tex);
        if (gl->quad_vbo) glDeleteBuffers(1, &gl->quad_vbo);
        if (gl->quad_vao) glDeleteVertexArrays(1, &gl->quad_vao);
        if (gl->ui_vbo) glDeleteBuffers(1, &gl->ui_vbo);
        if (gl->ui_vao) glDeleteVertexArrays(1, &gl->ui_vao);
        if (gl->empty_vao) glDeleteVertexArrays(1, &gl->empty_vao);
        if (gl->bg_prog) glDeleteProgram(gl->bg_prog);
        if (gl->img_prog) glDeleteProgram(gl->img_prog);
        if (gl->ui_prog) glDeleteProgram(gl->ui_prog);
        if (gl->egl_surface) eglDestroySurface(gl->egl_display, gl->egl_surface);
        if (gl->egl_context) eglDestroyContext(gl->egl_display, gl->egl_context);
        eglTerminate(gl->egl_display);
    }
    free(gl);
}

uint32_t lumen_gl_max_tex_size(LumenGl *gl) { return gl->max_tex_size; }

void lumen_gl_clear_tiles(LumenGl *gl) {
    for (size_t i = 0; i < gl->tile_count; i++) {
        glDeleteTextures(1, &gl->tiles[i].tex);
    }
    gl->tile_count = 0;
}

int lumen_gl_upload_tile(LumenGl *gl, const uint8_t *pixels, uint32_t img_w, uint32_t img_h,
                         LumenTileRect rect, int is_tiled) {
    (void)img_h;
    if (gl->tile_count == gl->tile_cap) {
        size_t nc = gl->tile_cap ? gl->tile_cap * 2 : 4;
        GlTile *nt = (GlTile *)realloc(gl->tiles, nc * sizeof(GlTile));
        if (!nt) return -1;
        gl->tiles = nt;
        gl->tile_cap = nc;
    }

    size_t tile_bytes = (size_t)rect.w * (size_t)rect.h * 4;
    glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
    glBindBuffer(GL_PIXEL_UNPACK_BUFFER, gl->upload_pbo);
    if (tile_bytes > gl->upload_pbo_cap) {
        glBufferData(GL_PIXEL_UNPACK_BUFFER, (GLsizeiptr)tile_bytes, NULL, GL_STREAM_DRAW);
        gl->upload_pbo_cap = tile_bytes;
    } else {
        glBufferData(GL_PIXEL_UNPACK_BUFFER, (GLsizeiptr)gl->upload_pbo_cap, NULL, GL_STREAM_DRAW);
    }
    void *mapped = glMapBufferRange(GL_PIXEL_UNPACK_BUFFER, 0, (GLsizeiptr)tile_bytes,
                                    GL_MAP_WRITE_BIT | GL_MAP_INVALIDATE_BUFFER_BIT);
    if (mapped) {
        uint8_t *dst = (uint8_t *)mapped;
        if (!is_tiled) {
            memcpy(dst, pixels, tile_bytes);
        } else {
            size_t src_stride = (size_t)img_w * 4;
            size_t row_bytes = (size_t)rect.w * 4;
            for (uint32_t y = 0; y < rect.h; y++) {
                memcpy(dst + (size_t)y * row_bytes,
                       pixels + ((size_t)(rect.y + y) * src_stride + (size_t)rect.x * 4),
                       row_bytes);
            }
        }
        glUnmapBuffer(GL_PIXEL_UNPACK_BUFFER);
    }

    GLuint tex = 0;
    glGenTextures(1, &tex);
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, (GLsizei)rect.w, (GLsizei)rect.h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);

    gl->tiles[gl->tile_count++] = (GlTile){ .tex = tex, .rect = rect };
    return 0;
}

void lumen_gl_render(LumenGl *gl,
                     int32_t win_w, int32_t win_h, float scale_factor,
                     int32_t backdrop_mode,
                     uint32_t img_w, uint32_t img_h,
                     float pan_x, float pan_y, float zoom_scale,
                     const float uv_mat[4],
                     const LumenUiVertex *rects, size_t rect_count,
                     const LumenUiVertex *text_verts, size_t text_count) {
    float fw = (float)(win_w > 0 ? win_w : 1);
    float fh = (float)(win_h > 0 ? win_h : 1);
    glViewport(0, 0, (GLsizei)(win_w > 0 ? win_w : 1), (GLsizei)(win_h > 0 ? win_h : 1));

    glUseProgram(gl->bg_prog);
    glUniform1i(gl->u_bg_mode, backdrop_mode);
    glUniform1f(gl->u_bg_cell, 16.0f * scale_factor);
    glBindVertexArray(gl->empty_vao);
    glDrawArrays(GL_TRIANGLES, 0, 3);

    if (gl->tile_count > 0 && img_w > 0 && img_h > 0) {
        glUseProgram(gl->img_prog);
        glUniform2f(gl->u_img_view, fw, fh);
        glUniform2f(gl->u_img_size, (float)img_w, (float)img_h);
        glUniform2f(gl->u_img_pan, pan_x, pan_y);
        glUniform1f(gl->u_img_scale, zoom_scale);
        glUniform4f(gl->u_img_uv_mat, uv_mat[0], uv_mat[1], uv_mat[2], uv_mat[3]);
        glUniform1i(gl->u_img_tex, 0);
        glActiveTexture(GL_TEXTURE0);
        glBindVertexArray(gl->quad_vao);
        for (size_t i = 0; i < gl->tile_count; i++) {
            GlTile *t = &gl->tiles[i];
            glUniform2f(gl->u_img_tile_pos, (float)t->rect.x, (float)t->rect.y);
            glUniform2f(gl->u_img_tile_size, (float)t->rect.w, (float)t->rect.h);
            glBindTexture(GL_TEXTURE_2D, t->tex);
            glDrawArrays(GL_TRIANGLES, 0, 6);
        }
    }

    if (rect_count > 0 || text_count > 0) {
        glUseProgram(gl->ui_prog);
        glUniform2f(gl->u_ui_view, fw, fh);
        glUniform1i(gl->u_ui_atlas, 0);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, gl->sdf_tex);
        glBindVertexArray(gl->ui_vao);
        glBindBuffer(GL_ARRAY_BUFFER, gl->ui_vbo);
        if (rect_count > 0) {
            glUniform1i(gl->u_ui_is_text, 0);
            glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)(rect_count * sizeof(LumenUiVertex)), rects, GL_STREAM_DRAW);
            glDrawArrays(GL_TRIANGLES, 0, (GLsizei)rect_count);
        }
        if (text_count > 0) {
            glUniform1i(gl->u_ui_is_text, 1);
            glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)(text_count * sizeof(LumenUiVertex)), text_verts, GL_STREAM_DRAW);
            glDrawArrays(GL_TRIANGLES, 0, (GLsizei)text_count);
        }
    }

    eglSwapBuffers(gl->egl_display, gl->egl_surface);
}
