// The visible rows, encoded once for each change and painted in as few layers as fit.
#include "session.h"

#include <math.h>

#define BLINK_HALF 530000000ll
#define BLINK_SPAN 20000000000ll
#define HOLD_LIMIT 1000000000ll // a program that never ends its update must not freeze the view

static Rgba opaque(GhosttyColorRgb c) { return (Rgba){c.r, c.g, c.b, 255}; }
static bool same(Rgba a, Rgba b) { return !memcmp(&a, &b, sizeof a); }

static double contrast(Rgba a, Rgba b) {
    return ghostty_color_contrast(&(GhosttyColorRgb){a.r, a.g, a.b}, &(GhosttyColorRgb){b.r, b.g, b.b});
}

// Viva knows a row by one number and refuses a canvas that repeats it.
static uint64_t row_item(GhosttyRenderStateRowId id) {
    uint64_t h = id.bits[0];
    for (int i = 0; i < 2; i++) {
        h = (h ^ h >> 32) * 0x9e3779b97f4a7c15u;
        h = (h ^ h >> 29) * 0xbf58476d1ce4e5b9u;
        if (!i) h += id.bits[1];
    }
    h ^= h >> 32;
    return h ? h : 1;
}

static void add_fill(Frame *f, uint16_t row, uint16_t left, uint16_t right, Rgba color) {
    if (f->fill_count) {
        Fill *last = &f->fills[f->fill_count - 1];
        if (f->fill_rows[f->fill_count - 1] == row && last->right == left && same(last->color, color)) {
            last->right = right;
            return;
        }
    }
    if (!grow(&f->fills, &f->fill_cap, f->fill_count + 1, sizeof *f->fills) ||
        !grow(&f->fill_rows, &f->fill_row_cap, f->fill_count + 1, sizeof *f->fill_rows)) return;
    f->fill_rows[f->fill_count] = row;
    f->fills[f->fill_count++] = (Fill){left, right, color};
}

// Plain ASCII shares a run; anything else gets its own exact span of cells, as
// a fallback glyph may be wider or narrower than its cell.
static void add_text(Frame *f, Row *row, uint16_t left, uint16_t right, const char *text, uint32_t len,
                     Rgba color, bool bold, uint8_t flags, bool ligatures) {
    if (!grow(&f->text, &f->text_cap, f->text_count + len, 1)) return;
    memcpy(f->text + f->text_count, text, len);
    uint32_t start = (uint32_t)f->text_count - row->text;
    bool ascii = len == 1 && right == left + 1 && text[0] >= ' ' && text[0] < 127;
    if (ascii && row->runs) {
        Run *last = &f->runs[f->run_count - 1];
        if (last->ascii && last->right == left && last->bold == bold && same(last->color, color) &&
            (last->flags & ~VIVA_TEXT_RUN_LIGATURES) == flags) {
            if (ligatures) last->flags |= VIVA_TEXT_RUN_LIGATURES;
            last->right = right;
            last->end++;
            f->text_count++;
            row->bytes++;
            return;
        }
    }
    if (!grow(&f->runs, &f->run_cap, f->run_count + 1, sizeof *f->runs)) return;
    f->runs[f->run_count++] = (Run){left, right, start, start + len, color, flags, bold, ascii};
    f->text_count += len;
    row->bytes += len;
    row->runs++;
}

