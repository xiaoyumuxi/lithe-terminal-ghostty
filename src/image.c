// Pictures of the Kitty graphics protocol: where they go, and their pixels in the desktop.
#include "session.h"

#include <math.h>

#include "png.h"

enum {
    MAX_RAW = 15 << 20,             // Viva takes 16 MiB for one picture
    MAX_PIXELS = 4096 * 4096,
    IDLE_BYTES = 32 << 20,          // pixels kept for pictures that are out of view
    MAX_EXTENT = 500000,
};

static void put32(uint8_t *p, uint32_t v) {
    for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (24 - 8 * i));
}

static uint8_t *chunk(uint8_t *at, const char *type, size_t len) { // the data is in place already
    put32(at, (uint32_t)len);
    memcpy(at + 4, type, 4);
    put32(at + 8 + len, png_crc(at + 4, len + 4));
    return at + 12 + len;
}

// One row, each pixel the mean of a square of the source.
static void shrink_row(uint8_t *out, const uint8_t *in, uint32_t w, uint32_t h, uint32_t y, uint32_t n, uint32_t factor) {
    bool alpha = n == 2 || n == 4;
    uint32_t bottom = y + factor < h ? y + factor : h;
    for (uint32_t x = 0; x < w; x += factor) {
        uint32_t right = x + factor < w ? x + factor : w, count = (right - x) * (bottom - y);
        uint64_t sum[4] = {0}, weight = 0;
        for (uint32_t v = y; v < bottom; v++) {
            const uint8_t *p = in + ((size_t)v * w + x) * n;
            for (uint32_t u = x; u < right; u++, p += n) {
                uint32_t a = alpha ? p[n - 1] : 1;
                weight += a;
                for (uint32_t i = 0; i < n - alpha; i++) sum[i] += p[i] * a;
            }
        }
        for (uint32_t i = 0; i < n - alpha; i++) *out++ = weight ? (uint8_t)((sum[i] + weight / 2) / weight) : 0;
        if (alpha) *out++ = (uint8_t)((weight + count / 2) / count);
    }
}

// An uncompressed PNG: the desktop takes files, and this one costs hardly more than a copy.
static uint8_t *encode(const uint8_t *pixels, uint32_t w, uint32_t h, uint32_t n, uint32_t factor, size_t *len) {
    static const uint8_t colors[] = {0, 0, 4, 2, 6};
    uint32_t cols = (w + factor - 1) / factor, rows = (h + factor - 1) / factor;
    size_t stride = (size_t)cols * n + 1, raw = stride * rows, blocks = (raw + 65534) / 65535;
    uint8_t *line = malloc(stride), *file = malloc(8 + 25 + 12 + 2 + raw + blocks * 5 + 4 + 12);
    if (!line || !file) {
        free(line);
        free(file);
        return NULL;
    }
    memcpy(file, "\x89PNG\r\n\x1a\n", 8);
    uint8_t *at = file + 8;
    put32(at + 8, cols);
    put32(at + 12, rows);
    memcpy(at + 16, (uint8_t[]){8, colors[n], 0, 0, 0}, 5);
    at = chunk(at, "IHDR", 13);
    uint8_t *data = at + 8, *p = data;
    *p++ = 0x78;
    *p++ = 0x01;
    uint32_t sum = 1;
    size_t left = raw, room = 0;
    for (uint32_t y = 0; y < rows; y++) {
        line[0] = 0;
        if (factor == 1) memcpy(line + 1, pixels + (size_t)y * w * n, stride - 1);
        else shrink_row(line + 1, pixels, w, h, y * factor, n, factor);
        sum = png_adler(sum, line, stride);
        for (size_t from = 0; from < stride;) {
            if (!room) {
                room = left < 65535 ? left : 65535;
                left -= room;
                *p++ = !left;
                *p++ = room & 255;
                *p++ = (uint8_t)(room >> 8);
                *p++ = ~room & 255;
                *p++ = (uint8_t)(~room >> 8);
            }
            size_t part = stride - from < room ? stride - from : room;
            memcpy(p, line + from, part);
            p += part;
            from += part;
            room -= part;
        }
    }
    put32(p, sum);
    at = chunk(at, "IDAT", (size_t)(p + 4 - data));
    at = chunk(at, "IEND", 0);
    free(line);
    *len = (size_t)(at - file);
    return file;
}

