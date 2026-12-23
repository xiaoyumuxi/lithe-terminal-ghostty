// The page in the desktop's Settings window. The desktop owns every value and hands over all the words;
// a change goes back to it, for this and every other terminal. Only what works here is shown.
#import <Foundation/Foundation.h>

#include "session.h"

typedef VivaStatus (^Body)(VivaCtx);

#define TRY(call) do { VivaStatus rc_ = (call); if (rc_ != VIVA_OK) return rc_; } while (0)

enum { MAX_OPTIONS = 256, MIN_SIZE = 6, MAX_SIZE = 72 };

static NSMutableDictionary *config(const Session *s) { return (__bridge NSMutableDictionary *)s->config; }

static NSDictionary *part(const Session *s, NSString *key) {
    id value = config(s)[key];
    return [value isKindOfClass:NSDictionary.class] ? value : @{};
}

static NSString *word(id value) { return [value isKindOfClass:NSString.class] ? value : @""; }
static NSString *label(const Session *s, NSString *key) { return word(part(s, @"labels")[key]); }
static double number(id value) { return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0; }

static NSArray *list(const Session *s, NSString *key) {
    id value = config(s)[key];
    return [value isKindOfClass:NSArray.class] ? value : @[];
}

// Lives as long as the pool around one drawing.
static VivaStr str(NSString *text) {
    const char *p = text.UTF8String;
    return (VivaStr){p ? p : "", p ? (uint32_t)strlen(p) : 0, 0};
}

static VivaColor tint(const Session *s, NSString *key, uint32_t token) {
    id c = part(s, @"colors")[key];
    if (![c isKindOfClass:NSArray.class] || [c count] != 4 || number(c[3]) == 0) return (VivaColor){.token = token};
    return (VivaColor){(uint8_t)number(c[0]), (uint8_t)number(c[1]), (uint8_t)number(c[2]), (uint8_t)number(c[3]), VIVA_COLOR_LITERAL};
}

// Tells the desktop, and shows the new value until its answer arrives.
static void change(Session *s, NSString *key, id value) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{key: value} options:0 error:nil];
    if (!data || data.length > LITHE_TERM_MAX_TEXT || s->update(s->owner, data.bytes, (uint32_t)data.length) != LITHE_TERM_OK) return;
    if ([value isKindOfClass:NSNumber.class] && [key isEqualToString:@"scrollback"]) {
        NSMutableDictionary *lines = [part(s, key) mutableCopy];
        lines[@"value"] = value;
        value = lines;
    }
    if (![key isEqualToString:@"fontPage"]) config(s)[key] = value;
}

static void change_member(Session *s, NSString *key, NSString *member, id value) {
    NSMutableDictionary *next = [part(s, key) mutableCopy]; // the desktop takes the whole group
    if ([next[member] isEqual:value]) return;
    next[member] = value;
    change(s, key, next);
}

static VivaStatus VIVA_CALL run(VivaCtx ctx, void *user) { return ((__bridge Body)user)(ctx); }

static VivaStatus text(Session *s, VivaCtx ctx, NSString *value, float size, float weight, VivaColor color, bool grow) {
    if (grow) {
        VivaLayoutArgs layout = {.size = sizeof layout, .mask = VIVA_LAYOUT_GROW | VIVA_LAYOUT_MIN_WIDTH, .grow = 1};
        TRY(viva_layout(s->call, ctx, &layout));
    }
    VivaStr span = str(value);
    VivaParagraphArgs args = {.size = sizeof args, .mask = VIVA_TEXT_FONT_SIZE | VIVA_TEXT_COLOR | VIVA_TEXT_WEIGHT,
        .text = &span, .font_size = size, .weight = weight, .color = color};
    return viva_paragraph(s->call, ctx, &args);
}

static VivaStatus tooltip(Session *s, VivaCtx ctx, NSString *value) {
    VivaStr span = str(value);
    return span.len ? viva_tooltip(s->call, ctx, 0, span.data, span.len) : VIVA_OK;
}

