// The JSON the host hands over, read with Foundation.
#import <Foundation/Foundation.h>

#include "session.h"

static id parse(const uint8_t *json, uint32_t len) {
    NSData *data = [NSData dataWithBytesNoCopy:(void *)json length:len freeWhenDone:NO];
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static NSDictionary *object(NSDictionary *from, NSString *key) {
    id value = from[key];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static NSString *string(NSDictionary *from, NSString *key) {
    id value = from[key];
    return [value isKindOfClass:NSString.class] ? value : @"";
}

static NSNumber *number(NSDictionary *from, NSString *key) {
    id value = from[key];
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}

// #rrggbb, opaque, or #rrggbbaa.
static bool color(id text, Rgba *out) {
    if (![text isKindOfClass:NSString.class]) return false;
    const char *p = [text UTF8String];
    size_t len = strlen(p);
    if (p[0] != '#' || (len != 7 && len != 9) || strspn(p + 1, "0123456789abcdefABCDEF") != len - 1) return false;
    unsigned long v = strtoul(p + 1, NULL, 16);
    if (len == 7) v = v << 8 | 0xff;
    *out = (Rgba){(uint8_t)(v >> 24), (uint8_t)(v >> 16), (uint8_t)(v >> 8), (uint8_t)v};
    return true;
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
    @autoreleasepool {
        look_default(l);
        NSDictionary *root = parse(json, len);
        if (!root) return false;
        NSDictionary *colors = object(root, @"colors"), *font = object(root, @"font");
        NSDictionary *cursor = object(root, @"cursor"), *behavior = object(root, @"behavior");
        if (color(colors[@"background"], &l->ground)) {
            l->solid = l->ground;
            l->solid.a = 255;
        }
        color(colors[@"solid"], &l->solid);
        color(colors[@"foreground"], &l->foreground);
        l->cursor = l->foreground;
        color(colors[@"cursor"], &l->cursor);
        color(colors[@"selection"], &l->selection);
        NSArray *ansi = colors[@"ansi"];
        if ([ansi isKindOfClass:NSArray.class]) {
            Rgba c;
            for (NSUInteger i = 0; i < 16 && i < ansi.count; i++)
                if (color(ansi[i], &c)) l->palette[i] = (GhosttyColorRgb){c.r, c.g, c.b};
        }
        l->face = number(font, @"face").unsignedIntValue;
        l->ligatures = number(font, @"ligatures").boolValue;
        l->weight = fminf(fmaxf(number(font, @"weight").floatValue, 0), 1);
        float size = number(font, @"size").floatValue;
        if (size >= 1 && size <= 512) {
            l->size = size;
            l->cell_w = size * 0.6f; // about a mono cell, until the host measured the font
            l->cell_h = roundf(size * 1.3f);
        }
        float w = number(font, @"cellWidth").floatValue, h = number(font, @"cellHeight").floatValue;
        if (w >= 1 && h >= 1 && w <= 1024 && h <= 1024) {
            l->cell_w = w;
            l->cell_h = h;
        }
        NSString *shape = string(cursor, @"shape"), *thickness = string(cursor, @"thickness");
        if ([shape isEqualToString:@"bar"]) l->shape = GHOSTTY_CURSOR_STYLE_BAR;
        if ([shape isEqualToString:@"underline"]) l->shape = GHOSTTY_CURSOR_STYLE_UNDERLINE;
        if ([thickness isEqualToString:@"thin"]) { l->bar = 2; l->underline = 1; }
        if ([thickness isEqualToString:@"thick"]) { l->bar = 5; l->underline = 3; }
        NSNumber *lines = number(root, @"scrollback");
        if (lines) l->scrollback = (size_t)MIN(MAX(lines.longLongValue, 0), 1000000);
        l->option_as_meta = number(behavior, @"optionAsMeta").boolValue;
        return true;
    }
}

bool selection_matches(const uint8_t *json, uint32_t len) {
    @autoreleasepool {
        NSDictionary *root = parse(json, len);
        return [string(root, @"provider") isEqualToString:@PROVIDER_ID] &&
            [string(root, @"variant") isEqualToString:@"canvas"] &&
            [string(root, @"session") isEqualToString:@"stream"] &&
            [string(root, @"surface") isEqualToString:@"canvas"];
    }
}

void emit_link(Session *s, bool uri, const char *text, size_t len) {
    @autoreleasepool {
        NSString *value = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!value.length) return;
        NSDictionary *event = uri ? @{@"event": @"openLink", @"uri": value} : @{@"event": @"openTextLink", @"text": value};
        NSData *data = [NSJSONSerialization dataWithJSONObject:event options:0 error:nil];
        if (data && data.length <= LITHE_TERM_MAX_TEXT) s->emit(s->owner, data.bytes, (uint32_t)data.length);
    }
}