static void drop(Session *s, VivaCtx ctx, uint32_t i) {
    viva_image_release(s->call, ctx, s->pictures[i].handle);
    s->pictures[i] = s->pictures[--s->picture_count];
}

// The handle of an image's pixels as they are now, or 0 while there is nothing to show.
static const Picture *picture(Session *s, VivaCtx ctx, GhosttyKittyGraphics storage, uint32_t id, uint64_t generation, uint32_t factor) {
    GhosttyKittyGraphicsImage image = ghostty_kitty_graphics_image(storage, id);
    GhosttyKittyImageFormat format = GHOSTTY_KITTY_IMAGE_FORMAT_MAX_VALUE;
    GhosttyString pixels = {0};
    uint32_t w = 0, h = 0;
    if (!image || ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS, &pixels) != GHOSTTY_SUCCESS) return NULL;
    ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH, &w);
    ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT, &h);
    ghostty_kitty_graphics_image_get(image, GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT, &format);
    uint32_t n = format == GHOSTTY_KITTY_IMAGE_FORMAT_GRAY ? 1 : format == GHOSTTY_KITTY_IMAGE_FORMAT_GRAY_ALPHA ? 2 :
        format == GHOSTTY_KITTY_IMAGE_FORMAT_RGB ? 3 : format == GHOSTTY_KITTY_IMAGE_FORMAT_RGBA ? 4 : 0;
    if (!n || !w || !h || pixels.len != (size_t)w * h * n) return NULL;
    for (;; factor++) {
        size_t cols = (w + factor - 1) / factor, rows = (h + factor - 1) / factor;
        if ((cols * n + 1) * rows <= MAX_RAW && cols * rows <= MAX_PIXELS) break;
    }
    for (uint32_t i = 0; i < s->picture_count; i++) {
        Picture *p = &s->pictures[i];
        if (p->id == id && p->generation == generation && p->factor == factor) {
            p->used = s->picture_turn;
            return p;
        }
    }
    // An older frame of the same image is of no use any more.
    for (uint32_t i = s->picture_count; i-- > 0;)
        if (s->pictures[i].id == id && s->pictures[i].generation != generation && s->pictures[i].used != s->picture_turn) drop(s, ctx, i);
    if (s->picture_count == MAX_PICTURES) {
        uint32_t oldest = 0;
        for (uint32_t i = 1; i < s->picture_count; i++) if (s->pictures[i].used < s->pictures[oldest].used) oldest = i;
        if (s->pictures[oldest].used == s->picture_turn) return NULL;
        drop(s, ctx, oldest);
    }
    size_t len = 0;
    uint8_t *file = encode(pixels.ptr, w, h, n, factor, &len);
    if (!file) return NULL;
    uint64_t handle = 0;
    VivaStr data = {(const char *)file, (uint32_t)len, 0};
    VivaImageRegisterArgs args = {.size = sizeof args, .kind = VIVA_IMAGE_BYTES, .data = &data};
    VivaStatus rc = viva_image_register(s->call, ctx, &args, &handle);
    free(file);
    if (rc != VIVA_OK) return NULL;
    size_t bytes = (size_t)((w + factor - 1) / factor) * ((h + factor - 1) / factor) * 4;
    s->pictures[s->picture_count] = (Picture){.id = id, .generation = generation, .factor = factor, .handle = handle,
        .width = (w + factor - 1) / factor * factor, .height = (h + factor - 1) / factor * factor, .bytes = bytes, .used = s->picture_turn};
    return &s->pictures[s->picture_count++];
}

