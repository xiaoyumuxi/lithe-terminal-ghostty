// What the desktop says about the look of a terminal, and what a terminal tells it.
#include "session.h"

#include <math.h>

// #rrggbb, opaque, or #rrggbbaa.
static bool color(const Json *value, Rgba *out) {
    const char *p = json_string(value);
    size_t len = strlen(p);
    if (p[0] != '#' || (len != 7 && len != 9) || strspn(p + 1, "0123456789abcdefABCDEF") != len - 1) return false;
    unsigned long long v = strtoull(p + 1, NULL, 16);
    if (len == 7) v = v << 8 | 0xff;
    *out = (Rgba){(uint8_t)(v >> 24), (uint8_t)(v >> 16), (uint8_t)(v >> 8), (uint8_t)v};
    return true;
}

static double number(const Json *from, const char *name, double low, double high) {
    return fmin(fmax(json_number(json_get(from, name)), low), high);
}

void look_default(Look *l) {
    static const GhosttyColorRgb ansi[16] = {
        {24, 28, 36}, {237, 103, 110}, {141, 203, 130}, {232, 190, 98},
        {101, 159, 232}, {188, 139, 211}, {94, 198, 202}, {203, 211, 220},
        {106, 116, 132}, {255, 132, 135}, {167, 228, 153}, {255, 218, 132},
        {133, 188, 255}, {216, 165, 245}, {134, 222, 224}, {255, 255, 255},
    };
    *l = (Look){.ground = {23, 29, 39, 255}, .solid = {23, 29, 39, 255}, .foreground = {222, 230, 240, 255},
        .cursor = {222, 230, 240, 255}, .selection = {48, 86, 138, 255}, .size = 12, .cell_w = 7, .cell_h = 16,
        .shape = GHOSTTY_CURSOR_STYLE_BLOCK, .bar = 3, .underline = 2, .scrollback = 10000};
    ghostty_color_palette_default(l->palette);
    memcpy(l->palette, ansi, sizeof ansi);
}

// A missing or unusable member keeps the default.
bool look_parse(Look *l, const uint8_t *json, uint32_t len) {
    JsonDoc doc;
    look_default(l);
    if (!json_open(&doc, json, len)) return false;
    const Json *root = &doc.root;
    bool good = root->type == JSON_OBJECT;
    const Json *colors = json_get(root, "colors"), *font = json_get(root, "font");
    const Json *cursor = json_get(root, "cursor"), *behavior = json_get(root, "behavior");
    if (color(json_get(colors, "background"), &l->ground)) {
        l->solid = l->ground;
        l->solid.a = 255;
    }
    color(json_get(colors, "solid"), &l->solid);
    color(json_get(colors, "foreground"), &l->foreground);
    l->cursor = l->foreground;
    color(json_get(colors, "cursor"), &l->cursor);
    color(json_get(colors, "selection"), &l->selection);
    const Json *ansi = json_get(colors, "ansi"), *c = ansi->type == JSON_ARRAY ? ansi->first : NULL;
    Rgba rgb;
    for (int i = 0; i < 16 && c; i++, c = c->next)
        if (color(c, &rgb)) l->palette[i] = (GhosttyColorRgb){rgb.r, rgb.g, rgb.b};
    l->face = (uint32_t)number(font, "face", 0, UINT32_MAX);
    l->ligatures = number(font, "ligatures", 0, 1) != 0;
    l->weight = (float)number(font, "weight", 0, 1);
    float size = (float)number(font, "size", 0, 1000);
    if (size >= 1 && size <= 512) {
        l->size = size;
        l->cell_w = size * 0.6f; // about a mono cell, until the host measured the font
        l->cell_h = roundf(size * 1.3f);
    }
    float w = (float)number(font, "cellWidth", 0, 2000), h = (float)number(font, "cellHeight", 0, 2000);
    if (w >= 1 && h >= 1 && w <= 1024 && h <= 1024) {
        l->cell_w = w;
        l->cell_h = h;
    }
    const char *shape = json_string(json_get(cursor, "shape")), *thickness = json_string(json_get(cursor, "thickness"));
    if (!strcmp(shape, "bar")) l->shape = GHOSTTY_CURSOR_STYLE_BAR;
    if (!strcmp(shape, "underline")) l->shape = GHOSTTY_CURSOR_STYLE_UNDERLINE;
    if (!strcmp(thickness, "thin")) { l->bar = 2; l->underline = 1; }
    if (!strcmp(thickness, "thick")) { l->bar = 5; l->underline = 3; }
    if (json_get(root, "scrollback")->type == JSON_NUMBER) l->scrollback = (size_t)number(root, "scrollback", 0, 1000000);
    l->option_as_meta = number(behavior, "optionAsMeta", 0, 1) != 0;
    json_close(&doc);
    return good;
}

bool selection_matches(const uint8_t *json, uint32_t len) {
    JsonDoc doc;
    if (!json_open(&doc, json, len)) return false;
    bool good = !strcmp(json_string(json_get(&doc.root, "provider")), PROVIDER_ID) &&
        !strcmp(json_string(json_get(&doc.root, "variant")), "canvas") &&
        !strcmp(json_string(json_get(&doc.root, "session")), "stream") &&
        !strcmp(json_string(json_get(&doc.root, "surface")), "canvas");
    json_close(&doc);
    return good;
}

void emit_link(Session *s, bool uri, const char *text, size_t len) {
    for (size_t i = 0, n = 0; i < len; i += n) {
        uint32_t c;
        if (!(n = rune((const uint8_t *)text + i, len - i, &c))) return;
    }
    JsonText event = {0};
    json_put(&event, uri ? "{\"event\":\"openLink\",\"uri\":" : "{\"event\":\"openTextLink\",\"text\":");
    json_put_string(&event, text, len);
    json_put(&event, "}");
    if (len && !event.failed && event.len <= LITHE_TERM_MAX_TEXT) s->emit(s->owner, (const uint8_t *)event.data, (uint32_t)event.len);
    free(event.data);
}
