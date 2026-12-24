// Keys, text and pointer events from the desktop.
#include "session.h"

#include <math.h>

static bool active(const Session *s, uint64_t owner, uint64_t generation) {
    return s && s->bound && !s->settings && s->owner == owner && s->generation == generation;
}

static GhosttyKey named_key(uint32_t code) {
    static const uint8_t keys[] = {
        [VIVA_KEYCODE_TAB] = GHOSTTY_KEY_TAB, [VIVA_KEYCODE_ENTER] = GHOSTTY_KEY_ENTER,
        [VIVA_KEYCODE_SPACE] = GHOSTTY_KEY_SPACE, [VIVA_KEYCODE_ESCAPE] = GHOSTTY_KEY_ESCAPE,
        [VIVA_KEYCODE_LEFT] = GHOSTTY_KEY_ARROW_LEFT, [VIVA_KEYCODE_RIGHT] = GHOSTTY_KEY_ARROW_RIGHT,
        [VIVA_KEYCODE_UP] = GHOSTTY_KEY_ARROW_UP, [VIVA_KEYCODE_DOWN] = GHOSTTY_KEY_ARROW_DOWN,
        [VIVA_KEYCODE_HOME] = GHOSTTY_KEY_HOME, [VIVA_KEYCODE_END] = GHOSTTY_KEY_END,
        [VIVA_KEYCODE_BACKSPACE] = GHOSTTY_KEY_BACKSPACE, [VIVA_KEYCODE_DELETE] = GHOSTTY_KEY_DELETE,
        [VIVA_KEYCODE_PAGE_UP] = GHOSTTY_KEY_PAGE_UP, [VIVA_KEYCODE_PAGE_DOWN] = GHOSTTY_KEY_PAGE_DOWN,
        [VIVA_KEYCODE_INSERT] = GHOSTTY_KEY_INSERT,
        [VIVA_KEYCODE_SHIFT_LEFT] = GHOSTTY_KEY_SHIFT_LEFT, [VIVA_KEYCODE_SHIFT_RIGHT] = GHOSTTY_KEY_SHIFT_RIGHT,
        [VIVA_KEYCODE_CONTROL_LEFT] = GHOSTTY_KEY_CONTROL_LEFT, [VIVA_KEYCODE_CONTROL_RIGHT] = GHOSTTY_KEY_CONTROL_RIGHT,
        [VIVA_KEYCODE_ALT_LEFT] = GHOSTTY_KEY_ALT_LEFT, [VIVA_KEYCODE_ALT_RIGHT] = GHOSTTY_KEY_ALT_RIGHT,
        [VIVA_KEYCODE_META_LEFT] = GHOSTTY_KEY_META_LEFT, [VIVA_KEYCODE_META_RIGHT] = GHOSTTY_KEY_META_RIGHT,
        [VIVA_KEYCODE_CAPS_LOCK] = GHOSTTY_KEY_CAPS_LOCK,
    };
    if (code >= VIVA_KEYCODE_F1 && code < VIVA_KEYCODE_F1 + 12) return GHOSTTY_KEY_F1 + (code - VIVA_KEYCODE_F1);
    return code < sizeof keys ? keys[code] : GHOSTTY_KEY_UNIDENTIFIED;
}

static GhosttyKey letter_key(char c) {
    static const char punctuation[] = "`\\[],=-.';/";
    static const uint8_t keys[] = {GHOSTTY_KEY_BACKQUOTE, GHOSTTY_KEY_BACKSLASH, GHOSTTY_KEY_BRACKET_LEFT, GHOSTTY_KEY_BRACKET_RIGHT,
        GHOSTTY_KEY_COMMA, GHOSTTY_KEY_EQUAL, GHOSTTY_KEY_MINUS, GHOSTTY_KEY_PERIOD, GHOSTTY_KEY_QUOTE, GHOSTTY_KEY_SEMICOLON, GHOSTTY_KEY_SLASH};
    if (c >= 'a' && c <= 'z') return GHOSTTY_KEY_A + (c - 'a');
    if (c >= 'A' && c <= 'Z') return GHOSTTY_KEY_A + (c - 'A');
    if (c >= '0' && c <= '9') return GHOSTTY_KEY_DIGIT_0 + (c - '0');
    const char *at = c ? strchr(punctuation, c) : NULL;
    return at ? keys[at - punctuation] : GHOSTTY_KEY_UNIDENTIFIED;
}