// An (i) that explains itself on hover, and stays open after a click.
static VivaStatus help(Session *s, VivaCtx ctx, uint32_t key, NSString *title, NSString *value) {
    if (!value.length) return VIVA_OK;
    TRY(tooltip(s, ctx, value));
    VivaLayoutArgs layout = {.size = sizeof layout, .width = 22, .height = 22, .mask = VIVA_LAYOUT_WIDTH | VIVA_LAYOUT_HEIGHT |
        VIVA_LAYOUT_PAD_LEFT | VIVA_LAYOUT_PAD_RIGHT | VIVA_LAYOUT_SHRINK};
    TRY(viva_layout(s->call, ctx, &layout));
    VivaStyleArgs style = {.size = sizeof style, .mask = VIVA_STYLE_FOREGROUND, .foreground = tint(s, @"accent", VIVA_COLOR_ACCENT)};
    TRY(viva_style(s->call, ctx, &style));
    uint32_t clicked = 0, state = 0;
    TRY(viva_button_variant(s->call, ctx, key, VIVA_BUTTON_GHOST, "ⓘ", sizeof "ⓘ" - 1, &clicked));
    if (clicked) s->help_open = key;
    if (s->help_open != key) return VIVA_OK;
    VivaStr name = str(title), description = str(value);
    VivaPopoverArgs panel = {.size = sizeof panel, .key = key, .anchor_key = key, .flags = VIVA_POPOVER_INSTANT, .open = 1,
        .width = 320, .offset = 4, .title = &name, .description = &description};
    TRY(viva_popover(s->call, ctx, &panel, &state));
    if (!(state & VIVA_OVERLAY_OPEN)) s->help_open = 0;
    return VIVA_OK;
}

static VivaStatus row(Session *s, VivaCtx ctx, uint32_t key, float height, float gap, Body body) {
    VivaLayoutArgs layout = {.size = sizeof layout, .mask = VIVA_LAYOUT_MIN_HEIGHT | VIVA_LAYOUT_ITEMS, .min_height = height, .items = VIVA_ALIGN_CENTER};
    TRY(viva_layout(s->call, ctx, &layout));
    return viva_row(s->call, ctx, key, 0, gap, run, (__bridge void *)body);
}

static VivaStatus card(Session *s, VivaCtx ctx, uint32_t key, NSString *title, NSString *more, Body body) {
    TRY(row(s, ctx, key, 22, 4, ^VivaStatus(VivaCtx c) {
        TRY(text(s, c, title, 12, 0.23f, tint(s, @"muted", VIVA_COLOR_MUTED_FOREGROUND), false));
        return help(s, c, key + 2, title, more);
    }));
    VivaLayoutArgs layout = {.size = sizeof layout, .pad_top = 7, .pad_bottom = 7, .pad_left = 14, .pad_right = 14, .items = VIVA_ALIGN_STRETCH,
        .mask = VIVA_LAYOUT_SHRINK | VIVA_LAYOUT_MIN_WIDTH | VIVA_LAYOUT_PAD_TOP | VIVA_LAYOUT_PAD_BOTTOM | VIVA_LAYOUT_PAD_LEFT |
            VIVA_LAYOUT_PAD_RIGHT | VIVA_LAYOUT_ITEMS};
    TRY(viva_layout(s->call, ctx, &layout));
    VivaStyleArgs style = {.size = sizeof style, .background = tint(s, @"card", VIVA_COLOR_CARD), .border_color = tint(s, @"line", VIVA_COLOR_BORDER),
        .border_width = 0.5f, .radius = 8,
        .mask = VIVA_STYLE_BACKGROUND | VIVA_STYLE_BORDER_COLOR | VIVA_STYLE_BORDER_WIDTH | VIVA_STYLE_RADIUS};
    TRY(viva_style(s->call, ctx, &style));
    return viva_column(s->call, ctx, key + 1, 0, 6, run, (__bridge void *)body);
}