static bool above(const Placement *a, const Placement *b) { return a->layer != b->layer ? a->layer > b->layer : a->z > b->z; }

// By layer, then z; equals stay in place. They come nearly sorted, and there are few.
static void sort(Placement *p, uint32_t count) {
    for (uint32_t i = 1; i < count; i++) {
        Placement moving = p[i];
        uint32_t to = i;
        for (; to && above(&p[to - 1], &moving); to--) p[to] = p[to - 1];
        p[to] = moving;
    }
}

#define GET(what, field) (ghostty_render_state_image_get(s->images, GHOSTTY_RENDER_STATE_IMAGE_DATA_##what, &(field)) == GHOSTTY_SUCCESS)

static bool read_placement(Session *s, Placement *p) {
    GhosttyImageProtocol protocol = GHOSTTY_IMAGE_PROTOCOL_MAX_VALUE;
    GhosttyRenderStateKittyPlacementKind kind = GHOSTTY_RENDER_STATE_KITTY_PLACEMENT_KIND_MAX_VALUE;
    GhosttyImageLayer layer = GHOSTTY_IMAGE_LAYER_ABOVE_TEXT;
    int32_t col = 0, row = 0;
    uint32_t dx = 0, dy = 0;
    if (!GET(PROTOCOL, protocol) || protocol != GHOSTTY_IMAGE_PROTOCOL_KITTY || !GET(IMAGE_ID, p->id) || !GET(IMAGE_GENERATION, p->generation) ||
        !GET(LAYER, layer) || layer > GHOSTTY_IMAGE_LAYER_ABOVE_TEXT || !GET(Z, p->z) || !GET(VIEWPORT_COL, col) || !GET(VIEWPORT_ROW, row) ||
        !GET(CELL_OFFSET_X, dx) || !GET(CELL_OFFSET_Y, dy) || !GET(PIXEL_WIDTH, p->w) || !GET(PIXEL_HEIGHT, p->h) ||
        !GET(SOURCE_X, p->sx) || !GET(SOURCE_Y, p->sy) || !GET(SOURCE_WIDTH, p->sw) || !GET(SOURCE_HEIGHT, p->sh)) return false;
    GET(KITTY_KIND, kind);
    p->slice = kind == GHOSTTY_RENDER_STATE_KITTY_PLACEMENT_KIND_VIRTUAL;
    p->layer = layer;
    p->x = (int64_t)col * s->cell_px_w + dx;
    p->y = (int64_t)row * s->cell_px_h + dy;
    return p->w && p->h && p->sw && p->sh;
}

// Placeholder cells come as one strip for each row. Joined again, they leave no seams.
static bool join(Frame *f, const Placement *p) {
    for (uint32_t i = f->placement_count; p->slice && i-- > 0;) {
        Placement *q = &f->placements[i];
        if (!q->slice || q->id != p->id || q->x != p->x || q->w != p->w || q->sx != p->sx || q->sw != p->sw || q->y + q->h != p->y) continue;
        int64_t gap = (int64_t)q->sy + q->sh - p->sy;
        // Both strips must show the image at one scale; whole numbers leave a pixel of play.
        if (gap < -1 || gap > 1 || fabs((double)q->h / q->sh - (double)p->h / p->sh) * p->sh > 2) continue;
        q->sh = p->sy + p->sh - q->sy;
        q->h += p->h;
        return true;
    }
    return false;
}

void image_tick(Session *s) {
    GhosttyKittyGraphics storage = NULL;
    uint64_t next = 0, now = (uint64_t)clock_ns() / 1000000;
    s->animate_at = 0;
    if (ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, &storage) != GHOSTTY_SUCCESS || !storage) return;
    if (ghostty_kitty_graphics_animation_tick(storage, now, &next) != GHOSTTY_SUCCESS) return;
    if (next < now + 10) next = now + 10; // no program may ask for more than the screen can show
    s->animate_at = (int64_t)next * 1000000;
}