static void add_cell(Session *s, Frame *f, const GhosttyRenderStateColors *colors, uint16_t y, uint16_t x) {
    GhosttyCell cell = 0;
    GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
    bool styled = false, has_text = false;
    GhosttyColorRgb c;
    ghostty_render_state_row_cells_get(s->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &cell);
    if (!cell) return;
    ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide);
    if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL) return;
    ghostty_cell_get(cell, GHOSTTY_CELL_DATA_HAS_TEXT, &has_text);
    ghostty_cell_get(cell, GHOSTTY_CELL_DATA_HAS_STYLING, &styled);
    uint16_t right = x + (wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : 1);

    GhosttyStyle style = {0};
    if (styled) ghostty_render_state_row_cells_get(s->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
    bool bold = style.flags & GHOSTTY_STYLE_FLAG_BOLD;
    bool own_fg = false, own_bg = false;
    Rgba fg = f->foreground, bg = f->solid;
    if (styled) {
        // Bold text takes the bright variant of its color, as in the desktop's own terminal.
        if (bold && style.fg_color.tag == GHOSTTY_STYLE_COLOR_PALETTE && style.fg_color.value.palette < 8) {
            fg = opaque(colors->palette[style.fg_color.value.palette + 8]);
            own_fg = true;
        } else if (ghostty_render_state_row_cells_get(s->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &c) == GHOSTTY_SUCCESS) {
            fg = opaque(c);
            own_fg = true;
        }
    }
    if (ghostty_render_state_row_cells_get(s->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &c) == GHOSTTY_SUCCESS) {
        bg = opaque(c);
        own_bg = true;
    }
    if (style.flags & GHOSTTY_STYLE_FLAG_INVERSE) {
        Rgba ink = bg;
        bg = fg;
        fg = ink;
        own_bg = true;
    } else if (own_bg && !own_fg && contrast(fg, bg) < 3 && contrast(f->solid, bg) > contrast(fg, bg)) {
        fg = f->solid; // a background without an ink of its own must not swallow the text
    }
    if (style.flags & GHOSTTY_STYLE_FLAG_FAINT) fg.a = (uint8_t)(fg.a * 3 / 5);
    if (own_bg && !same(bg, f->ground)) add_fill(f, y, x, right, bg);

    uint8_t flags = 0;
    if (style.flags & GHOSTTY_STYLE_FLAG_ITALIC) flags |= VIVA_TEXT_RUN_ITALIC;
    if (GHOSTTY_STYLE_UNDERLINE(style)) flags |= VIVA_TEXT_RUN_UNDERLINE;
    if (style.flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH) flags |= VIVA_TEXT_RUN_STRIKE;
    char text[CELL_TEXT];
    GhosttyBuffer buffer = {.ptr = (uint8_t *)text, .cap = sizeof text};
    if (has_text && !(style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE)) {
        GhosttyResult rc = ghostty_render_state_row_cells_get(s->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &buffer);
        if (rc != GHOSTTY_SUCCESS) buffer.len = 0;
        if (rc == GHOSTTY_OUT_OF_SPACE) { // an absurd stack of marks
            memcpy(text, "\xef\xbf\xbd", 3);
            buffer.len = 3;
        }
    }
    if (buffer.len >= 4 && !memcmp(text, "\U0010eeee", 4)) return; // a picture is drawn here
    if (!buffer.len || (buffer.len == 1 && text[0] == ' ')) {
        if (!(flags & (VIVA_TEXT_RUN_UNDERLINE | VIVA_TEXT_RUN_STRIKE))) return; // runs carry their own column
        memset(text, ' ', 2);
        buffer.len = right - x;
    }
    add_text(f, &f->rows[y], x, right, text, (uint32_t)buffer.len, fg, bold, flags, s->look.ligatures);
}

// Fills first, then what lies between them and the text, then the text. A
// screen too complex for one paint callback continues in the next layer.
// Pictures lie beneath the fills, beneath the text or above it.
static void plan(Frame *f) {
    f->layer_count = 1;
    Layer *layer = f->layers;
    *layer = (Layer){0};
    uint32_t ops = 1 + 3 * f->placed[GHOSTTY_IMAGE_LAYER_BELOW_BACKGROUND]; // the ground, and the pictures on it
    for (uint32_t i = 0; i < f->fill_count; i++) {
        if (ops == MAX_PAINT_OPS) {
            if (f->layer_count == MAX_LAYERS / 2) break;
            layer = &f->layers[f->layer_count++];
            *layer = (Layer){.fill = i};
            ops = 0;
        }
        layer->fills++;
        ops++;
    }
    uint32_t middle = 3 * f->placed[GHOSTTY_IMAGE_LAYER_BELOW_TEXT], above = 3 * f->placed[GHOSTTY_IMAGE_LAYER_ABOVE_TEXT];
    if (ops + middle + f->row_count + 1 + 3 > MAX_PAINT_OPS) {
        layer = &f->layers[f->layer_count++];
        *layer = (Layer){0};
        ops = 0;
    }
    layer->under = layer->text = true;
    ops += middle + f->row_count + 1 + 1; // pictures, selection, block cursor, font metrics
    uint32_t bytes = 0, runs = 0;
    for (uint32_t y = 0; y < f->row_count; y++) {
        const Row *row = &f->rows[y];
        if (ops == MAX_PAINT_OPS || bytes + row->bytes > MAX_PAINT_TEXT || runs + row->runs + 2 > MAX_PAINT_RUNS) {
            if (f->layer_count == MAX_LAYERS - 1) break;
            layer = &f->layers[f->layer_count++];
            *layer = (Layer){.row = y, .text = true};
            ops = 1;
            bytes = runs = 0;
        }
        layer->rows++;
        ops++;
        bytes += row->bytes;
        runs += row->runs + 2; // the cursor may cut a run into three
    }
    if (ops + above > MAX_PAINT_OPS) f->layers[f->layer_count++] = (Layer){0};
}

