// The symbols the desktop looks up, and nothing else is exported.
#include "session.h"

static VivaStatus VIVA_CALL draw(VivaCtx ctx, void *p) {
    Session *s = p;
    if (!s || !s->bound) return VIVA_ERR_NOT_ACTIVE;
    return s->settings ? settings_draw(s, ctx) : frame_declare(s, ctx);
}

static VivaStatus VIVA_CALL stop(void *p) {
    Session *s = p;
    if (s && s->bound) {
        if (s->settings) settings_close(s);
        else session_close(s);
        s->bound = false;
    }
    return VIVA_OK;
}

static VivaStatus VIVA_CALL destroy(void *p) {
    stop(p);
    free(p);
    return VIVA_OK;
}

// The name carries the SHA-256 of abi/viva.h, by which the desktop recognizes the layout.
#define VIVA_TABLE lithe_native_terminal_viva_v1_2d2aecb2bae0d71a8657feda4a51298832290fc41cacc7e893e793ed0fddfd13
VIVA_PLUGIN_EXPORT const VivaPlugin VIVA_TABLE = {VIVA_ABI_MAJOR, VIVA_ABI_MINOR, sizeof(VivaPlugin), VIVA_BUILD_ID, 0, draw, stop, destroy};

VIVA_PLUGIN_EXPORT VivaStatus VIVA_CALL viva_plugin_open(VivaCall call, uint64_t abi, uint64_t owner, uint64_t generation,
                                                         const VivaPlugin **out, void **instance) {
    if (!call || !owner || !out || !instance) return VIVA_ERR_INVALID_ARG;
    if ((abi & 0xffff) != VIVA_ABI_MAJOR || (abi >> 16 & 0xffff) != VIVA_ABI_MINOR || (abi >> 32 & 0xffff) != VIVA_BUILD_ID)
        return VIVA_ERR_INCOMPATIBLE;
    Session *s = calloc(1, sizeof *s);
    if (!s) return VIVA_ERR_INTERNAL;
    s->call = call;
    s->owner = owner;
    s->generation = generation;
    *out = &VIVA_TABLE;
    *instance = s;
    return VIVA_OK;
}

static bool terminal(const Session *s) { return s && s->bound && !s->settings; }

static int32_t start(void *p, const uint8_t *plan, uint32_t len) {
    if (!terminal(p)) return LITHE_TERM_GONE;
    return plan && len == 2 && !memcmp(plan, "{}", 2) ? session_start(p) : LITHE_TERM_INVALID;
}
static int32_t viewport(void *p, const LitheViewportV1 *v) {
    if (!terminal(p)) return LITHE_TERM_GONE;
    return v && v->size >= sizeof *v && v->abi == LITHE_TERM_ABI ? session_viewport(p, v) : LITHE_TERM_INVALID;
}
static int32_t pump(void *p, uint32_t events, uint32_t budget) {
    return terminal(p) ? session_pump(p, events, budget) : LITHE_TERM_GONE;
}
static int32_t begin_close(void *p, uint32_t reason) {
    (void)reason;
    return terminal(p) ? session_begin_close(p) : LITHE_TERM_GONE;
}
static int32_t configure(void *p, const uint8_t *json, uint32_t len) {
    if (!terminal(p)) return LITHE_TERM_GONE;
    return json && len && len <= LITHE_TERM_MAX_TEXT ? session_configure(p, json, len) : LITHE_TERM_INVALID;
}
static int32_t caret(void *p, LitheTerminalCaretV1 *out) {
    if (!terminal(p)) return LITHE_TERM_GONE;
    if (!out || out->size < sizeof *out || out->abi != LITHE_TERM_ABI) return LITHE_TERM_INVALID;
    Box r;
    int32_t rc = frame_caret(p, &r);
    if (rc == LITHE_TERM_OK) {
        out->x = r.x;
        out->y = r.y;
        out->width = r.w;
        out->height = r.h;
    }
    return rc;
}
static int32_t copy(void *p, uint8_t *dst, uint32_t cap, uint32_t *n) { return terminal(p) ? session_copy(p, dst, cap, n) : LITHE_TERM_GONE; }
static int32_t snapshot(void *p, uint8_t *dst, uint32_t cap, uint32_t *n) { return terminal(p) ? session_snapshot(p, dst, cap, n) : LITHE_TERM_GONE; }
static int32_t prefill(void *p, const uint8_t *text, uint32_t len) { return terminal(p) ? session_prefill(p, text, len) : LITHE_TERM_GONE; }
static int32_t clear(void *p) { return terminal(p) ? session_clear(p) : LITHE_TERM_GONE; }

VIVA_PLUGIN_EXPORT int32_t lithe_native_terminal_bind_v1(void *p, const LitheTerminalHostV1 *h, uint32_t capacity, LitheTerminalPluginV1 *out) {
    static const LitheTerminalExtrasV1 extras = {.size = sizeof extras, .abi = LITHE_TERM_ABI,
        .copy = copy, .clear = clear, .snapshot = snapshot, .prefill = prefill};
    const uint32_t features = LITHE_TERM_STREAM | LITHE_TERM_INTERACTIVE | LITHE_TERM_HIDDEN_START | LITHE_TERM_RETAINED_TEXT |
        LITHE_TERM_CLEAR | LITHE_TERM_COPY;
    Session *s = p;
    if (!s || s->bound || !h || h->size < sizeof *h || h->abi != LITHE_TERM_ABI || h->binding != s->owner || !h->wake || !h->emit ||
        !h->selection || !h->selection_len || h->selection_len > LITHE_TERM_MAX_TEXT || h->surface ||
        !h->stream || h->stream->size < sizeof *h->stream || h->stream->abi != LITHE_TERM_ABI ||
        !h->stream->read || !h->stream->write || !h->stream->resize || !out || capacity < sizeof *out) return LITHE_TERM_INVALID;
    if (h->required & ~(features & h->allowed) || !selection_matches(h->selection, h->selection_len)) return LITHE_TERM_UNSUPPORTED;
    s->stream = *h->stream;
    s->wake = h->wake;
    s->emit = h->emit;
    int32_t rc = session_open(s);
    if (rc != LITHE_TERM_OK) {
        session_close(s);
        Session empty = {.call = s->call, .owner = s->owner, .generation = s->generation};
        *s = empty;
        return rc;
    }
    s->bound = true;
    *out = (LitheTerminalPluginV1){sizeof *out, LITHE_TERM_ABI, features, start, viewport, pump, begin_close, &extras, configure, caret};
    return LITHE_TERM_OK;
}

static int32_t configure_settings(void *p, const uint8_t *json, uint32_t len) {
    Session *s = p;
    if (!s || !s->bound || !s->settings) return LITHE_TERM_GONE;
    if (!json || !len || len > LITHE_TERM_MAX_TEXT) return LITHE_TERM_INVALID;
    return settings_configure(s, json, len);
}

VIVA_PLUGIN_EXPORT int32_t lithe_native_terminal_settings_bind_v1(void *p, const LitheTerminalSettingsHostV1 *h, uint32_t capacity,
                                                                  LitheTerminalSettingsPluginV1 *out) {
    Session *s = p;
    if (!s || s->bound || !h || h->size < sizeof *h || h->abi != LITHE_TERM_ABI || h->binding != s->owner || !h->update ||
        !out || capacity < sizeof *out) return LITHE_TERM_INVALID;
    s->update = h->update;
    s->bound = s->settings = true;
    *out = (LitheTerminalSettingsPluginV1){sizeof *out, LITHE_TERM_ABI, configure_settings};
    return LITHE_TERM_OK;
}