void image_prepare(Session *s, VivaCtx ctx) {
    Frame *f = &s->frame;
    GhosttyKittyGraphics storage = NULL;
    f->placement_count = 0;
    s->picture_turn++;
    if (ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, &storage) == GHOSTTY_SUCCESS && storage &&
        ghostty_render_state_get(s->render, GHOSTTY_RENDER_STATE_DATA_IMAGE_ITERATOR, &s->images) == GHOSTTY_SUCCESS) {
        while (f->placement_count < MAX_PLACEMENTS && ghostty_render_state_image_iterator_next(s->images)) {
            Placement p = {0};
            if (read_placement(s, &p) && !join(f, &p)) f->placements[f->placement_count++] = p;
        }
    }
    sort(f->placements, f->placement_count);
    uint32_t kept = 0;
    float ux = s->cell_px_w ? s->look.cell_w / s->cell_px_w : 1, uy = s->cell_px_h ? s->look.cell_h / s->cell_px_h : 1;
    Box grid = {PAD_X, PAD_Y, f->cols * s->look.cell_w, f->row_count * s->look.cell_h};
    memset(f->placed, 0, sizeof f->placed);
    for (uint32_t i = 0; i < f->placement_count; i++) {
        Placement p = f->placements[i];
        float x = PAD_X + p.x * ux, y = PAD_Y + p.y * uy, w = p.w * ux, h = p.h * uy;
        float left = fmaxf(x, grid.x), top = fmaxf(y, grid.y);
        p.clip = (Box){left, top, fminf(x + w, grid.x + grid.w) - left, fminf(y + h, grid.y + grid.h) - top};
        if (p.clip.w <= 0 || p.clip.h <= 0) continue;
        uint32_t factor = p.sw / p.w < p.sh / p.h ? p.sw / p.w : p.sh / p.h; // shown much smaller than it is
        const Picture *pic = picture(s, ctx, storage, p.id, p.generation, factor ? factor : 1);
        if (!pic) continue;
        float kx = w / p.sw, ky = h / p.sh;
        p.all = (Box){x - p.sx * kx, y - p.sy * ky, pic->width * kx, pic->height * ky};
        if (p.all.w > MAX_EXTENT || p.all.h > MAX_EXTENT) continue;
        p.handle = pic->handle;
        f->placed[p.layer]++;
        f->placements[kept++] = p;
    }
    f->placement_count = kept;
    // What went out of view may come back soon, but not for any price.
    for (;;) {
        size_t idle = 0;
        uint32_t oldest = UINT32_MAX;
        for (uint32_t i = 0; i < s->picture_count; i++) {
            if (s->pictures[i].used == s->picture_turn) continue;
            idle += s->pictures[i].bytes;
            if (oldest == UINT32_MAX || s->pictures[i].used < s->pictures[oldest].used) oldest = i;
        }
        if (idle <= IDLE_BYTES) break;
        drop(s, ctx, oldest);
    }
}

// The library opens the file a program names and reads until its end, on the thread that draws the
// desktop. A pipe or a device could stop everything there, so only plain files may pass. A command
// that names a file is held until it is complete; all else goes straight through.
static bool names_plain_file(const uint8_t *text, size_t len) {
    char path[4096];
    size_t n = 0;
    uint32_t bits = 0, have = 0;
    while (len && text[len - 1] == '=') len--;
    for (size_t i = 0; i < len; i++) {
        uint8_t c = text[i];
        int v = c >= 'A' && c <= 'Z' ? c - 'A' : c >= 'a' && c <= 'z' ? c - 'a' + 26 : c >= '0' && c <= '9' ? c - '0' + 52 : c == '+' ? 62 : c == '/' ? 63 : -1;
        if (v < 0) return false;
        bits = bits << 6 | (uint32_t)v;
        have += 6;
        if (have < 8) continue;
        have -= 8;
        if (n == sizeof path - 1 || !(path[n++] = (char)(bits >> have))) return false;
    }
    path[n] = 0;
    return n && plain_file(path);
}