static void frame_prepare(Session *s, VivaCtx ctx) {
    Frame *f = &s->frame;
    if (s->held && f->layer_count && clock_ns() - s->held_since < HOLD_LIMIT) return;
    if (s->animate_at && clock_ns() >= s->animate_at) s->stale = true;
    if (!s->stale && f->layer_count) return;
    image_tick(s);
    GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
    uint16_t cols = 0;
    if (ghostty_render_state_update(s->render, s->term) != GHOSTTY_SUCCESS ||
        ghostty_render_state_get(s->render, GHOSTTY_RENDER_STATE_DATA_COLS, &cols) != GHOSTTY_SUCCESS ||
        ghostty_render_state_get(s->render, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors) != GHOSTTY_SUCCESS ||
        ghostty_render_state_get(s->render, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &s->rows) != GHOSTTY_SUCCESS) return;
    s->stale = false;
    f->cursor = GHOSTTY_INIT_SIZED(GhosttyRenderStateCursor);
    ghostty_render_state_get(s->render, GHOSTTY_RENDER_STATE_DATA_CURSOR, &f->cursor);
    f->cols = cols;
    f->fill_count = f->run_count = f->text_count = f->row_count = 0;
    f->solid = opaque(colors.background);
    // Only the ground the user chose may let a background picture through.
    f->ground = same(f->solid, s->look.solid) ? s->look.ground : f->solid;
    f->foreground = opaque(colors.foreground);
    f->cursor_color = colors.cursor_has_value ? opaque(colors.cursor) : f->foreground;
    if (same(f->cursor_color, (Rgba){s->look.cursor.r, s->look.cursor.g, s->look.cursor.b, 255})) f->cursor_color = s->look.cursor;

    while (f->row_count < MAX_ROWS && ghostty_render_state_row_iterator_next(s->rows)) {
        uint16_t y = (uint16_t)f->row_count;
        Row *row = &f->rows[f->row_count++];
        *row = (Row){.run = (uint32_t)f->run_count, .text = (uint32_t)f->text_count};
        GhosttyRenderStateRowId id;
        if (ghostty_render_state_row_get(s->rows, GHOSTTY_RENDER_STATE_ROW_DATA_ID, &id) == GHOSTTY_SUCCESS)
            row->item = row_item(id);
        GhosttyRenderStateRowSelection selection = GHOSTTY_INIT_SIZED(GhosttyRenderStateRowSelection);
        if (ghostty_render_state_row_get(s->rows, GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &selection) == GHOSTTY_SUCCESS) {
            row->select_from = selection.start_x;
            row->select_to = selection.end_x + 1;
        }
        if (ghostty_render_state_row_get(s->rows, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &s->cells) != GHOSTTY_SUCCESS) continue;
        for (uint16_t x = 0; x < cols && ghostty_render_state_row_cells_next(s->cells); x++) add_cell(s, f, &colors, y, x);
    }
    image_prepare(s, ctx);
    plan(f);
}

typedef struct { Session *s; VivaCtx ctx; VivaStatus rc; } Canvas;