static uint8_t kitty_flags(const Session *s) {
    uint8_t flags = 0;
    ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &flags);
    return flags;
}

bool keyboard_whole(const Session *s) {
    return kitty_flags(s) & (GHOSTTY_KITTY_KEY_REPORT_EVENTS | GHOSTTY_KITTY_KEY_REPORT_ALL);
}

// The character, when the text is just one.
static uint32_t only_rune(VivaStr t) {
    uint8_t c = t.len ? (uint8_t)t.data[0] : 0;
    uint32_t n = c < 0x80 ? 1 : c < 0xe0 ? 2 : c < 0xf0 ? 3 : 4, r = n == 1 ? c : c & (0x7f >> n);
    if (t.len != n) return 0;
    for (uint32_t i = 1; i < n; i++) r = r << 6 | ((uint8_t)t.data[i] & 0x3f);
    return r;
}

static bool key_input(Session *s, uint32_t code, uint32_t mods, VivaStr text, VivaStr typed, GhosttyKeyAction action) {
    if (!session_can_input(s)) return false;
    uint8_t flags = kitty_flags(s);
    bool release = action == GHOSTTY_KEY_ACTION_RELEASE;
    if (release && !(flags & GHOSTTY_KITTY_KEY_REPORT_EVENTS)) return false;
    if (mods & VIVA_MODIFIER_META && !flags) {
        // The desktop and the system own these chords, but for the line editing keys of macOS terminals.
        const uint8_t line = code == VIVA_KEYCODE_LEFT ? 0x01 : code == VIVA_KEYCODE_RIGHT ? 0x05 : code == VIVA_KEYCODE_BACKSPACE ? 0x15 : 0;
        return PRIMARY == VIVA_MODIFIER_META && line && mods == VIVA_MODIFIER_META && session_input(s, &line, 1);
    }
    GhosttyKey key = named_key(code);
    uint32_t plain = 0;
    GhosttyString utf8 = {0};
    GhosttyMods consumed = 0;
    if (code == VIVA_KEYCODE_SPACE) {
        plain = ' ';
        utf8 = (GhosttyString){(const uint8_t *)" ", 1};
    } else if (key == GHOSTTY_KEY_UNIDENTIFIED) {
        if (!text.len) return false;
        plain = only_rune(text);
        if (plain < 0x80) key = letter_key((char)plain);
        if (plain >= 'A' && plain <= 'Z') plain += 'a' - 'A';
        // Option as Meta sends the letter itself, not what Option composes with it.
        VivaStr shown = mods & (VIVA_MODIFIER_ALT | VIVA_MODIFIER_CONTROL) || !typed.len ? text : typed;
        if ((uint8_t)shown.data[0] >= 0x20 && shown.data[0] != 0x7f) utf8 = (GhosttyString){(const uint8_t *)shown.data, shown.len};
        if (utf8.len && shown.data == typed.data) consumed = mods & VIVA_MODIFIER_SHIFT; // it is in the text already
    }
    GhosttyOptionAsAlt option = GHOSTTY_OPTION_AS_ALT_TRUE; // the desktop delivers an Option chord only when it is meant so
    ghostty_key_encoder_set_from_terminal(s->keys, s->term);
    ghostty_key_encoder_set(s->keys, GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &option);
    ghostty_key_event_set_action(s->key_event, action);
    ghostty_key_event_set_key(s->key_event, key);
    ghostty_key_event_set_mods(s->key_event, (GhosttyMods)mods); // both use the same four bits
    ghostty_key_event_set_consumed_mods(s->key_event, consumed);
    ghostty_key_event_set_unshifted_codepoint(s->key_event, plain);
    ghostty_key_event_set_utf8(s->key_event, utf8);
    uint8_t data[256];
    size_t n = 0;
    GhosttyResult rc = ghostty_key_encoder_encode(s->keys, s->key_event, data, sizeof data, &n);
    ghostty_key_event_set_utf8(s->key_event, (GhosttyString){0});
    if (rc != GHOSTTY_SUCCESS || !n) return false;
    // Letting go of a key, or holding Shift to select, leaves the view where it is.
    bool modifier = code >= VIVA_KEYCODE_SHIFT_LEFT && code <= VIVA_KEYCODE_META_RIGHT;
    return release || modifier ? session_send(s, data, n) : session_input(s, data, n);
}

