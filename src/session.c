// The stream, the parser and the screen's life cycle.
#include "session.h"

#include <time.h>
#include <unistd.h>

int64_t clock_ns(void) { return (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

bool grow(void *buffer, size_t *capacity, size_t need, size_t size) {
    if (need <= *capacity) return true;
    size_t next = need + need / 2 + 64;
    void *p = realloc(*(void **)buffer, next * size);
    if (!p) return false;
    *(void **)buffer = p;
    *capacity = next;
    return true;
}

bool session_mode(const Session *s, GhosttyMode mode) {
    GhosttyTerminalModeConfig config = {.mode = mode};
    return ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_MODE, &config) == GHOSTTY_SUCCESS && config.value;
}

bool session_alternate(const Session *s) {
    GhosttyTerminalScreen screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
    ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen);
    return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE;
}

GhosttyTerminalScrollbar session_scrollbar(const Session *s) {
    GhosttyTerminalScrollbar bar = {0};
    ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &bar);
    return bar;
}

bool session_scroll(Session *s, intptr_t rows) {
    uint64_t before = session_scrollbar(s).offset;
    GhosttyTerminalScrollViewport to = {.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, .value = {.delta = rows}};
    if (!rows || ghostty_terminal_scroll_viewport(s->term, to) != GHOSTTY_SUCCESS) return false;
    if (session_scrollbar(s).offset == before) return false;
    s->stale = true;
    return true;
}

bool session_scroll_bottom(Session *s) {
    uint64_t before = session_scrollbar(s).offset;
    ghostty_terminal_scroll_viewport(s->term, (GhosttyTerminalScrollViewport){.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM});
    if (session_scrollbar(s).offset == before) return false;
    return s->stale = true;
}

bool session_deselect(Session *s) {
    GhosttySelection selection;
    s->dragging = false;
    if (ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_SELECTION, &selection) != GHOSTTY_SUCCESS) return false;
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_SELECTION, NULL);
    return s->stale = true;
}

// A hidden terminal keeps consuming its stream and needs one redraw when shown.
void session_invalidate(Session *s) {
    s->stale = true;
    s->dirty = !s->visible;
    if (!s->dirty && !s->closing) s->wake(s->owner);
}

static void queue(Session *s, const uint8_t *data, size_t len) {
    if (s->broken || s->closing) return;
    if (len > LITHE_TERM_MAX_TEXT - s->pending_count) {
        s->broken = true;
        return;
    }
    memcpy(s->pending + s->pending_count, data, len);
    s->pending_count += len;
}

// Input and the terminal's replies share one queue. A partial write leaves the
// rest until the host reports that the stream is writable.
static void flush(Session *s) {
    if (s->blocked || s->broken || s->closing || !s->started || !s->pending_count) return;
    uint32_t n = 0;
    int32_t rc = s->stream.write(s->owner, s->pending, (uint32_t)s->pending_count, &n);
    if (rc == LITHE_TERM_LATER && !n) {
        s->blocked = true;
        return;
    }
    if (rc != LITHE_TERM_OK || !n || n > s->pending_count) {
        s->broken = true;
        return;
    }
    s->pending_count -= n;
    memmove(s->pending, s->pending + n, s->pending_count);
    s->blocked = s->pending_count > 0;
}

bool session_can_input(const Session *s) {
    return s->started && !s->closing && !s->ended && !s->broken && s->visible;
}

bool session_send(Session *s, const uint8_t *data, size_t len) {
    if (!session_can_input(s) || !len || len > LITHE_TERM_MAX_TEXT - s->pending_count) return false;
    queue(s, data, len);
    flush(s);
    return !s->broken;
}

bool session_input(Session *s, const uint8_t *data, size_t len) {
    if (!session_can_input(s) || !len || len > LITHE_TERM_MAX_TEXT - s->pending_count) return false;
    bool moved = session_deselect(s);
    moved = session_scroll_bottom(s) || moved;
    queue(s, data, len);
    flush(s);
    if (moved) session_invalidate(s);
    return !s->broken;
}

static void on_reply(GhosttyTerminal t, void *user, const uint8_t *data, size_t len) {
    (void)t;
    queue(user, data, len);
}

static void on_hold(GhosttyTerminal t, void *user, bool held) {
    (void)t;
    Session *s = user;
    s->held = held;
    s->held_since = clock_ns();
}