// A list to choose from. The index of a new choice goes to `chosen`.
static VivaStatus choice(Session *s, VivaCtx ctx, uint32_t key, NSString *name, NSArray<NSString *> *options, NSInteger now, float width,
                         bool search, bool enabled, void (^chosen)(NSInteger)) {
    VivaStr spans[MAX_OPTIONS], title = str(name);
    uint32_t count = (uint32_t)MIN(options.count, (NSUInteger)MAX_OPTIONS);
    for (uint32_t i = 0; i < count; i++) spans[i] = str(options[i]);
    VivaLayoutArgs layout = {.size = sizeof layout, .mask = VIVA_LAYOUT_WIDTH, .width = width};
    TRY(viva_layout(s->call, ctx, &layout));
    VivaChoiceArgs args = {.size = sizeof args, .key = key, .flags = VIVA_CHOICE_SET_VALUE | (enabled ? 0 : VIVA_CHOICE_DISABLED),
        .value = now >= 0 && now < count ? (int32_t)now : -1, .label = &title, .options = spans, .count = count, .owner = s->owner, .generation = s->generation};
    VivaChoiceState state = {.size = sizeof state};
    TRY(search ? viva_combobox(s->call, ctx, &args, &state) : viva_select(s->call, ctx, &args, &state));
    if (state.flags & VIVA_CHOICE_CHANGED && state.value >= 0 && (uint32_t)state.value < count && state.value != now) chosen(state.value);
    return VIVA_OK;
}

static VivaStatus choice_row(Session *s, VivaCtx ctx, uint32_t key, NSString *name, NSString *more, NSArray<NSString *> *options, NSInteger now,
                             bool enabled, void (^chosen)(NSInteger)) {
    return row(s, ctx, key, 28, 4, ^VivaStatus(VivaCtx c) {
        TRY(text(s, c, name, 12, 0, tint(s, @"text", VIVA_COLOR_FOREGROUND), !more.length));
        if (more.length) {
            TRY(help(s, c, 1, name, more));
            TRY(viva_spacer(s->call, c));
        }
        return choice(s, c, 2, name, options, now, 200, false, enabled, chosen);
    });
}

static VivaStatus switch_row(Session *s, VivaCtx ctx, uint32_t key, NSString *name, NSString *more, bool on, void (^changed)(bool)) {
    return row(s, ctx, key, 36, 6, ^VivaStatus(VivaCtx c) { // the switch reacts beyond its visible track
        VivaStr title = str(name);
        VivaChoiceArgs args = {.size = sizeof args, .key = 1, .flags = VIVA_CHOICE_SET_VALUE, .value = on, .label = &title,
            .owner = s->owner, .generation = s->generation};
        VivaChoiceState state = {.size = sizeof state};
        TRY(viva_switch(s->call, c, &args, &state));
        if (state.flags & VIVA_CHOICE_CHANGED) changed(state.flags & VIVA_CHOICE_CHECKED);
        return help(s, c, 2, name, more);
    });
}

static VivaStatus button(Session *s, VivaCtx ctx, uint32_t key, NSString *name, NSString *tip, void (^clicked)(void)) {
    VivaStr title = str(name);
    uint32_t hit = 0;
    TRY(tooltip(s, ctx, tip));
    TRY(viva_button_variant(s->call, ctx, key, VIVA_BUTTON_GHOST, title.data, title.len, &hit));
    if (hit) clicked();
    return VIVA_OK;
}