int32_t VIVA_CALL on_key(uint64_t owner, uint64_t generation, const VivaKeyEvent *e, void *user) {
    Session *s = user;
    if (!active(s, owner, generation) || !e || e->size != sizeof *e || e->modifiers > 0xf) return 0;
    // Ordinary text comes through on_text, unless the program wants to see every key.
    if (!s->whole_keyboard && (e->flags & VIVA_KEY_RELEASE || (!e->key && !(e->modifiers & ~VIVA_MODIFIER_SHIFT)))) return 0;
    return key_input(s, e->key, e->modifiers, e->text, e->typed, e->flags & VIVA_KEY_RELEASE ? GHOSTTY_KEY_ACTION_RELEASE :
        e->flags & VIVA_KEY_REPEAT ? GHOSTTY_KEY_ACTION_REPEAT : GHOSTTY_KEY_ACTION_PRESS);
}

static void compose(Session *s, const char *text, uint32_t len) {
    uint32_t cells = 0;
    for (uint32_t i = 0; i < len;) {
        uint8_t c = (uint8_t)text[i];
        uint32_t n = c < 0x80 ? 1 : c < 0xe0 ? 2 : c < 0xf0 ? 3 : 4, r = n == 1 ? c : c & (0x7f >> n);
        for (uint32_t k = 1; k < n && i + k < len; k++) r = r << 6 | ((uint8_t)text[i + k] & 0x3f);
        cells += ghostty_unicode_codepoint_width(r);
        i += n;
    }
    if (cells != s->composing) {
        s->composing = cells;
        session_invalidate(s);
    }
}

static bool paste(Session *s, VivaStr text) {
    char *data = malloc(text.len + 1u); // the encoder replaces unsafe bytes in place
    if (!data) return false;
    if (text.len) memcpy(data, text.data, text.len);
    bool bracketed = session_mode(s, GHOSTTY_MODE_BRACKETED_PASTE), sent = false;
    size_t n = 0;
    ghostty_paste_encode(data, text.len, bracketed, NULL, 0, &n);
    uint8_t *out = n ? malloc(n) : NULL;
    if (out && ghostty_paste_encode(data, text.len, bracketed, out, n, &n) == GHOSTTY_SUCCESS) sent = session_input(s, out, n);
    free(out);
    free(data);
    return sent || !n;
}

static uint32_t rune_count(VivaStr text) {
    uint32_t n = 0;
    for (uint32_t i = 0; i < text.len; i++) n += (text.data[i] & 0xc0) != 0x80;
    return n;
}

int32_t VIVA_CALL on_text(uint64_t owner, uint64_t generation, const VivaTextEvent *e, VivaTextState *state, void *user) {
    Session *s = user;
    if (!active(s, owner, generation) || !e || e->size != sizeof *e || !state || state->size != sizeof *state ||
        e->text.len > LITHE_TERM_MAX_TEXT || (e->text.len && !e->text.data) || !session_can_input(s)) return VIVA_ERR_INVALID_ARG;
    VivaTextState next = {.size = state->size};
    bool sent = true;
    uint32_t code = 0;
    bool marking = e->kind == VIVA_TEXT_EVENT_SET_MARKED;
    compose(s, e->text.data, marking ? e->text.len : 0);
    switch (e->kind) {
    case VIVA_TEXT_EVENT_SET_MARKED: {
        uint32_t n = rune_count(e->text);
        if (e->marked_start > n || e->marked_end > n) return VIVA_ERR_INVALID_ARG;
        if (!n) break;
        char *copy = realloc(s->marked, e->text.len); // Viva reads it after this returns
        if (!copy) return VIVA_ERR_INTERNAL;
        memcpy(copy, e->text.data, e->text.len);
        s->marked = copy;
        next.value = (VivaStr){copy, e->text.len, 0};
        next.flags = VIVA_TEXT_STATE_COMPOSING;
        next.composition_end = n;
        next.selection_start = e->marked_start;
        next.selection_end = e->marked_end;
        break;
    }
    case VIVA_TEXT_EVENT_INSERT:
        sent = !e->text.len || session_input(s, (const uint8_t *)e->text.data, e->text.len);
        break;
    case VIVA_TEXT_EVENT_PASTE:
    case VIVA_TEXT_EVENT_PASTE_NO_TEXT:
        sent = paste(s, e->text);
        break;
    case VIVA_TEXT_EVENT_COMMAND:
        switch (e->command) {
        case VIVA_TEXT_COMMAND_INSERT_NEWLINE:
        case VIVA_TEXT_COMMAND_INSERT_LINE_BREAK: code = VIVA_KEYCODE_ENTER; break;
        case VIVA_TEXT_COMMAND_INSERT_TAB: code = VIVA_KEYCODE_TAB; break;
        case VIVA_TEXT_COMMAND_DELETE_BACKWARD: code = VIVA_KEYCODE_BACKSPACE; break;
        case VIVA_TEXT_COMMAND_DELETE_FORWARD: code = VIVA_KEYCODE_DELETE; break;
        default: return VIVA_ERR_INVALID_ARG;
        }
        sent = key_input(s, code, 0, (VivaStr){0}, (VivaStr){0}, GHOSTTY_KEY_ACTION_PRESS);
        break;
    case VIVA_TEXT_EVENT_UNMARK:
    case VIVA_TEXT_EVENT_CANCEL_COMPOSITION:
        break;
    default:
        return VIVA_ERR_INVALID_ARG;
    }
    if (!sent) return VIVA_ERR_INTERNAL;
    *state = next;
    return VIVA_OK;
}