static void fill(Canvas *c, Box r, Rgba color) {
    if (c->rc != VIVA_OK || r.w <= 0 || r.h <= 0) return;
    VivaPaintRectArgs args = {.size = sizeof args, .x = r.x, .y = r.y, .width = r.w, .height = r.h,
        .color = {color.r, color.g, color.b, color.a, VIVA_COLOR_LITERAL}};
    c->rc = viva_paint_rect(c->s->call, c->ctx, &args);
}

static void paint_images(Canvas *c, GhosttyImageLayer layer) {
    const Frame *f = &c->s->frame;
    for (uint32_t i = 0; i < f->placement_count && c->rc == VIVA_OK; i++) {
        const Placement *p = &f->placements[i];
        if (p->layer != layer) continue;
        VivaPaintClipArgs clip = {.size = sizeof clip, .x = p->clip.x, .y = p->clip.y, .width = p->clip.w, .height = p->clip.h};
        VivaPaintImageArgs image = {.size = sizeof image, .handle = p->handle, .x = p->all.x, .y = p->all.y, .width = p->all.w, .height = p->all.h};
        if ((c->rc = viva_paint_clip(c->s->call, c->ctx, &clip)) != VIVA_OK) return;
        VivaStatus rc = viva_paint_image(c->s->call, c->ctx, &image);
        c->rc = viva_paint_unclip(c->s->call, c->ctx, &clip);
        if (rc != VIVA_OK) c->rc = rc;
    }
}

static Box cells(const Session *s, uint32_t row, uint32_t from, uint32_t to) {
    return (Box){PAD_X + from * s->look.cell_w, PAD_Y + row * s->look.cell_h, (to - from) * s->look.cell_w, s->look.cell_h};
}

static bool cursor_block(const Session *s) {
    return s->frame.cursor_shown && s->focused && s->frame.cursor.visual_style == GHOSTTY_CURSOR_STYLE_BLOCK;
}

// Two cells on a wide character.
static void cursor_span(const Frame *f, uint32_t *from, uint32_t *to) {
    *from = f->cursor.viewport_x - (f->cursor.wide_tail && f->cursor.viewport_x ? 1 : 0);
    *to = *from + 1;
    const Row *row = &f->rows[f->cursor.viewport_y];
    for (uint32_t i = row->run; i < row->run + row->runs; i++)
        if (f->runs[i].left == *from && f->runs[i].right == *from + 2 && !f->runs[i].ascii) *to = *from + 2;
}

// The blink starts anew where the cursor moved, and stops after a while, so an
// idle terminal costs no frames.
static void place_cursor(Session *s, const VivaPaintInfo *info) {
    Frame *f = &s->frame;
    const GhosttyRenderStateCursor *c = &f->cursor;
    f->cursor_next = 0;
    f->cursor_shown = c->visible && c->viewport_has_value && c->viewport_y < f->row_count && c->viewport_x < f->cols &&
        !s->ended && !s->composing;
    if (!f->cursor_shown || !s->focused || !c->blinking) {
        s->blink_seen = false;
        return;
    }
    if (!s->blink_seen || s->blink_x != c->viewport_x || s->blink_y != c->viewport_y) {
        s->blink_seen = true;
        s->blink_x = c->viewport_x;
        s->blink_y = c->viewport_y;
        s->blink_since = info->now_ns;
    }
    int64_t elapsed = info->now_ns - s->blink_since;
    if (elapsed >= BLINK_SPAN || info->flags & VIVA_PAINT_FLAG_REDUCE_MOTION || !(info->flags & VIVA_PAINT_FLAG_HAS_CLOCK)) return;
    int64_t phase = (elapsed < 0 ? 0 : elapsed) % (2 * BLINK_HALF);
    f->cursor_shown = phase < BLINK_HALF;
    f->cursor_next = (f->cursor_shown ? BLINK_HALF : 2 * BLINK_HALF) - phase;
}