static bool on_size(GhosttyTerminal t, void *user, GhosttySizeReportSize *out) {
    (void)t;
    Session *s = user;
    if (!s->cols) return false;
    *out = (GhosttySizeReportSize){.rows = (uint16_t)s->rows_count, .columns = (uint16_t)s->cols,
        .cell_width = s->cell_px_w, .cell_height = s->cell_px_h};
    return true;
}

static bool on_scheme(GhosttyTerminal t, void *user, GhosttyColorScheme *out) {
    (void)t;
    Session *s = user;
    GhosttyColorRgb ground = {s->look.solid.r, s->look.solid.g, s->look.solid.b};
    *out = ghostty_color_perceived_luminance(&ground) > 0.5 ? GHOSTTY_COLOR_SCHEME_LIGHT : GHOSTTY_COLOR_SCHEME_DARK;
    return true;
}

static void apply_look(Session *s) {
    const Look *l = &s->look;
    GhosttyColorRgb fg = {l->foreground.r, l->foreground.g, l->foreground.b};
    GhosttyColorRgb bg = {l->solid.r, l->solid.g, l->solid.b};
    GhosttyColorRgb cursor = {l->cursor.r, l->cursor.g, l->cursor.b};
    bool blink = true;
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, l->palette);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, &l->shape);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &blink);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &l->scrollback);
}

int32_t session_open(Session *s) {
    image_setup();
    look_default(&s->look);
    s->pending = malloc(LITHE_TERM_MAX_TEXT);
    s->input = malloc(READ_SIZE);
    if (!s->pending || !s->input ||
        ghostty_terminal_new(NULL, &s->term, 80, 24) != GHOSTTY_SUCCESS ||
        ghostty_render_state_new(NULL, &s->render) != GHOSTTY_SUCCESS ||
        ghostty_render_state_row_iterator_new(NULL, &s->rows) != GHOSTTY_SUCCESS ||
        ghostty_render_state_row_cells_new(NULL, &s->cells) != GHOSTTY_SUCCESS ||
        ghostty_render_state_image_iterator_new(NULL, &s->images) != GHOSTTY_SUCCESS ||
        ghostty_key_encoder_new(NULL, &s->keys) != GHOSTTY_SUCCESS ||
        ghostty_key_event_new(NULL, &s->key_event) != GHOSTTY_SUCCESS ||
        ghostty_mouse_encoder_new(NULL, &s->mice) != GHOSTTY_SUCCESS ||
        ghostty_mouse_event_new(NULL, &s->mouse_event) != GHOSTTY_SUCCESS) return LITHE_TERM_FAILED;
    // The line limit the user chose decides; this only bounds very wide or styled output.
    size_t bytes = 512u << 20;
    uint64_t images = IMAGE_STORAGE;
    bool last_cell = true, yes = true;
    GhosttyTerminalModeConfig clusters = {.mode = GHOSTTY_MODE_GRAPHEME_CLUSTER, .value = true}; // as Ghostty itself
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_USERDATA, s);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &images);
    // Programs on this computer hand over files and shared memory, as Ghostty allows.
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE, &yes);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_SHARED_MEM, &yes);
    char temporary[1024];
    size_t length = confstr(_CS_DARWIN_USER_TEMP_DIR, temporary, sizeof temporary);
    if (length > 1 && length <= sizeof temporary) {
        GhosttyString directory = {(const uint8_t *)temporary, length - 1};
        ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_TEMP_FILE, &directory);
    }
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &clusters);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_MODE, &clusters);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_RENDER_HOLD, (const void *)on_hold);
    ghostty_mouse_encoder_set(s->mice, GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, &last_cell);
    // Clipboard callbacks stay unset: a program may neither read nor write the clipboard.
    apply_look(s);
    s->stale = true;
    return LITHE_TERM_OK;
}

void session_close(Session *s) {
    s->closing = true;
    for (int i = 0; i < 2; i++) ghostty_tracked_grid_ref_free(s->anchor[i]);
    ghostty_mouse_event_free(s->mouse_event);
    ghostty_mouse_encoder_free(s->mice);
    ghostty_key_event_free(s->key_event);
    ghostty_key_encoder_free(s->keys);
    ghostty_render_state_image_iterator_free(s->images);
    ghostty_render_state_row_cells_free(s->cells);
    ghostty_render_state_row_iterator_free(s->rows);
    ghostty_render_state_free(s->render);
    ghostty_terminal_free(s->term);
    free(s->pending);
    free(s->input);
    free(s->marked);
    free(s->grid_runs);
    free(s->frame.fills);
    free(s->frame.fill_rows);
    free(s->frame.runs);
    free(s->frame.text);
}