typedef struct { uint16_t x; uint32_t y; float fx, fy; } Cell; // of the viewport, with the place inside the cell

static Cell cell_at(const Session *s, float x, float y) {
    float cx = (x - s->view.origin_x - PAD_X) / s->look.cell_w, cy = (y - s->view.origin_y - PAD_Y) / s->look.cell_h;
    cx = fmaxf(0, fminf(cx, (float)s->cols - 0.01f));
    cy = fmaxf(0, fminf(cy, (float)s->rows_count - 0.01f));
    return (Cell){(uint16_t)cx, (uint32_t)cy, cx - floorf(cx), cy - floorf(cy)};
}

static bool ref_at(const Session *s, Cell at, GhosttyGridRef *ref) {
    GhosttyPoint p = {.tag = GHOSTTY_POINT_TAG_VIEWPORT, .value = {.coordinate = {at.x, at.y}}};
    if (ghostty_terminal_grid_ref(s->term, p, ref) != GHOSTTY_SUCCESS) return false;
    GhosttyCell cell = 0;
    GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
    ghostty_grid_ref_cell(ref, &cell);
    ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide);
    if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL && ref->x) ref->x--;
    return true;
}

static GhosttyPointCoordinate screen_point(const Session *s, const GhosttyGridRef *ref) {
    GhosttyPointCoordinate p = {0};
    ghostty_terminal_point_from_grid_ref(s->term, ref, GHOSTTY_POINT_TAG_SCREEN, &p);
    return p;
}

static bool before(GhosttyPointCoordinate a, GhosttyPointCoordinate b) { return a.y < b.y || (a.y == b.y && a.x < b.x); }

// The cell, word or line around a cell, first end first.
static void unit_at(const Session *s, GhosttyGridRef ref, GhosttySelection *out) {
    *out = (GhosttySelection){.start = ref, .end = ref};
    GhosttySelection found;
    if (s->unit == 1) {
        GhosttyTerminalSelectWordOptions o = GHOSTTY_INIT_SIZED(GhosttyTerminalSelectWordOptions);
        o.ref = ref;
        if (ghostty_terminal_select_word(s->term, &o, &found) == GHOSTTY_SUCCESS) *out = found;
    } else if (s->unit == 2) {
        GhosttyTerminalSelectLineOptions o = GHOSTTY_INIT_SIZED(GhosttyTerminalSelectLineOptions);
        o.ref = ref;
        if (ghostty_terminal_select_line(s->term, &o, &found) == GHOSTTY_SUCCESS) *out = found;
    }
}

static void track(Session *s, int i, const GhosttyGridRef *ref) {
    GhosttyPoint p = {.tag = GHOSTTY_POINT_TAG_SCREEN, .value = {.coordinate = screen_point(s, ref)}};
    if (s->anchor[i]) ghostty_tracked_grid_ref_set(s->anchor[i], s->term, p);
    else ghostty_terminal_grid_ref_track(s->term, p, &s->anchor[i]);
}

static bool anchor(const Session *s, int i, GhosttyGridRef *out) {
    return s->anchored && s->anchor[i] && ghostty_tracked_grid_ref_has_value(s->anchor[i]) &&
        ghostty_tracked_grid_ref_snapshot(s->anchor[i], out) == GHOSTTY_SUCCESS;
}