static VivaStatus fonts(Session *s, VivaCtx ctx) {
    NSArray *families = list(s, @"fontFamilies");
    NSDictionary *font = part(s, @"font");
    bool loaded = number(config(s)[@"fontsLoaded"]) != 0;
    NSInteger page = (NSInteger)number(config(s)[@"fontPage"]), pages = (NSInteger)number(config(s)[@"fontPages"]);
    TRY(row(s, ctx, 1, 28, 4, ^VivaStatus(VivaCtx c) {
        NSMutableArray *names = [NSMutableArray array];
        NSString *family = word(font[@"family"]), *missing = word(config(s)[@"fontMissingLabel"]);
        for (id name in families) [names addObject:!names.count ? word(config(s)[@"fontAutoLabel"]) :
            missing.length && [name isEqual:family] ? missing : word(name)];
        TRY(text(s, c, label(s, @"fontFamily"), 12, 0, tint(s, @"text", VIVA_COLOR_FOREGROUND), true));
        if (loaded && page > 0) TRY(button(s, c, 1, @"‹", label(s, @"fontPrevious"), ^{ change(s, @"fontPage", @(page - 1)); }));
        TRY(choice(s, c, 2, label(s, @"fontFamily"), names, (NSInteger)[families indexOfObject:family], 300, true, loaded, ^(NSInteger i) {
            change_member(s, @"font", @"family", word(families[(NSUInteger)i]));
        }));
        if (loaded && page + 1 < pages) TRY(button(s, c, 3, @"›", label(s, @"fontNext"), ^{ change(s, @"fontPage", @(page + 1)); }));
        return VIVA_OK;
    }));
    NSMutableArray *sizes = [NSMutableArray array], *weights = [NSMutableArray array], *spacings = [NSMutableArray array];
    for (int i = MIN_SIZE; i <= MAX_SIZE; i++) [sizes addObject:@(i).stringValue];
    TRY(choice_row(s, ctx, 2, label(s, @"fontSize"), nil, sizes, (NSInteger)number(font[@"size"]) - MIN_SIZE, true, ^(NSInteger i) {
        change_member(s, @"font", @"size", @(i + MIN_SIZE));
    }));
    int weight = (int)number(font[@"weight"]);
    for (int i = 100; i <= 900; i += 100) {
        if (weight > i - 100 && weight < i) [weights addObject:@(weight).stringValue]; // set elsewhere, between two steps
        [weights addObject:@(i).stringValue];
    }
    TRY(choice_row(s, ctx, 3, label(s, @"fontWeight"), label(s, @"fontWeightHelp"), weights, (NSInteger)[weights indexOfObject:@(weight).stringValue], true,
        ^(NSInteger i) { change_member(s, @"font", @"weight", @([weights[(NSUInteger)i] intValue])); }));
    [spacings addObject:word(config(s)[@"fontSpacingAutoLabel"])];
    for (int i = 10; i <= 30; i++) [spacings addObject:[NSString stringWithFormat:@"%d.%d", i / 10, i % 10]];
    double spacing = number(font[@"lineSpacing"]);
    TRY(choice_row(s, ctx, 4, label(s, @"fontSpacing"), nil, spacings, spacing > 0 ? lround(spacing * 10) - 9 : 0, true, ^(NSInteger i) {
        change_member(s, @"font", @"lineSpacing", i ? @((i + 9) / 10.0) : @0);
    }));
    return switch_row(s, ctx, 5, label(s, @"fontLigatures"), label(s, @"fontLigaturesHelp"), number(font[@"ligatures"]) != 0, ^(bool on) {
        change_member(s, @"font", @"ligatures", @(on));
    });
}

static VivaStatus cursor(Session *s, VivaCtx ctx) {
    NSArray *shapes = @[@"", @"bar", @"underline"], *widths = @[@"thin", @"", @"thick"];
    NSDictionary *now = part(s, @"cursor");
    NSUInteger shape = [shapes indexOfObject:word(now[@"shape"])], width = [widths indexOfObject:word(now[@"thickness"])];
    TRY(choice_row(s, ctx, 1, label(s, @"cursorShape"), nil, @[label(s, @"cursorShapeBlock"), label(s, @"cursorShapeBar"), label(s, @"cursorShapeUnderline")],
        shape == NSNotFound ? 0 : (NSInteger)shape, true, ^(NSInteger i) { change_member(s, @"cursor", @"shape", shapes[(NSUInteger)i]); }));
    return choice_row(s, ctx, 2, label(s, @"cursorThickness"), nil, @[label(s, @"cursorThin"), label(s, @"cursorNormal"), label(s, @"cursorThick")],
        width == NSNotFound ? 1 : (NSInteger)width, true, ^(NSInteger i) { change_member(s, @"cursor", @"thickness", widths[(NSUInteger)i]); });
}