static uint32_t clamp(float value, uint32_t low, uint32_t high) {
    return value < low ? low : value > high ? high : (uint32_t)value;
}

// Gives the grid the cells that fit into the panel inside its margins.
static int32_t fit(Session *s, const LitheViewportV1 *v) {
    uint32_t cols = clamp((v->width - 2 * PAD_X) / s->look.cell_w, 2, MAX_COLS);
    uint32_t rows = clamp((v->height - 2 * PAD_Y) / s->look.cell_h, 1, MAX_ROWS);
    if (v->width < 2 * PAD_X) cols = 2;
    if (v->height < 2 * PAD_Y) rows = 1;
    uint32_t w = clamp(s->look.cell_w * v->width_px / v->width + 0.5f, 1, 1 << 16);
    uint32_t h = clamp(s->look.cell_h * v->height_px / v->height + 0.5f, 1, 1 << 16);
    if (cols == s->cols && rows == s->rows_count && w == s->cell_px_w && h == s->cell_px_h) return LITHE_TERM_OK;
    int32_t rc = s->stream.resize(s->owner, cols, rows, cols * w, rows * h);
    if (rc != LITHE_TERM_OK) return rc;
    if (ghostty_terminal_resize(s->term, (uint16_t)cols, (uint16_t)rows, w, h) != GHOSTTY_SUCCESS) return LITHE_TERM_FAILED;
    s->cols = cols;
    s->rows_count = rows;
    s->cell_px_w = w;
    s->cell_px_h = h;
    s->stale = true;
    return LITHE_TERM_OK;
}

int32_t session_configure(Session *s, const uint8_t *json, uint32_t len) {
    if (s->closing) return LITHE_TERM_GONE;
    Look next;
    if (!look_parse(&next, json, len)) return LITHE_TERM_INVALID;
    s->look = next;
    apply_look(s);
    if (s->view.width) {
        int32_t rc = fit(s, &s->view);
        if (rc != LITHE_TERM_OK) return rc;
    }
    session_invalidate(s);
    if (s->dirty && s->pending_count) s->wake(s->owner); // for the pump alone
    return LITHE_TERM_OK;
}

int32_t session_viewport(Session *s, const LitheViewportV1 *v) {
    if (s->closing) return LITHE_TERM_GONE;
    bool focused = s->focused;
    if (!v->width || !v->height || !v->width_px || !v->height_px) {
        if (v->visible) return LITHE_TERM_INVALID;
        // Keep the last good grid during a hidden layout pass.
        s->visible = s->focused = s->bar_dragging = s->on_surface = false;
    } else {
        int32_t rc = fit(s, v);
        if (rc != LITHE_TERM_OK) return rc;
        s->view = *v;
        s->visible = v->visible != 0;
        s->focused = v->focused != 0;
        if (s->visible && s->dirty) session_invalidate(s);
    }
    if (focused != s->focused && s->started && !s->ended && session_mode(s, GHOSTTY_MODE_FOCUS_EVENT)) {
        uint8_t data[16];
        size_t n = 0;
        if (ghostty_focus_encode(s->focused ? GHOSTTY_FOCUS_GAINED : GHOSTTY_FOCUS_LOST, data, sizeof data, &n) == GHOSTTY_SUCCESS)
            queue(s, data, n);
        flush(s);
    }
    return LITHE_TERM_OK;
}

// Programs that ask the terminal for its name know Ghostty, not the library's own "libghostty".
static GhosttyString on_version(GhosttyTerminal term, void *user) {
    (void)term;
    (void)user;
    static const char name[] = "ghostty " GHOSTTY_VT_VERSION;
    return (GhosttyString){(const uint8_t *)name, sizeof name - 1};
}

int32_t session_start(Session *s) {
    // The desktop puts the name into the environment of the shell, where most programs look for it.
    static const char ready[] = "{\"event\":\"ready\",\"program\":\"ghostty\",\"programVersion\":\"" GHOSTTY_VT_VERSION "\"}";
    if (s->started || s->closing) return LITHE_TERM_INVALID;
    s->started = true;
    // Nothing shown before the start may be answered.
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)on_reply);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_SIZE, (const void *)on_size);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_XTVERSION, (const void *)on_version);
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, (const void *)on_scheme);
    s->emit(s->owner, (const uint8_t *)ready, sizeof ready - 1);
    return LITHE_TERM_OK;
}

int32_t session_begin_close(Session *s) {
    if (s->closing) return LITHE_TERM_GONE;
    s->closing = true;
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_WRITE_PTY, NULL);
    s->pending_count = 0;
    s->blocked = false;
    return LITHE_TERM_OK;
}