// Selects from the anchor to a cell, both with their whole word or line.
static void select_to(Session *s, GhosttyGridRef ref) {
    GhosttyGridRef first, last;
    GhosttySelection to, selection;
    if (!anchor(s, 0, &first) || !anchor(s, 1, &last)) return;
    unit_at(s, ref, &to);
    if (before(screen_point(s, &ref), screen_point(s, &first))) selection = (GhosttySelection){last, to.start, s->block};
    else selection = (GhosttySelection){first, to.end, s->block};
    ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_SELECTION, &selection);
}

// Shift and a click move the nearer end of the selection.
static bool extend(Session *s, GhosttyGridRef ref) {
    GhosttySelection now, ordered;
    s->unit = 0;
    s->block = false;
    if (ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_SELECTION, &now) == GHOSTTY_SUCCESS &&
        ghostty_terminal_selection_ordered(s->term, &now, GHOSTTY_SELECTION_ORDER_FORWARD, &ordered) == GHOSTTY_SUCCESS) {
        GhosttyPointCoordinate p = screen_point(s, &ref), a = screen_point(s, &ordered.start), b = screen_point(s, &ordered.end);
        int64_t to_start = ((int64_t)p.y - a.y) * MAX_COLS + p.x - a.x, to_end = ((int64_t)b.y - p.y) * MAX_COLS + b.x - p.x;
        const GhosttyGridRef *far = to_start < to_end ? &ordered.end : &ordered.start;
        track(s, 0, far);
        track(s, 1, far);
        s->anchored = true;
    }
    GhosttyGridRef from;
    if (!anchor(s, 0, &from)) return false;
    s->dragging = true;
    select_to(s, ref);
    return true;
}

// The link under a cell: an OSC 8 one, or on demand the run of text around it,
// which the desktop reads as an address, a file or a class. Free with free().
static char *link_at(Session *s, GhosttyGridRef ref, bool guess, bool *uri, size_t *len, GhosttySelection *range) {
    static const uint32_t bounds[] = {0, ' ', '\t', '"', '\'', '`', '<', '>', '|', 0x2502, 0x3000};
    GhosttyCell cell = 0;
    bool linked = false;
    size_t n = 0;
    ghostty_grid_ref_cell(&ref, &cell);
    ghostty_cell_get(cell, GHOSTTY_CELL_DATA_HAS_HYPERLINK, &linked);
    if (linked && ghostty_grid_ref_hyperlink_uri(&ref, NULL, 0, &n) == GHOSTTY_OUT_OF_SPACE) {
        char *text = malloc(n);
        if (text && ghostty_grid_ref_hyperlink_uri(&ref, (uint8_t *)text, n, &n) == GHOSTTY_SUCCESS) {
            // Underline the neighbours on this row that carry a link too.
            *range = (GhosttySelection){.start = ref, .end = ref};
            for (GhosttyGridRef at = ref; at.x > 0;) {
                at.x--;
                if (ghostty_grid_ref_cell(&at, &cell) || ghostty_cell_get(cell, GHOSTTY_CELL_DATA_HAS_HYPERLINK, &linked) || !linked) break;
                range->start = at;
            }
            for (GhosttyGridRef at = ref; at.x + 1u < s->cols;) {
                at.x++;
                if (ghostty_grid_ref_cell(&at, &cell) || ghostty_cell_get(cell, GHOSTTY_CELL_DATA_HAS_HYPERLINK, &linked) || !linked) break;
                range->end = at;
            }
            *uri = true;
            *len = n;
            return text;
        }
        free(text);
        return NULL;
    }
    GhosttyTerminalSelectWordOptions o = GHOSTTY_INIT_SIZED(GhosttyTerminalSelectWordOptions);
    o.ref = ref;
    o.boundary_codepoints = bounds;
    o.boundary_codepoints_len = sizeof bounds / sizeof *bounds;
    bool has_text = false;
    ghostty_cell_get(cell, GHOSTTY_CELL_DATA_HAS_TEXT, &has_text);
    if (!guess || !has_text || ghostty_terminal_select_word(s->term, &o, range) != GHOSTTY_SUCCESS) return NULL;
    char *text = session_text(s, range, len);
    if (!text) return NULL;
    char *web = strstr(text, "https://");
    if (!web) web = strstr(text, "http://");
    if (!web) web = strstr(text, "file://");
    if ((*uri = web != NULL)) { // without the bracket before it and the punctuation after it
        *len -= (size_t)(web - text);
        memmove(text, web, *len + 1);
        while (*len && strchr(".,;:!?]}*", text[*len - 1])) text[--*len] = 0;
        if (*len && text[*len - 1] == ')' && !strchr(text, '(')) text[--*len] = 0;
    }
    if (*len && strspn(text, " \r\n\t|`'\"<>") != *len) return text;
    free(text);
    return NULL;
}