static void paint_cursor(Canvas *c) {
    Session *s = c->s;
    Frame *f = &s->frame;
    if (s->composing) { // the host draws the composition above this
        Box r;
        if (frame_caret(s, &r) == LITHE_TERM_OK) {
            r.w -= s->look.cell_w;
            fill(c, r, f->solid);
        }
        return;
    }
    if (!f->cursor_shown || cursor_block(s)) return;
    uint32_t from, to;
    cursor_span(f, &from, &to);
    Box r = cells(s, f->cursor.viewport_y, from, to);
    if (s->focused && f->cursor.visual_style == GHOSTTY_CURSOR_STYLE_BAR) {
        fill(c, (Box){r.x, r.y, fminf(s->look.bar, r.w), r.h}, f->cursor_color);
    } else if (s->focused && f->cursor.visual_style == GHOSTTY_CURSOR_STYLE_UNDERLINE) {
        float h = fminf(s->look.underline, r.h);
        fill(c, (Box){r.x, r.y + r.h - h, r.w, h}, f->cursor_color);
    } else { // an outline while the terminal does not have the keyboard
        fill(c, (Box){r.x, r.y, r.w, 1}, f->cursor_color);
        fill(c, (Box){r.x, r.y + r.h - 1, r.w, 1}, f->cursor_color);
        fill(c, (Box){r.x, r.y, 1, r.h}, f->cursor_color);
        fill(c, (Box){r.x + r.w - 1, r.y, 1, r.h}, f->cursor_color);
    }
}

bool bar_geometry(const Session *s, float width, float height, Box *thumb) {
    GhosttyTerminalScrollbar bar = session_scrollbar(s);
    if (session_alternate(s) || bar.total <= bar.len || width <= BAR_WIDTH || height <= 0) return false;
    float h = fminf(height, fmaxf(BAR_MIN_THUMB, height * bar.len / bar.total));
    float y = roundf((height - h) * bar.offset / (bar.total - bar.len));
    *thumb = (Box){width - BAR_WIDTH + BAR_INSET, fmaxf(0, fminf(y, height - h)), BAR_WIDTH - 2 * BAR_INSET, h};
    return true;
}

static void paint_overlay(Canvas *c, float width, float height) {
    Session *s = c->s;
    Frame *f = &s->frame;
    for (uint32_t y = s->link_from.y; s->link && y <= s->link_to.y && y < f->row_count && y < s->link_from.y + 4; y++) {
        uint32_t from = y == s->link_from.y ? s->link_from.x : 0, to = y == s->link_to.y ? s->link_to.x + 1u : f->cols;
        Box r = cells(s, y, from, to);
        fill(c, (Box){r.x, r.y + r.h - 1, r.w, 1}, f->foreground);
    }
    paint_cursor(c);
    Box thumb;
    GhosttyTerminalScrollbar bar = session_scrollbar(s);
    bool shown = s->on_surface || s->bar_dragging || bar.offset + bar.len < bar.total;
    if (shown && bar_geometry(s, width, height, &thumb)) {
        Rgba ink = f->foreground;
        ink.a = s->bar_hover || s->bar_dragging ? 140 : 56;
        fill(c, thumb, ink);
    }
}

static size_t put_run(Session *s, size_t n, const Run *r, uint32_t left, uint32_t right, Rgba color) {
    if (left < r->left) left = r->left;
    if (right > r->right) right = r->right;
    if (left >= right) return n;
    float weight = r->bold ? fmaxf(s->look.weight, 0.4f) : s->look.weight;
    s->grid_runs[n] = (VivaGridRun){.column = left, .bytes = r->ascii ? right - left : r->end - r->start, .cells = right - left,
        .flags = r->flags, .color = {color.r, color.g, color.b, color.a, VIVA_COLOR_LITERAL}, .weight = weight};
    return n + 1;
}

