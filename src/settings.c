// The page in the desktop's Settings window. The desktop owns every value and hands over all the words;
// a change goes back to it, for this and every other terminal. Only what works here is shown.
#include "session.h"

#include <math.h>
#include <stdio.h>

#define TRY(call) do { VivaStatus rc_ = (call); if (rc_ != VIVA_OK) return rc_; } while (0)

enum { MAX_OPTIONS = 256, MIN_SIZE = 6, MAX_SIZE = 72, MIN_SPACING = 10, MAX_SPACING = 30 }; // the spacing in tenths

static const Json *part(const Session *s, const char *key) { return json_get(&s->config.root, key); }
static const char *word(const Session *s, const char *key) { return json_string(part(s, key)); }
static const char *label(const Session *s, const char *key) { return json_string(json_get(part(s, "labels"), key)); }
static double number(const Session *s, const char *key, const char *name) { return json_number(json_get(part(s, key), name)); }
static const Json *list(const Session *s, const char *key) { return part(s, key)->type == JSON_ARRAY ? part(s, key)->first : NULL; }

static VivaStr str(const char *text) { return (VivaStr){text, (uint32_t)strlen(text), 0}; }
static Json text_value(const char *text) { return (Json){.type = JSON_STRING, .text = text}; }
static Json number_value(double value) { return (Json){.type = JSON_NUMBER, .number = value}; }
static Json bool_value(bool value) { return (Json){.type = value ? JSON_TRUE : JSON_FALSE}; }

// The text begins with a number, or this is 0.
static int whole(const char *text) { return (int)strtol(text, NULL, 10); }

static VivaColor tint(const Session *s, const char *key, uint32_t token) {
    const Json *color = json_get(part(s, "colors"), key);
    uint8_t c[4] = {0};
    int n = 0;
    if (json_count(color) == 4) for (const Json *at = color->first; at; at = at->next) c[n++] = (uint8_t)fmin(fmax(json_number(at), 0), 255);
    return c[3] ? (VivaColor){c[0], c[1], c[2], c[3], VIVA_COLOR_LITERAL} : (VivaColor){.token = token};
}

static bool tell(Session *s, const char *key, const Json *value) {
    JsonText patch = {0};
    json_put(&patch, "{");
    json_put_string(&patch, key, strlen(key));
    json_put(&patch, ":");
    json_put_value(&patch, value);
    json_put(&patch, "}");
    bool good = !patch.failed && patch.len <= LITHE_TERM_MAX_TEXT && s->update(s->owner, (const uint8_t *)patch.data, (uint32_t)patch.len) == LITHE_TERM_OK;
    free(patch.data);
    return good;
}

static void replace(Json *at, Json value) {
    value.name = at->name;
    value.next = at->next;
    *at = value;
}

// Tells the desktop, and shows the new value until its answer arrives.
static void change(Session *s, const char *key, Json value) {
    Json *at = json_member(&s->config, &s->config.root, key);
    if (at && tell(s, key, &value)) replace(at, value);
}

static void change_member(Session *s, const char *key, const char *name, Json value) {
    Json *group = json_member(&s->config, &s->config.root, key);
    if (!group) return;
    Json old_group = *group;
    if (group->type != JSON_OBJECT) replace(group, (Json){.type = JSON_OBJECT});
    Json *at = json_member(&s->config, group, name);
    if (at && !json_same(at, &value)) {
        Json old = *at;
        replace(at, value);
        if (tell(s, key, group)) return; // the desktop takes the whole group
        *at = old;
    }
    if (old_group.type != JSON_OBJECT) *group = old_group;
}

static VivaStatus text(Session *s, VivaCtx ctx, const char *value, float size, float weight, VivaColor color, bool wide) {
    if (wide) {
        VivaLayoutArgs layout = {.size = sizeof layout, .mask = VIVA_LAYOUT_GROW | VIVA_LAYOUT_MIN_WIDTH, .grow = 1};
        TRY(viva_layout(s->call, ctx, &layout));
    }
    VivaStr span = str(value);
    VivaParagraphArgs args = {.size = sizeof args, .mask = VIVA_TEXT_FONT_SIZE | VIVA_TEXT_COLOR | VIVA_TEXT_WEIGHT,
        .text = &span, .font_size = size, .weight = weight, .color = color};
    return viva_paragraph(s->call, ctx, &args);
}