static bool hover_link(Session *s, uint32_t kind, Cell at, uint32_t mods, bool blocked) {
    if (kind != VIVA_POINTER_MOVE && kind != VIVA_POINTER_EXIT) return false;
    bool had = s->link;
    GhosttyPointCoordinate from = s->link_from, to = s->link_to;
    s->link = false;
    GhosttyGridRef ref;
    if (kind == VIVA_POINTER_MOVE && !blocked && !(mods & VIVA_MODIFIER_SHIFT) && ref_at(s, at, &ref)) {
        bool uri = false;
        size_t len = 0;
        GhosttySelection range;
        char *text = link_at(s, ref, mods & PRIMARY, &uri, &len, &range);
        s->link = text &&
            ghostty_terminal_point_from_grid_ref(s->term, &range.start, GHOSTTY_POINT_TAG_VIEWPORT, &s->link_from) == GHOSTTY_SUCCESS &&
            ghostty_terminal_point_from_grid_ref(s->term, &range.end, GHOSTTY_POINT_TAG_VIEWPORT, &s->link_to) == GHOSTTY_SUCCESS;
        free(text);
    }
    return had != s->link || (had && (from.x != s->link_from.x || from.y != s->link_from.y || to.x != s->link_to.x || to.y != s->link_to.y));
}

static bool mouse_tracking(const Session *s) {
    bool on = false;
    ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &on);
    return on;
}

static void mouse_report(Session *s, GhosttyMouseAction action, uint32_t button, uint32_t mods, Cell at) {
    GhosttyMouseEncoderSize size = GHOSTTY_INIT_SIZED(GhosttyMouseEncoderSize);
    size.screen_width = s->cols * s->cell_px_w;
    size.screen_height = s->rows_count * s->cell_px_h;
    size.cell_width = s->cell_px_w;
    size.cell_height = s->cell_px_h;
    bool pressed = s->mouse_button != 0;
    ghostty_mouse_encoder_set_from_terminal(s->mice, s->term);
    ghostty_mouse_encoder_set(s->mice, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size);
    ghostty_mouse_encoder_set(s->mice, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &pressed);
    ghostty_mouse_event_set_action(s->mouse_event, action);
    if (button) ghostty_mouse_event_set_button(s->mouse_event, (GhosttyMouseButton)button);
    else ghostty_mouse_event_clear_button(s->mouse_event);
    ghostty_mouse_event_set_mods(s->mouse_event, (GhosttyMods)(mods & ~VIVA_MODIFIER_META));
    // Cells keep their exact column: a fraction of a pixel for each would add up.
    ghostty_mouse_event_set_position(s->mouse_event, (GhosttyMousePosition){(at.x + at.fx) * s->cell_px_w, (at.y + at.fy) * s->cell_px_h});
    uint8_t data[128];
    size_t n = 0;
    if (ghostty_mouse_encoder_encode(s->mice, s->mouse_event, data, sizeof data, &n) == GHOSTTY_SUCCESS && n) session_input(s, data, n);
}

static bool mouse_pointer(Session *s, const VivaPointerEvent *e, Cell at) {
    static const uint8_t buttons[] = {0, GHOSTTY_MOUSE_BUTTON_LEFT, GHOSTTY_MOUSE_BUTTON_RIGHT, GHOSTTY_MOUSE_BUTTON_MIDDLE};
    if (s->dragging) return false;
    if (!session_can_input(s)) {
        s->mouse_button = 0;
        return false;
    }
    switch (e->kind) {
    case VIVA_POINTER_DOWN:
        if (!mouse_tracking(s) || e->modifiers & VIVA_MODIFIER_SHIFT || e->button >= sizeof buttons || !e->button) return false;
        s->mouse_button = buttons[e->button];
        mouse_report(s, GHOSTTY_MOUSE_ACTION_PRESS, s->mouse_button, e->modifiers, at);
        return true;
    case VIVA_POINTER_MOVE:
        if (!s->mouse_button && (!session_mode(s, GHOSTTY_MODE_MOUSE_EVENT_ANY) || e->modifiers & VIVA_MODIFIER_SHIFT)) return false;
        mouse_report(s, GHOSTTY_MOUSE_ACTION_MOTION, s->mouse_button, e->modifiers, at);
        return true;
    default: {
        uint32_t button = s->mouse_button;
        if (!button) return false;
        s->mouse_button = 0;
        mouse_report(s, GHOSTTY_MOUSE_ACTION_RELEASE, button, e->modifiers, at);
        return true;
    }
    }
}