static void paint_text(Canvas *c, const Layer *layer) {
    Session *s = c->s;
    Frame *f = &s->frame;
    VivaMonoCellMetricsArgs mono = {.size = sizeof mono, .font_size = s->look.size, .mono_face = s->look.face};
    if (c->rc != VIVA_OK || (c->rc = viva_mono_cell(s->call, c->ctx, &mono)) != VIVA_OK) return;
    float height = mono.height > 0 ? mono.height : s->look.cell_h;
    uint32_t on = UINT32_MAX, off = 0;
    if (cursor_block(s)) cursor_span(f, &on, &off);
    if (!grow(&s->grid_runs, &s->grid_run_cap, f->run_count + 2 * f->row_count + 2, sizeof *s->grid_runs)) {
        c->rc = VIVA_ERR_INTERNAL;
        return;
    }
    VivaGridLine lines[MAX_ROWS];
    uint32_t count = 0;
    size_t n = 0;
    for (uint32_t y = layer->row; y < layer->row + layer->rows; y++) {
        const Row *row = &f->rows[y];
        if (!row->runs) continue;
        size_t first = n;
        for (uint32_t i = row->run; i < row->run + row->runs; i++) {
            const Run *r = &f->runs[i];
            if (on == UINT32_MAX || y != f->cursor.viewport_y || r->right <= on || r->left >= off) {
                n = put_run(s, n, r, r->left, r->right, r->color);
            } else if (!r->ascii) {
                n = put_run(s, n, r, r->left, r->right, f->solid);
            } else { // the text under a block cursor takes the color of the ground
                n = put_run(s, n, r, r->left, on, r->color);
                n = put_run(s, n, r, on, off, f->solid);
                n = put_run(s, n, r, off, r->right, r->color);
            }
        }
        const Run *last = &f->runs[row->run + row->runs - 1];
        uint32_t cols = last->right < f->cols ? last->right + 1u : f->cols; // room for a glyph's overhang
        lines[count++] = (VivaGridLine){.item = row->item, .x = PAD_X,
            .y = PAD_Y + y * s->look.cell_h + (s->look.cell_h - height) * 0.5f, // the cell holds the line spacing
            .width = cols * s->look.cell_w + 1, .height = height, .text = {f->text + row->text, row->bytes, 0},
            .runs = s->grid_runs + first, .run_count = (uint32_t)(n - first)};
    }
    if (!count) return;
    VivaPaintGridArgs args = {.size = sizeof args, .line_count = count, .lines = lines,
        .font_size = s->look.size, .cell_width = s->look.cell_w, .mono_face = s->look.face};
    c->rc = viva_paint_grid(s->call, c->ctx, &args);
}

static VivaStatus VIVA_CALL on_paint(VivaCtx ctx, uint64_t owner, uint64_t generation, const VivaPaintInfo *info, void *user) {
    PaintLayer *at = user;
    Session *s = at->owner;
    Frame *f = &s->frame;
    if (!s->bound || owner != s->owner || generation != s->generation || !info || info->size != sizeof *info) return VIVA_ERR_INVALID_ARG;
    if (!s->visible || s->closing || at->index >= f->layer_count) return VIVA_OK;
    Canvas c = {s, ctx, VIVA_OK};
    const Layer *layer = &f->layers[at->index];
    if (!at->index) {
        place_cursor(s, info); // all layers of one frame agree on the cursor
        fill(&c, (Box){0, 0, s->view.width, s->view.height}, f->ground);
        paint_images(&c, GHOSTTY_IMAGE_LAYER_BELOW_BACKGROUND);
    }
    for (uint32_t i = layer->fill; i < layer->fill + layer->fills; i++)
        fill(&c, cells(s, f->fill_rows[i], f->fills[i].left, f->fills[i].right), f->fills[i].color);
    if (layer->under) {
        paint_images(&c, GHOSTTY_IMAGE_LAYER_BELOW_TEXT);
        for (uint32_t y = 0; y < f->row_count; y++)
            if (f->rows[y].select_to > f->rows[y].select_from)
                fill(&c, cells(s, y, f->rows[y].select_from, f->rows[y].select_to), s->look.selection);
        if (cursor_block(s)) {
            uint32_t from, to;
            cursor_span(f, &from, &to);
            fill(&c, cells(s, f->cursor.viewport_y, from, to), f->cursor_color);
        }
    }
    if (layer->text) paint_text(&c, layer);
    if (at->index + 1 < f->layer_count) return c.rc;
    paint_images(&c, GHOSTTY_IMAGE_LAYER_ABOVE_TEXT);
    paint_overlay(&c, s->view.width, s->view.height);
    int64_t next = f->cursor_next;
    if (s->held) {
        int64_t left = HOLD_LIMIT - (clock_ns() - s->held_since);
        if (left <= 0) s->wake(s->owner);
        else if (!next || left < next) next = left;
    } else if (s->animate_at) {
        int64_t left = s->animate_at - clock_ns();
        if (left <= 0) s->wake(s->owner);
        else if (!next || left < next) next = left;
    }
    if (c.rc != VIVA_OK || next <= 0) return c.rc;
    VivaRequestFrameArgs frame = {.size = sizeof frame, .delay_ns = next};
    return viva_request_frame_in(s->call, ctx, &frame);
}