static int32_t drain(Session *s, int64_t deadline, bool *changed, bool *progress, bool *resume) {
    static const char drained[] = "{\"event\":\"drained\"}";
    for (int turn = 0;; turn++) {
        // Leave room for replies while the stream takes no writes.
        if (s->pending_count >= LITHE_TERM_MAX_TEXT / 2) return LITHE_TERM_OK;
        if (turn == 64 || (turn && clock_ns() > deadline)) {
            *resume = true;
            return LITHE_TERM_OK;
        }
        if (s->input_at == s->input_count) {
            uint32_t n = 0;
            int32_t rc = s->stream.read(s->owner, s->input, READ_SIZE, &n);
            if (rc == LITHE_TERM_LATER && !n) {
                s->reading = false;
                return LITHE_TERM_OK;
            }
            if (rc == LITHE_TERM_EOF && !n) {
                s->reading = false;
                s->ended = *changed = true;
                s->emit(s->owner, (const uint8_t *)drained, sizeof drained - 1);
                return LITHE_TERM_OK;
            }
            if (rc != LITHE_TERM_OK || !n || n > READ_SIZE) return LITHE_TERM_FAILED;
            *progress = true;
            s->input_at = 0;
            s->input_count = n;
        }
        uint32_t n = s->input_count - s->input_at;
        if (n > PARSE_SIZE) n = PARSE_SIZE;
        image_feed(s, s->input + s->input_at, n);
        s->input_at += n;
        s->link = false; // its cells may have moved
        *changed = true;
        flush(s);
        if (s->broken) return LITHE_TERM_FAILED;
    }
}

int32_t session_pump(Session *s, uint32_t events, uint32_t budget_us) {
    const uint32_t known = LITHE_TERM_READABLE | LITHE_TERM_WRITABLE | LITHE_TERM_TICK;
    if (!budget_us || !events || events & ~known) return LITHE_TERM_INVALID;
    if (!s->started) return s->closing ? LITHE_TERM_OK : LITHE_TERM_GONE;
    int64_t deadline = clock_ns() + budget_us * 1000ll;
    if (events & LITHE_TERM_WRITABLE) s->blocked = false;
    flush(s);
    if (s->broken) return LITHE_TERM_FAILED;
    s->reading |= (events & LITHE_TERM_READABLE) != 0;
    if (!s->reading || s->ended) return LITHE_TERM_OK;
    bool changed = false, progress = false, resume = false;
    int32_t rc = drain(s, deadline, &changed, &progress, &resume);
    if (changed) {
        s->stale = true;
        if (!s->visible) s->dirty = true;
    }
    // The host redraws after a read by itself, but not for a buffered rest or the end.
    if (resume || (changed && !progress && s->visible && !s->closing)) s->wake(s->owner);
    return rc;
}

// The number of bytes of the UTF-8 character at p, or 0 for an invalid one.
static uint32_t rune(const uint8_t *p, size_t left, uint32_t *out) {
    uint32_t n = p[0] < 0x80 ? 1 : p[0] >= 0xc2 && p[0] < 0xe0 ? 2 : p[0] >= 0xe0 && p[0] < 0xf0 ? 3 :
        p[0] >= 0xf0 && p[0] < 0xf5 ? 4 : 0;
    if (!n || n > left) return 0;
    uint32_t r = n == 1 ? p[0] : p[0] & (0x7f >> n);
    for (uint32_t i = 1; i < n; i++) {
        if ((p[i] & 0xc0) != 0x80) return 0;
        r = r << 6 | (p[i] & 0x3f);
    }
    if ((n == 3 && r < 0x800) || (n == 4 && (r < 0x10000 || r > 0x10ffff)) || (r >= 0xd800 && r < 0xe000)) return 0;
    *out = r;
    return n;
}

static bool is_control(uint32_t r) {
    return (r < 0x20 && r != '\t' && r != '\r' && r != '\n') || (r >= 0x7f && r < 0xa0);
}