static bool bar_pointer(Session *s, const VivaPointerEvent *e, bool *changed) {
    Box thumb;
    if (!bar_geometry(s, s->view.width, s->view.height, &thumb)) {
        *changed = s->bar_dragging || s->bar_hover;
        s->bar_dragging = s->bar_hover = false;
        return false;
    }
    float x = e->x - s->view.origin_x, y = e->y - s->view.origin_y, height = s->view.height;
    bool on = e->kind != VIVA_POINTER_EXIT && x >= (float)s->view.width - BAR_WIDTH && x <= s->view.width && y >= 0 && y <= height;
    bool hover = on || s->bar_dragging;
    *changed = hover != s->bar_hover;
    s->bar_hover = hover;
    if (e->kind == VIVA_POINTER_DOWN) {
        if (!on || e->button > VIVA_POINTER_BUTTON_PRIMARY) return false;
        intptr_t page = s->rows_count > 1 ? s->rows_count - 1 : 1;
        if (y < thumb.y) session_scroll(s, -page);
        else if (y >= thumb.y + thumb.h) session_scroll(s, page);
        else {
            s->bar_dragging = true;
            s->bar_grab = y - thumb.y;
        }
        return *changed = true;
    }
    if (!s->bar_dragging) return false;
    if (e->kind != VIVA_POINTER_EXIT) {
        GhosttyTerminalScrollbar bar = session_scrollbar(s);
        float room = height - thumb.h, to = fmaxf(0, fminf(y - s->bar_grab, room));
        if (room > 0) session_scroll(s, (intptr_t)llroundf(to / room * (bar.total - bar.len)) - (intptr_t)bar.offset);
    }
    if (e->kind != VIVA_POINTER_MOVE) {
        s->bar_dragging = false;
        s->bar_hover = on;
    }
    return *changed = true;
}

static bool select_pointer(Session *s, const VivaPointerEvent *e, Cell at, bool *changed) {
    GhosttyGridRef ref;
    if (e->kind == VIVA_POINTER_DOWN) {
        if (e->button > VIVA_POINTER_BUTTON_PRIMARY || !ref_at(s, at, &ref)) return false;
        *changed = true;
        if (e->click_count < 2 && e->modifiers & VIVA_MODIFIER_SHIFT && extend(s, ref)) return true;
        session_deselect(s);
        s->unit = e->click_count >= 3 ? 2 : e->click_count == 2 ? 1 : 0;
        s->block = !s->unit && e->modifiers & VIVA_MODIFIER_ALT;
        GhosttySelection around;
        unit_at(s, ref, &around);
        track(s, 0, &around.start);
        track(s, 1, &around.end);
        s->anchored = s->dragging = true;
        if (s->unit) ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_SELECTION, &around);
        return true;
    }
    if (!s->dragging) return e->kind != VIVA_POINTER_MOVE && e->flags & VIVA_POINTER_CAPTURED;
    if (e->kind == VIVA_POINTER_MOVE && !(e->flags & VIVA_POINTER_CAPTURED)) return false;
    if (e->kind == VIVA_POINTER_MOVE) { // dragging past an edge scrolls
        float y = e->y - s->view.origin_y;
        if (y < 0) session_scroll(s, (intptr_t)floorf(y / s->look.cell_h));
        if (y > s->view.height) session_scroll(s, (intptr_t)ceilf((y - s->view.height) / s->look.cell_h));
    }
    if (e->kind != VIVA_POINTER_EXIT && ref_at(s, at, &ref)) {
        GhosttyGridRef first;
        GhosttySelection now;
        bool moved = anchor(s, 0, &first) && (first.node != ref.node || first.x != ref.x || first.y != ref.y);
        if (moved || s->unit || ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_SELECTION, &now) == GHOSTTY_SUCCESS) {
            select_to(s, ref);
            *changed = true;
        }
    }
    if (e->kind != VIVA_POINTER_MOVE) s->dragging = false;
    return true;
}