static VivaStatus name_text(Session *s, VivaCtx ctx, const char *value, bool wide) {
    return text(s, ctx, value, 12, 0, tint(s, "text", VIVA_COLOR_FOREGROUND), wide);
}

static VivaStatus tooltip(Session *s, VivaCtx ctx, const char *value) {
    return *value ? viva_tooltip(s->call, ctx, 0, value, (uint32_t)strlen(value)) : VIVA_OK;
}

// An (i) that explains itself on hover, and stays open after a click.
static VivaStatus help(Session *s, VivaCtx ctx, uint32_t key, const char *title, const char *value) {
    if (!*value) return VIVA_OK;
    TRY(tooltip(s, ctx, value));
    VivaLayoutArgs layout = {.size = sizeof layout, .width = 22, .height = 22, .mask = VIVA_LAYOUT_WIDTH | VIVA_LAYOUT_HEIGHT |
        VIVA_LAYOUT_PAD_LEFT | VIVA_LAYOUT_PAD_RIGHT | VIVA_LAYOUT_SHRINK};
    TRY(viva_layout(s->call, ctx, &layout));
    VivaStyleArgs style = {.size = sizeof style, .mask = VIVA_STYLE_FOREGROUND, .foreground = tint(s, "accent", VIVA_COLOR_ACCENT)};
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

static VivaStatus row(Session *s, VivaCtx ctx, uint32_t key, float height, float gap, VivaChildren children, void *user) {
    VivaLayoutArgs layout = {.size = sizeof layout, .mask = VIVA_LAYOUT_MIN_HEIGHT | VIVA_LAYOUT_ITEMS, .min_height = height, .items = VIVA_ALIGN_CENTER};
    TRY(viva_layout(s->call, ctx, &layout));
    return viva_row(s->call, ctx, key, 0, gap, children, user);
}

typedef struct { Session *s; uint32_t key; const char *title, *more; } Heading;

static VivaStatus VIVA_CALL heading(VivaCtx ctx, void *user) {
    const Heading *h = user;
    TRY(text(h->s, ctx, h->title, 12, 0.23f, tint(h->s, "muted", VIVA_COLOR_MUTED_FOREGROUND), false));
    return help(h->s, ctx, h->key, h->title, h->more);
}

static VivaStatus card(Session *s, VivaCtx ctx, uint32_t key, const char *title, const char *more, VivaChildren body) {
    Heading above = {s, key + 2, title, more};
    TRY(row(s, ctx, key, 22, 4, heading, &above));
    VivaLayoutArgs layout = {.size = sizeof layout, .pad_top = 7, .pad_bottom = 7, .pad_left = 14, .pad_right = 14, .items = VIVA_ALIGN_STRETCH,
        .mask = VIVA_LAYOUT_SHRINK | VIVA_LAYOUT_MIN_WIDTH | VIVA_LAYOUT_PAD_TOP | VIVA_LAYOUT_PAD_BOTTOM | VIVA_LAYOUT_PAD_LEFT |
            VIVA_LAYOUT_PAD_RIGHT | VIVA_LAYOUT_ITEMS};
    TRY(viva_layout(s->call, ctx, &layout));
    VivaStyleArgs style = {.size = sizeof style, .background = tint(s, "card", VIVA_COLOR_CARD), .border_color = tint(s, "line", VIVA_COLOR_BORDER),
        .border_width = 0.5f, .radius = 8,
        .mask = VIVA_STYLE_BACKGROUND | VIVA_STYLE_BORDER_COLOR | VIVA_STYLE_BORDER_WIDTH | VIVA_STYLE_RADIUS};
    TRY(viva_style(s->call, ctx, &style));
    return viva_column(s->call, ctx, key + 1, 0, 6, body, s);
}

// A list to choose from; `chosen` gets the place of a new choice and its words.
typedef struct {
    Session *s;
    const char *name, *more;
    const char *const *options;
    uint32_t count;
    int now;                        // -1 for none of them
    bool search, disabled;
    void (*chosen)(Session *s, uint32_t i, const char *option);
} Choice;

static VivaStatus choice(const Choice *c, VivaCtx ctx, uint32_t key, float width) {
    Session *s = c->s;
    VivaStr spans[MAX_OPTIONS], title = str(c->name);
    for (uint32_t i = 0; i < c->count; i++) spans[i] = str(c->options[i]);
    VivaLayoutArgs layout = {.size = sizeof layout, .mask = VIVA_LAYOUT_WIDTH, .width = width};
    TRY(viva_layout(s->call, ctx, &layout));
    int now = c->now < (int)c->count ? c->now : -1;
    VivaChoiceArgs args = {.size = sizeof args, .key = key, .flags = VIVA_CHOICE_SET_VALUE | (c->disabled ? VIVA_CHOICE_DISABLED : 0),
        .value = now, .label = &title, .options = spans, .count = c->count, .owner = s->owner, .generation = s->generation};
    VivaChoiceState state = {.size = sizeof state};
    TRY(c->search ? viva_combobox(s->call, ctx, &args, &state) : viva_select(s->call, ctx, &args, &state));
    if (state.flags & VIVA_CHOICE_CHANGED && state.value >= 0 && (uint32_t)state.value < c->count && state.value != now)
        c->chosen(s, (uint32_t)state.value, c->options[state.value]);
    return VIVA_OK;
}

static VivaStatus VIVA_CALL choice_children(VivaCtx ctx, void *user) {
    const Choice *c = user;
    TRY(name_text(c->s, ctx, c->name, !c->more || !*c->more));
    if (c->more && *c->more) {
        TRY(help(c->s, ctx, 1, c->name, c->more));
        TRY(viva_spacer(c->s->call, ctx));
    }
    return choice(c, ctx, 2, 200);
}

static VivaStatus choice_row(VivaCtx ctx, uint32_t key, Choice c) { return row(c.s, ctx, key, 28, 4, choice_children, &c); }

typedef struct { Session *s; const char *name, *more, *group, *member; bool inverted; } Switch;

static VivaStatus VIVA_CALL switch_children(VivaCtx ctx, void *user) {
    const Switch *w = user;
    Session *s = w->s;
    VivaStr title = str(w->name);
    VivaChoiceArgs args = {.size = sizeof args, .key = 1, .flags = VIVA_CHOICE_SET_VALUE, .value = (number(s, w->group, w->member) != 0) != w->inverted,
        .label = &title, .owner = s->owner, .generation = s->generation};
    VivaChoiceState state = {.size = sizeof state};
    TRY(viva_switch(s->call, ctx, &args, &state));
    if (state.flags & VIVA_CHOICE_CHANGED) change_member(s, w->group, w->member, bool_value(((state.flags & VIVA_CHOICE_CHECKED) != 0) != w->inverted));
    return help(s, ctx, 2, w->name, w->more);
}

// The switch reacts beyond its visible track.
static VivaStatus switch_row(VivaCtx ctx, uint32_t key, Switch w) { return row(w.s, ctx, key, 36, 6, switch_children, &w); }

static VivaStatus button(Session *s, VivaCtx ctx, uint32_t key, const char *name, const char *tip, bool *clicked) {
    uint32_t hit = 0;
    TRY(tooltip(s, ctx, tip));
    TRY(viva_button_variant(s->call, ctx, key, VIVA_BUTTON_GHOST, name, (uint32_t)strlen(name), &hit));
    *clicked = hit != 0;
    return VIVA_OK;
}

static void set_family(Session *s, uint32_t i, const char *option) {
    (void)option; // the words may differ from the name
    const Json *family = list(s, "fontFamilies");
    while (family && i--) family = family->next;
    if (family) change_member(s, "font", "family", text_value(json_string(family)));
}

static VivaStatus VIVA_CALL family_children(VivaCtx ctx, void *user) {
    Session *s = user;
    const char *names[MAX_OPTIONS], *family = json_string(json_get(part(s, "font"), "family")), *missing = word(s, "fontMissingLabel");
    Choice c = {.s = s, .name = label(s, "fontFamily"), .options = names, .now = -1, .search = true, .chosen = set_family,
        .disabled = !json_number(part(s, "fontsLoaded"))};
    for (const Json *at = list(s, "fontFamilies"); at && c.count < MAX_OPTIONS; at = at->next) {
        const char *name = json_string(at);
        bool now = at->type == JSON_STRING && !strcmp(name, family);
        if (now && c.now < 0) c.now = (int)c.count;
        names[c.count] = !c.count ? word(s, "fontAutoLabel") : now && *missing ? missing : name;
        c.count++;
    }
    double page = json_number(part(s, "fontPage")), pages = json_number(part(s, "fontPages"));
    bool back = false, on = false;
    TRY(name_text(s, ctx, c.name, true));
    if (!c.disabled && page > 0) TRY(button(s, ctx, 1, "‹", label(s, "fontPrevious"), &back));
    TRY(choice(&c, ctx, 2, 300));
    if (!c.disabled && page + 1 < pages) TRY(button(s, ctx, 3, "›", label(s, "fontNext"), &on));
    Json next = number_value(page + on - back); // the desktop answers with the page
    if (on != back) tell(s, "fontPage", &next);
    return VIVA_OK;
}

static void set_size(Session *s, uint32_t i, const char *option) {
    (void)i;
    change_member(s, "font", "size", number_value(whole(option)));
}

static void set_weight(Session *s, uint32_t i, const char *option) {
    (void)i;
    change_member(s, "font", "weight", number_value(whole(option)));
}

static void set_spacing(Session *s, uint32_t i, const char *option) {
    (void)option;
    change_member(s, "font", "lineSpacing", number_value(i ? (MIN_SPACING - 1 + i) / 10.0 : 0));
}

static VivaStatus VIVA_CALL fonts(VivaCtx ctx, void *user) {
    Session *s = user;
    char digits[MAX_SIZE + 1][12];
    const char *options[MAX_SIZE + 1];
    TRY(row(s, ctx, 1, 28, 4, family_children, s));

    Choice size = {.s = s, .name = label(s, "fontSize"), .options = options, .now = (int)number(s, "font", "size") - MIN_SIZE, .chosen = set_size};
    for (int i = MIN_SIZE; i <= MAX_SIZE; i++) {
        snprintf(digits[size.count], sizeof digits[0], "%d", i);
        options[size.count] = digits[size.count];
        size.count++;
    }
    TRY(choice_row(ctx, 2, size));

    int now = (int)number(s, "font", "weight");
    Choice weight = {.s = s, .name = label(s, "fontWeight"), .more = label(s, "fontWeightHelp"), .options = options, .now = -1, .chosen = set_weight};
    for (int i = 100; i <= 900; i += 100) {
        for (int each = now > i - 100 && now < i ? now : i;; each = i) { // one set elsewhere, between two steps
            if (each == now) weight.now = (int)weight.count;
            snprintf(digits[weight.count], sizeof digits[0], "%d", each);
            options[weight.count] = digits[weight.count];
            weight.count++;
            if (each == i) break;
        }
    }
    TRY(choice_row(ctx, 3, weight));

    double lines = number(s, "font", "lineSpacing");
    Choice spacing = {.s = s, .name = label(s, "fontSpacing"), .options = options, .chosen = set_spacing, .count = 1,
        .now = lines > 0 ? (int)lround(lines * 10) - (MIN_SPACING - 1) : 0};
    options[0] = word(s, "fontSpacingAutoLabel");
    for (int i = MIN_SPACING; i <= MAX_SPACING; i++) {
        snprintf(digits[spacing.count], sizeof digits[0], "%d.%d", i / 10, i % 10);
        options[spacing.count] = digits[spacing.count];
        spacing.count++;
    }
    TRY(choice_row(ctx, 4, spacing));
    return switch_row(ctx, 5, (Switch){s, label(s, "fontLigatures"), label(s, "fontLigaturesHelp"), "font", "ligatures", false});
}

static const char *const shapes[] = {"", "bar", "underline"}, *const widths[] = {"thin", "", "thick"};

static void set_shape(Session *s, uint32_t i, const char *option) {
    (void)option;
    change_member(s, "cursor", "shape", text_value(shapes[i]));
}

static void set_width(Session *s, uint32_t i, const char *option) {
    (void)option;
    change_member(s, "cursor", "thickness", text_value(widths[i]));
}

static int place(const char *const three[], const char *value, int otherwise) {
    for (int i = 0; i < 3; i++) if (!strcmp(three[i], value)) return i;
    return otherwise;
}

static VivaStatus VIVA_CALL cursor(VivaCtx ctx, void *user) {
    Session *s = user;
    const char *shape[] = {label(s, "cursorShapeBlock"), label(s, "cursorShapeBar"), label(s, "cursorShapeUnderline")};
    const char *width[] = {label(s, "cursorThin"), label(s, "cursorNormal"), label(s, "cursorThick")};
    const Json *now = part(s, "cursor");
    TRY(choice_row(ctx, 1, (Choice){.s = s, .name = label(s, "cursorShape"), .options = shape, .count = 3, .chosen = set_shape,
        .now = place(shapes, json_string(json_get(now, "shape")), 0)}));
    return choice_row(ctx, 2, (Choice){.s = s, .name = label(s, "cursorThickness"), .options = width, .count = 3, .chosen = set_width,
        .now = place(widths, json_string(json_get(now, "thickness")), 1)});
}

static void set_lines(Session *s, double lines) {
    double low = number(s, "scrollback", "min"), high = number(s, "scrollback", "max");
    Json value = number_value(trunc(fmin(fmax(lines, low), high > low ? high : 1000000)));
    s->lines_editing = false;
    s->lines_sync = true;
    if (value.number == number(s, "scrollback", "value") || !tell(s, "scrollback", &value)) return; // the number alone goes out
    Json *group = json_member(&s->config, &s->config.root, "scrollback");
    if (group && group->type != JSON_OBJECT) replace(group, (Json){.type = JSON_OBJECT});
    Json *at = group ? json_member(&s->config, group, "value") : NULL;
    if (at) replace(at, value);
}

static VivaStatus VIVA_CALL lines_children(VivaCtx ctx, void *user) {
    Session *s = user;
    double value = number(s, "scrollback", "value"), step = fmax(number(s, "scrollback", "step"), 1);
    const char *name = label(s, "scrollbackLines");
    bool clicked = false;
    TRY(name_text(s, ctx, name, true));
    TRY(button(s, ctx, 1, "−", label(s, "scrollbackLess"), &clicked));
    if (clicked) set_lines(s, value - step);
    VivaLayoutArgs layout = {.size = sizeof layout, .mask = VIVA_LAYOUT_WIDTH, .width = 90};
    TRY(viva_layout(s->call, ctx, &layout));
    char number_now[32];
    snprintf(number_now, sizeof number_now, "%.0f", fmin(fmax(number(s, "scrollback", "value"), -1e15), 1e15));
    VivaStr title = str(name), shown = str(number_now);
    VivaTextInputArgs input = {.size = sizeof input, .key = 2, .label = &title, .value = s->lines_sync ? &shown : NULL,
        .owner = s->owner, .generation = s->generation};
    VivaInputState state = {.size = sizeof state};
    TRY(viva_text_field(s->call, ctx, &input, &state));
    s->lines_sync = false;
    if (state.flags & VIVA_INPUT_CHANGED) s->lines_editing = true;
    // Typed numbers count once they are complete: on Return, or when the field is left.
    if (state.flags & VIVA_INPUT_SUBMITTED || (s->lines_editing && !(state.flags & VIVA_INPUT_FOCUSED))) {
        char digits[8] = {0};
        size_t len = state.value.len;
        bool good = len && len < sizeof digits;
        if (good) memcpy(digits, state.value.data, len);
        set_lines(s, good && strspn(digits, "0123456789") == len ? whole(digits) : value);
    }
    TRY(button(s, ctx, 3, "+", label(s, "scrollbackMore"), &clicked));
    if (clicked) set_lines(s, value + step);
    TRY(button(s, ctx, 4, label(s, "scrollbackDefault"), "", &clicked));
    if (clicked) set_lines(s, number(s, "scrollback", "default"));
    return VIVA_OK;
}

static VivaStatus VIVA_CALL scrollback(VivaCtx ctx, void *user) { return row(user, ctx, 1, 28, 6, lines_children, user); }

// The programs to choose from: the automatic one, those found, and the current one if it is gone.
static uint32_t shells(const Session *s, const char **paths, const char **names, int *now) {
    const char *set = word(s, "shell"), *missing = word(s, "shellMissingLabel");
    uint32_t n = 1;
    paths[0] = "";
    names[0] = word(s, "shellAutoLabel");
    for (const Json *at = list(s, "shells"); at && n < MAX_OPTIONS - 1; at = at->next) {
        if (at->type != JSON_OBJECT) continue;
        paths[n] = json_string(json_get(at, "path"));
        names[n] = json_string(json_get(at, "label"));
        if (!*names[n]) names[n] = paths[n];
        n++;
    }
    for (*now = 0; *now < (int)n && strcmp(paths[*now], set); ++*now) {}
    if (*now < (int)n) return n;
    paths[n] = set;
    names[n] = *missing ? missing : set;
    return n + 1;
}

static void set_shell(Session *s, uint32_t i, const char *option) {
    (void)option;
    const char *paths[MAX_OPTIONS], *names[MAX_OPTIONS];
    int now;
    if (i < shells(s, paths, names, &now)) change(s, "shell", text_value(paths[i]));
}

static VivaStatus VIVA_CALL shell(VivaCtx ctx, void *user) {
    Session *s = user;
    const char *paths[MAX_OPTIONS], *names[MAX_OPTIONS];
    Choice c = {.s = s, .name = label(s, "defaultShellLabel"), .options = names, .chosen = set_shell, .disabled = !json_number(part(s, "shellsLoaded"))};
    c.count = shells(s, paths, names, &c.now);
    return choice_row(ctx, 1, c);
}

static VivaStatus VIVA_CALL behavior(VivaCtx ctx, void *user) {
    Session *s = user;
    TRY(switch_row(ctx, 2, (Switch){s, label(s, "shellIntegration"), label(s, "shellIntegrationHelp"), "behavior", "disableShellIntegration", true}));
    if (json_number(part(s, "optionAsMetaOffered")))
        TRY(switch_row(ctx, 1, (Switch){s, label(s, "optionAsMeta"), label(s, "optionAsMetaHelp"), "behavior", "optionAsMeta", false}));
    if (json_number(part(s, "ctrlVOffered")))
        TRY(switch_row(ctx, 3, (Switch){s, label(s, "ctrlVPaste"), label(s, "ctrlVPasteHelp"), "behavior", "ctrlVSendsToProgram", true}));
    return VIVA_OK;
}

static VivaStatus VIVA_CALL title(VivaCtx ctx, void *user) {
    Session *s = user;
    TRY(text(s, ctx, word(s, "title"), 18, 0.23f, tint(s, "text", VIVA_COLOR_FOREGROUND), false));
    return text(s, ctx, word(s, "badge"), 12, 0, tint(s, "muted", VIVA_COLOR_MUTED_FOREGROUND), false);
}

static VivaStatus VIVA_CALL page(VivaCtx ctx, void *user) {
    Session *s = user;
    TRY(row(s, ctx, 1, 24, 8, title, s));
    if (list(s, "fontFamilies")) TRY(card(s, ctx, 10, label(s, "fontTitle"), label(s, "fontHelp"), fonts));
    TRY(card(s, ctx, 20, label(s, "cursorTitle"), label(s, "cursorHelp"), cursor));
    TRY(card(s, ctx, 30, label(s, "scrollbackTitle"), label(s, "scrollbackHelp"), scrollback));
    TRY(card(s, ctx, 40, label(s, "defaultShellTitle"), label(s, "defaultShellHelp"), shell));
    return card(s, ctx, 50, label(s, "behaviorTitle"), "", behavior);
}

VivaStatus settings_draw(Session *s, VivaCtx ctx) {
    if (s->config.root.type != JSON_OBJECT) return VIVA_OK;
    VivaLayoutArgs layout = {.size = sizeof layout, .pad_top = 16, .pad_bottom = 20, .pad_left = 20, .pad_right = 20, .items = VIVA_ALIGN_STRETCH,
        .shrink = 1, .mask = VIVA_LAYOUT_PAD_TOP | VIVA_LAYOUT_PAD_BOTTOM | VIVA_LAYOUT_PAD_LEFT | VIVA_LAYOUT_PAD_RIGHT |
            VIVA_LAYOUT_ITEMS | VIVA_LAYOUT_SHRINK | VIVA_LAYOUT_MIN_HEIGHT};
    TRY(viva_layout(s->call, ctx, &layout));
    VivaScrollArgs scroll = {.size = sizeof scroll, .key = 1, .flags = VIVA_SCROLL_FLAG_SCROLLBARS, .direction = VIVA_SCROLL_DIRECTION_VERTICAL,
        .grow = 1, .gap = 8, .children = page, .user = s};
    VivaScrollState state = {.size = sizeof state};
    return viva_scroll(s->call, ctx, &scroll, &state);
}

int32_t settings_configure(Session *s, const uint8_t *json, uint32_t len) {
    JsonDoc next;
    if (!json_open(&next, json, len)) return LITHE_TERM_INVALID;
    if (next.root.type != JSON_OBJECT) {
        json_close(&next);
        return LITHE_TERM_INVALID;
    }
    double before = s->config.root.type == JSON_OBJECT ? number(s, "scrollback", "value") : -1;
    json_close(&s->config);
    s->config = next;
    if (!s->lines_editing || number(s, "scrollback", "value") != before) {
        s->lines_editing = false;
        s->lines_sync = true;
    }
    return LITHE_TERM_OK;
}

void settings_close(Session *s) { json_close(&s->config); }