static VivaStatus VIVA_CALL children(VivaCtx ctx, void *user) {
    Session *s = user;
    VivaLayoutArgs layout = {.size = sizeof layout, .width = s->view.width, .height = s->view.height, .clip = 1,
        .mask = VIVA_LAYOUT_WIDTH | VIVA_LAYOUT_HEIGHT | VIVA_LAYOUT_CLIP};
    VivaStatus rc = VIVA_OK;
    VivaLayoutArgs flat = {.size = sizeof flat, .width = s->view.width, .mask = VIVA_LAYOUT_WIDTH | VIVA_LAYOUT_HEIGHT | VIVA_LAYOUT_SHRINK};
    // The last layer belongs to the one control that takes the keyboard. Those beneath it have no
    // height, so that they all start at the top, and paint past their bounds.
    for (uint32_t i = 0; i < s->frame.layer_count; i++) {
        bool last = i + 1 == s->frame.layer_count;
        s->paint[i] = (PaintLayer){s, i};
        VivaDrawArgs draw = {.size = sizeof draw, .on_paint = on_paint, .user = &s->paint[i], .owner = s->owner, .generation = s->generation};
        if ((rc = viva_draw(s->call, ctx, &draw)) != VIVA_OK || (rc = viva_layout(s->call, ctx, last ? &layout : &flat)) != VIVA_OK) return rc;
        if (!last && (rc = viva_slot(s->call, ctx)) != VIVA_OK) return rc;
    }
    const VivaStr label = {"Terminal", 8, 0};
    s->whole_keyboard = keyboard_whole(s);
    VivaControlArgs control = {.size = sizeof control, .key = 1, .role = VIVA_ROLE_TERMINAL, .cursor = pointer_shape(s), .label = &label,
        .on_key = on_key, .key_user = s, .on_pointer = on_pointer, .pointer_user = s, .on_scroll = on_scroll, .scroll_user = s,
        .on_text = on_text, .text_user = s, .owner = s->owner, .generation = s->generation,
        .text_flags = VIVA_CONTROL_TEXT_NAVIGATION_KEYS | (s->look.option_as_meta ? VIVA_CONTROL_TEXT_ALT_SENDS_ESCAPE : 0) |
            (s->whole_keyboard ? VIVA_CONTROL_TEXT_KEY_RELEASES : 0)};
    uint32_t state = 0;
    return viva_control(s->call, ctx, &control, &state);
}

VivaStatus frame_declare(Session *s, VivaCtx ctx) {
    if (!s->visible || s->closing) return VIVA_OK;
    frame_prepare(s, ctx);
    if (!s->frame.layer_count) return VIVA_ERR_INTERNAL;
    if (s->frame.layer_count == 1) return children(ctx, s);
    VivaLayoutArgs layout = {.size = sizeof layout, .width = s->view.width, .height = s->view.height, .clip = 1,
        .mask = VIVA_LAYOUT_WIDTH | VIVA_LAYOUT_HEIGHT | VIVA_LAYOUT_CLIP};
    VivaStatus rc = viva_layout(s->call, ctx, &layout);
    return rc != VIVA_OK ? rc : viva_column(s->call, ctx, 2, 0, 0, children, s);
}

// Where an input method composes. It follows a program that hides the cursor
// and draws its own, and stays on the last row while the view is scrolled back.
int32_t frame_caret(Session *s, Box *out) {
    if (!s->started || s->closing) return LITHE_TERM_LATER;
    uint16_t x = 0, y = 0;
    ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x);
    ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y);
    GhosttyTerminalScrollbar bar = session_scrollbar(s);
    uint64_t row = y + (bar.total - bar.len - bar.offset);
    if (bar.len && row >= bar.len) row = bar.len - 1;
    *out = cells(s, (uint32_t)row, x, x + 1 + s->composing);
    return LITHE_TERM_OK;
}