int32_t VIVA_CALL on_pointer(uint64_t owner, uint64_t generation, const VivaPointerEvent *e, void *user) {
    Session *s = user;
    if (!active(s, owner, generation) || !e || e->size != sizeof *e || !s->visible || s->closing || !s->cols) return 0;
    bool on = e->kind != VIVA_POINTER_EXIT, changed = on != s->on_surface, moved = false;
    s->on_surface = on;
    if (bar_pointer(s, e, &moved)) {
        session_invalidate(s);
        return 1;
    }
    changed |= moved;
    Cell at = cell_at(s, e->x, e->y);
    changed |= hover_link(s, e->kind, at, e->modifiers, s->bar_hover || s->dragging);
    bool handled = false;
    GhosttyGridRef ref;
    if (e->kind == VIVA_POINTER_DOWN && e->button == VIVA_POINTER_BUTTON_PRIMARY && e->modifiers & PRIMARY && ref_at(s, at, &ref)) {
        bool uri = false;
        size_t len = 0;
        GhosttySelection range;
        char *text = link_at(s, ref, true, &uri, &len, &range);
        if (text) emit_link(s, uri, text, len);
        free(text);
        handled = text != NULL;
    }
    handled = handled || mouse_pointer(s, e, at) || select_pointer(s, e, at, &changed);
    if (changed) session_invalidate(s);
    return handled || (changed && e->kind != VIVA_POINTER_DOWN);
}

// A wheel's notch moves at least one cell, a finger as far as it moved.
static int steps(float *rest, float delta, float cell, bool precise) {
    if (!precise && delta != 0 && fabsf(delta) < cell) delta = copysignf(cell, delta);
    *rest += delta / cell;
    float whole = truncf(*rest);
    *rest -= whole;
    return (int)fmaxf(-100000, fminf(whole, 100000));
}

int32_t VIVA_CALL on_scroll(uint64_t owner, uint64_t generation, const VivaScrollEvent *e, void *user) {
    Session *s = user;
    if (!active(s, owner, generation) || !e || e->size != sizeof *e || !s->visible || s->closing || !s->cols) return 0;
    bool precise = e->flags & VIVA_SCROLL_PRECISE;
    float w = s->look.cell_w, h = s->look.cell_h;
    if (mouse_tracking(s) && session_can_input(s) && !(e->modifiers & VIVA_MODIFIER_SHIFT)) {
        Cell at = cell_at(s, e->x, e->y);
        int y = steps(&s->wheel_y, e->delta_y, h, precise), x = steps(&s->wheel_x, e->delta_x, w, precise);
        for (int i = 0; i < abs(y) && i < WHEEL_STEPS; i++)
            mouse_report(s, GHOSTTY_MOUSE_ACTION_PRESS, y < 0 ? GHOSTTY_MOUSE_BUTTON_FOUR : GHOSTTY_MOUSE_BUTTON_FIVE, e->modifiers, at);
        for (int i = 0; i < abs(x) && i < WHEEL_STEPS; i++)
            mouse_report(s, GHOSTTY_MOUSE_ACTION_PRESS, x < 0 ? GHOSTTY_MOUSE_BUTTON_SIX : GHOSTTY_MOUSE_BUTTON_SEVEN, e->modifiers, at);
        return 1;
    }
    if (e->modifiers & PRIMARY && !(e->modifiers & VIVA_MODIFIER_SHIFT)) return 0; // the desktop zooms
    float delta = e->delta_y;
    if (e->pages != 0 && delta != 0) delta = copysignf(fmaxf(1, floorf(fabsf(e->pages) * s->view.height * 7 / 8 / h)) * h, delta);
    int lines = steps(&s->wheel_y, delta, h, precise);
    if (!lines) return 1;
    if (session_alternate(s)) {
        if (session_mode(s, GHOSTTY_MODE_MOUSE_ALTERNATE_SCROLL))
            for (int i = 0; i < abs(lines) && i < WHEEL_STEPS; i++)
                key_input(s, lines < 0 ? VIVA_KEYCODE_UP : VIVA_KEYCODE_DOWN, 0, (VivaStr){0}, (VivaStr){0}, GHOSTTY_KEY_ACTION_PRESS);
        return 1;
    }
    if (session_scroll(s, lines)) {
        s->link = false;
        session_invalidate(s);
    }
    return 1;
}

uint32_t pointer_shape(const Session *s) {
    if (s->bar_dragging || s->bar_hover) return VIVA_CURSOR_DEFAULT;
    if (s->link) return VIVA_CURSOR_HAND;
    return mouse_tracking(s) ? VIVA_CURSOR_DEFAULT : VIVA_CURSOR_TEXT;
}