static void set_lines(Session *s, double lines) {
    NSDictionary *now = part(s, @"scrollback");
    double low = number(now[@"min"]), high = number(now[@"max"]);
    lines = fmin(fmax(lines, low), high > low ? high : 1000000);
    s->lines_editing = false;
    s->lines_sync = true;
    if (lines != number(now[@"value"])) change(s, @"scrollback", @((NSInteger)lines));
}

static VivaStatus scrollback(Session *s, VivaCtx ctx) {
    return row(s, ctx, 1, 28, 6, ^VivaStatus(VivaCtx c) {
        NSDictionary *now = part(s, @"scrollback");
        double value = number(now[@"value"]), step = fmax(number(now[@"step"]), 1);
        TRY(text(s, c, label(s, @"scrollbackLines"), 12, 0, tint(s, @"text", VIVA_COLOR_FOREGROUND), true));
        TRY(button(s, c, 1, @"−", label(s, @"scrollbackLess"), ^{ set_lines(s, value - step); }));
        VivaLayoutArgs layout = {.size = sizeof layout, .mask = VIVA_LAYOUT_WIDTH, .width = 90};
        TRY(viva_layout(s->call, c, &layout));
        VivaStr title = str(label(s, @"scrollbackLines")), shown = str([NSString stringWithFormat:@"%.0f", number(part(s, @"scrollback")[@"value"])]);
        VivaTextInputArgs input = {.size = sizeof input, .key = 2, .label = &title, .value = s->lines_sync ? &shown : NULL,
            .owner = s->owner, .generation = s->generation};
        VivaInputState state = {.size = sizeof state};
        TRY(viva_text_field(s->call, c, &input, &state));
        s->lines_sync = false;
        if (state.flags & VIVA_INPUT_CHANGED) s->lines_editing = true;
        // Typed numbers count once they are complete: on Return, or when the field is left.
        if (state.flags & VIVA_INPUT_SUBMITTED || (s->lines_editing && !(state.flags & VIVA_INPUT_FOCUSED))) {
            char digits[8] = {0};
            size_t len = state.value.len;
            bool good = len && len < sizeof digits;
            if (good) memcpy(digits, state.value.data, len);
            set_lines(s, good && strspn(digits, "0123456789") == len ? atoi(digits) : value);
        }
        TRY(button(s, c, 3, @"+", label(s, @"scrollbackMore"), ^{ set_lines(s, value + step); }));
        return button(s, c, 4, label(s, @"scrollbackDefault"), nil, ^{ set_lines(s, number(now[@"default"])); });
    });
}

static VivaStatus shell(Session *s, VivaCtx ctx) {
    NSString *now = word(config(s)[@"shell"]), *missing = word(config(s)[@"shellMissingLabel"]);
    bool loaded = number(config(s)[@"shellsLoaded"]) != 0;
    NSMutableArray *paths = [NSMutableArray arrayWithObject:@""], *names = [NSMutableArray arrayWithObject:word(config(s)[@"shellAutoLabel"])];
    for (id entry in list(s, @"shells")) {
        if (![entry isKindOfClass:NSDictionary.class] || paths.count == MAX_OPTIONS - 1) continue;
        NSString *path = word(entry[@"path"]), *name = word(entry[@"label"]);
        [paths addObject:path];
        [names addObject:name.length ? name : path];
    }
    if (![paths containsObject:now]) {
        [paths addObject:now];
        [names addObject:missing.length ? missing : now];
    }
    return choice_row(s, ctx, 1, label(s, @"defaultShellLabel"), nil, names, (NSInteger)[paths indexOfObject:now], loaded,
        ^(NSInteger i) { change(s, @"shell", paths[(NSUInteger)i]); });
}