static bool names_file(const char *control, size_t len, bool *parts) {
    bool file = false;
    for (size_t i = 0; i + 2 < len; i++) {
        if (i && control[i - 1] != ',') continue;
        if (!memcmp(control + i, "t=f", 3) || !memcmp(control + i, "t=t", 3)) file = true;
        if (!memcmp(control + i, "m=1", 3)) *parts = true;
    }
    return file;
}

static void command_end(Session *s) {
    Command *c = &s->command;
    bool parts = false;
    if (c->state == COMMAND_CONTROL || c->state == COMMAND_FILE) {
        size_t control = c->state == COMMAND_FILE ? c->control : c->count;
        if (c->state == COMMAND_FILE && (names_file((char *)c->data + 3, control - 3, &parts), parts || !names_plain_file(c->data + control + 1, c->count - control - 1))) {
            memcpy(c->data + control + 1, "Lw==", 4); // a directory, which the library turns down with an answer
            c->count = control + 5;
        }
        ghostty_terminal_vt_write(s->term, c->data, c->count);
    }
    c->state = COMMAND_NONE;
}

void image_feed(Session *s, const uint8_t *data, size_t len) {
    Command *c = &s->command;
    size_t from = 0; // what the library has not seen yet
    for (size_t i = 0; i < len; i++) {
        uint8_t b = data[i];
        bool ends = b == 0x1b || b == 0x18 || b == 0x1a;
        switch (c->state) {
        case COMMAND_NONE: {
            const uint8_t *at = memchr(data + i, 0x1b, len - i);
            i = at ? (size_t)(at - data) : len;
            if (at) c->state = COMMAND_ESCAPE;
            break;
        }
        case COMMAND_ESCAPE:
            if (b == '_') c->state = COMMAND_APC;
            else if (b >= 0x20 && b != 0x7f && b != 0x1b) c->state = COMMAND_NONE;
            else if (b == 0x18 || b == 0x1a) c->state = COMMAND_NONE; // other controls leave the sequence open
            break;
        case COMMAND_APC:
            if (b != 'G') {
                c->state = b == 0x1b ? COMMAND_ESCAPE : COMMAND_NONE;
                break;
            }
            // The library is within the sequence already: end it, and begin it again with the whole command.
            if (i > from) ghostty_terminal_vt_write(s->term, data + from, i - from);
            memcpy(c->data, "\x1b_G", 3);
            c->count = 3;
            c->state = COMMAND_CONTROL;
            from = i + 1;
            break;
        case COMMAND_CONTROL:
        case COMMAND_FILE:
            if (ends) {
                command_end(s);
                from = i;
                c->state = b == 0x1b ? COMMAND_ESCAPE : COMMAND_NONE;
                break;
            }
            from = i + 1;
            if (c->count == sizeof c->data) { // longer than any path
                c->state = COMMAND_SKIP;
                break;
            }
            c->data[c->count++] = b;
            if (b == ';' && c->state == COMMAND_CONTROL) {
                bool parts = false;
                c->control = c->count - 1;
                if (names_file((char *)c->data + 3, c->control - 3, &parts)) {
                    c->state = COMMAND_FILE;
                } else {
                    ghostty_terminal_vt_write(s->term, c->data, c->count);
                    c->state = COMMAND_NONE; // the pixels, up to the next escape
                }
            }
            break;
        case COMMAND_SKIP:
            from = i + 1;
            if (!ends) break;
            from = i;
            c->state = b == 0x1b ? COMMAND_ESCAPE : COMMAND_NONE;
            break;
        }
    }
    if (from < len) ghostty_terminal_vt_write(s->term, data + from, len - from);
}