int32_t session_prefill(Session *s, const uint8_t *text, uint32_t len) {
    if (s->started || s->closing) return LITHE_TERM_GONE;
    if (len > LITHE_TERM_MAX_TEXT || (!text && len)) return LITHE_TERM_INVALID;
    // The whole text is checked before the screen changes. C1 controls start sequences too.
    for (uint32_t i = 0, n = 0, r = 0; i < len; i += n)
        if (!(n = rune(text + i, len - i, &r)) || is_control(r)) return LITHE_TERM_INVALID;
    for (uint32_t from = 0, i = 0; i < len; i++) {
        if (text[i] != '\n' && i + 1 < len) continue;
        uint32_t end = text[i] == '\n' ? i : i + 1;
        if (end > from && text[i] == '\n' && text[end - 1] == '\r') end--;
        ghostty_terminal_vt_write(s->term, text + from, end - from);
        ghostty_terminal_vt_write(s->term, (const uint8_t *)"\r\n", 2);
        from = i + 1;
    }
    if (len) session_invalidate(s);
    return LITHE_TERM_OK;
}

// Plain text of a range, or of the whole screen with its history. Free with free().
char *session_text(Session *s, const GhosttySelection *selection, size_t *len) {
    GhosttyFormatter f = NULL;
    GhosttyFormatterFormat plain = GHOSTTY_FORMATTER_FORMAT_PLAIN;
    bool yes = true;
    uint8_t *data = NULL;
    size_t n = 0;
    char *text = NULL;
    if (ghostty_formatter_terminal_new(NULL, &f, s->term) != GHOSTTY_SUCCESS) return NULL;
    if (ghostty_formatter_set(f, GHOSTTY_FORMATTER_OPT_EMIT, &plain) == GHOSTTY_SUCCESS &&
        ghostty_formatter_set(f, GHOSTTY_FORMATTER_OPT_UNWRAP, &yes) == GHOSTTY_SUCCESS &&
        ghostty_formatter_set(f, GHOSTTY_FORMATTER_OPT_TRIM, &yes) == GHOSTTY_SUCCESS &&
        ghostty_formatter_set(f, GHOSTTY_FORMATTER_OPT_SELECTION, selection) == GHOSTTY_SUCCESS &&
        ghostty_formatter_format_alloc(f, NULL, &data, &n) == GHOSTTY_SUCCESS && (text = malloc(n + 1))) {
        size_t out = 0;
        bool picture = false;
        for (size_t i = 0; i < n;) { // the host takes no control characters but these three
            uint32_t r = 0, size = rune(data + i, n - i, &r);
            if (!size) { i++; continue; }
            // A cell of a picture is no text, nor are the marks that number it.
            picture = r == PLACEHOLDER || (picture && !ghostty_unicode_codepoint_width(r) && !is_control(r));
            if (!is_control(r) && !picture) {
                memcpy(text + out, data + i, size);
                out += size;
            }
            i += size;
        }
        text[*len = out] = 0;
    }
    if (data) ghostty_free(NULL, data, n);
    ghostty_formatter_free(f);
    return text;
}

int32_t session_snapshot(Session *s, uint8_t *dst, uint32_t cap, uint32_t *n) {
    if (!s->started) return LITHE_TERM_GONE;
    if (!dst || !n || !cap || cap > LITHE_TERM_MAX_TEXT) return LITHE_TERM_INVALID;
    size_t len = 0;
    char *text = session_text(s, NULL, &len);
    if (!text) return LITHE_TERM_FAILED;
    size_t from = len > cap ? len - cap : 0; // the end is what matters
    while (from < len && (text[from] & 0xc0) == 0x80) from++;
    memcpy(dst, text + from, len - from);
    *n = (uint32_t)(len - from);
    free(text);
    return LITHE_TERM_OK;
}

int32_t session_copy(Session *s, uint8_t *dst, uint32_t cap, uint32_t *n) {
    if (!s->started || s->closing) return LITHE_TERM_GONE;
    if (!dst || !n || !cap || cap > LITHE_TERM_MAX_TEXT) return LITHE_TERM_INVALID;
    GhosttySelection selection;
    if (ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_SELECTION, &selection) != GHOSTTY_SUCCESS) {
        *n = 0;
        return LITHE_TERM_OK;
    }
    size_t len = 0;
    char *text = session_text(s, &selection, &len);
    if (!text) return LITHE_TERM_FAILED;
    if (len > cap) {
        len = cap;
        while (len && (text[len] & 0xc0) == 0x80) len--;
    }
    memcpy(dst, text, len);
    *n = (uint32_t)len;
    free(text);
    return LITHE_TERM_OK;
}

int32_t session_clear(Session *s) {
    if (!s->started || s->closing) return LITHE_TERM_GONE;
    // Neither the prompt nor the other screen may show up in a later snapshot.
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_SELECTION, NULL);
    ghostty_terminal_reset(s->term);
    s->dragging = s->anchored = s->bar_dragging = s->link = false;
    session_invalidate(s);
    return LITHE_TERM_OK;
}