static VivaStatus page(Session *s, VivaCtx ctx) {
    TRY(row(s, ctx, 1, 24, 8, ^VivaStatus(VivaCtx c) {
        TRY(text(s, c, word(config(s)[@"title"]), 18, 0.23f, tint(s, @"text", VIVA_COLOR_FOREGROUND), false));
        return text(s, c, word(config(s)[@"badge"]), 12, 0, tint(s, @"muted", VIVA_COLOR_MUTED_FOREGROUND), false);
    }));
    if (list(s, @"fontFamilies").count)
        TRY(card(s, ctx, 10, label(s, @"fontTitle"), label(s, @"fontHelp"), ^VivaStatus(VivaCtx c) { return fonts(s, c); }));
    TRY(card(s, ctx, 20, label(s, @"cursorTitle"), label(s, @"cursorHelp"), ^VivaStatus(VivaCtx c) { return cursor(s, c); }));
    TRY(card(s, ctx, 30, label(s, @"scrollbackTitle"), label(s, @"scrollbackHelp"), ^VivaStatus(VivaCtx c) { return scrollback(s, c); }));
    TRY(card(s, ctx, 40, label(s, @"defaultShellTitle"), label(s, @"defaultShellHelp"), ^VivaStatus(VivaCtx c) { return shell(s, c); }));
    return card(s, ctx, 50, label(s, @"behaviorTitle"), nil, ^VivaStatus(VivaCtx c) {
        TRY(switch_row(s, c, 2, label(s, @"shellIntegration"), label(s, @"shellIntegrationHelp"),
            number(part(s, @"behavior")[@"disableShellIntegration"]) == 0,
            ^(bool on) { change_member(s, @"behavior", @"disableShellIntegration", @((bool)!on)); }));
        if (!number(config(s)[@"optionAsMetaOffered"])) return VIVA_OK;
        return switch_row(s, c, 1, label(s, @"optionAsMeta"), label(s, @"optionAsMetaHelp"), number(part(s, @"behavior")[@"optionAsMeta"]) != 0,
            ^(bool on) { change_member(s, @"behavior", @"optionAsMeta", @(on)); });
    });
}

VivaStatus settings_draw(Session *s, VivaCtx ctx) {
    if (!s->config) return VIVA_OK;
    @autoreleasepool {
        VivaLayoutArgs layout = {.size = sizeof layout, .pad_top = 16, .pad_bottom = 20, .pad_left = 20, .pad_right = 20, .items = VIVA_ALIGN_STRETCH,
            .shrink = 1, .mask = VIVA_LAYOUT_PAD_TOP | VIVA_LAYOUT_PAD_BOTTOM | VIVA_LAYOUT_PAD_LEFT | VIVA_LAYOUT_PAD_RIGHT |
                VIVA_LAYOUT_ITEMS | VIVA_LAYOUT_SHRINK | VIVA_LAYOUT_MIN_HEIGHT};
        TRY(viva_layout(s->call, ctx, &layout));
        Body body = ^VivaStatus(VivaCtx c) { return page(s, c); };
        VivaScrollArgs scroll = {.size = sizeof scroll, .key = 1, .flags = VIVA_SCROLL_FLAG_SCROLLBARS, .direction = VIVA_SCROLL_DIRECTION_VERTICAL,
            .grow = 1, .gap = 8, .children = run, .user = (__bridge void *)body};
        VivaScrollState state = {.size = sizeof state};
        return viva_scroll(s->call, ctx, &scroll, &state);
    }
}

int32_t settings_configure(Session *s, const uint8_t *json, uint32_t len) {
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:json length:len];
        id next = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
        if (![next isKindOfClass:NSDictionary.class]) return LITHE_TERM_INVALID;
        double before = s->config ? number(part(s, @"scrollback")[@"value"]) : -1;
        settings_close(s);
        s->config = (void *)CFBridgingRetain(next);
        if (!s->lines_editing || number(part(s, @"scrollback")[@"value"]) != before) {
            s->lines_editing = false;
            s->lines_sync = true;
        }
        return LITHE_TERM_OK;
    }
}

void settings_close(Session *s) {
    if (s->config) CFRelease(s->config);
    s->config = NULL;
}
