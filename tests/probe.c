// Loads the finished library as the desktop does, with a scripted stream and a canvas that only counts.
#ifdef _WIN32
#include <windows.h>
#define dlopen(path, how) ((void *)LoadLibraryA(path))
#define dlsym(lib, name) ((void *)GetProcAddress((HMODULE)(lib), name))
#define dlerror() "it does not load"
#else
#include <dlfcn.h>
#endif
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lithe_native_terminal.h"
#include "viva.h"

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "probe:%d: %s\n", __LINE__, #expr); exit(1); } } while (0)
#ifdef __APPLE__
#define PRIMARY VIVA_MODIFIER_META
#else
#define PRIMARY VIVA_MODIFIER_CONTROL
#endif
#define SEND(text) (memcpy(incoming, text, incoming_len = sizeof(text) - 1), pump_all())

typedef int32_t (*Bind)(void *, const LitheTerminalHostV1 *, uint32_t, LitheTerminalPluginV1 *);
typedef int32_t (*BindSettings)(void *, const LitheTerminalSettingsHostV1 *, uint32_t, LitheTerminalSettingsPluginV1 *);

static VivaDrawArgs layers[2048];
static VivaControlArgs control;
static uint32_t layer_count, ops, rects, grids, paragraphs, resizes, wakes, frames;
static uint32_t images, clips, painted; // pictures in the desktop, open clips, pictures painted
static char incoming[1 << 20], outgoing[1 << 20], events[4096], shown[1 << 20];
static size_t incoming_len, outgoing_len, shown_len;
static int32_t write_result = LITHE_TERM_OK;
static uint32_t write_limit = UINT32_MAX;
static LitheTerminalPluginV1 term;
static const VivaPlugin *plugin;
static void *instance;

// The Settings page: every control answers, and acts when `act` has come round to it.
static uint32_t act, controls, patches;
static bool acts(void) { return ++controls == act; }
static int32_t update(uint64_t id, const uint8_t *patch, uint32_t len) {
    CHECK(id == 43 && len > 2 && patch[0] == '{' && patch[len - 1] == '}');
    patches++;
    return patches % 5 ? LITHE_TERM_OK : LITHE_TERM_INVALID;
}
static VivaStatus settings_op(uint32_t op, const void *args, void *out) {
    switch (op) {
    case VIVA_OP_ROW: return ((const VivaBoxArgs *)args)->children(1, ((const VivaBoxArgs *)args)->user);
    case VIVA_OP_SCROLL: return ((const VivaScrollArgs *)args)->children(1, ((const VivaScrollArgs *)args)->user);
    case VIVA_OP_BUTTON_VARIANT: *(uint32_t *)out = acts(); break;
    case VIVA_OP_POPOVER: *(uint32_t *)out = VIVA_OVERLAY_OPEN; break;
    case VIVA_OP_SELECT: case VIVA_OP_COMBOBOX: case VIVA_OP_SWITCH: {
        const VivaChoiceArgs *c = args;
        VivaChoiceState *state = out;
        CHECK(c->owner == 43 && c->generation == 9 && c->label && c->count <= 256 && c->value < (int32_t)(c->count ? c->count : 2));
        for (uint32_t i = 0; i < c->count; i++) CHECK(c->options[i].data);
        if (acts()) *state = (VivaChoiceState){.size = sizeof *state, .value = c->count ? (int32_t)c->count - 1 : 0,
            .flags = VIVA_CHOICE_CHANGED | (c->count || c->value ? 0 : VIVA_CHOICE_CHECKED)};
        break;
    }
    case VIVA_OP_TEXT_FIELD: {
        static const char *typed[] = {"12000", "", "99999999999999999999", "-5", "1"};
        VivaInputState *state = out;
        if (acts()) *state = (VivaInputState){.size = sizeof *state, .flags = VIVA_INPUT_CHANGED | VIVA_INPUT_SUBMITTED,
            .value = {typed[patches % 5], (uint32_t)strlen(typed[patches % 5]), 0}};
        break;
    }
    case VIVA_OP_STYLE: case VIVA_OP_TOOLTIP: case VIVA_OP_SPACER: break;
    default: fprintf(stderr, "unexpected operation %u\n", op); return VIVA_ERR_INVALID_ARG;
    }
    return VIVA_OK;
}

static VivaStatus VIVA_CALL dispatch(VivaCtx ctx, uint32_t op, const void *args, void *out) {
    (void)ctx;
    ops++;
    switch (op) {
    case VIVA_OP_DRAW: layers[layer_count++] = *(const VivaDrawArgs *)args; break;
    case VIVA_OP_CONTROL: control = *(const VivaControlArgs *)args; *(uint32_t *)out = 0; break;
    case VIVA_OP_COLUMN: return ((const VivaBoxArgs *)args)->children(1, ((const VivaBoxArgs *)args)->user);
    case VIVA_OP_MONO_CELL_SIZE: ((VivaMonoCellSize *)out)->width = 10; ((VivaMonoCellSize *)out)->height = 18; break;
    case VIVA_OP_PAINT_GRID: {
        const VivaPaintGridArgs *g = args;
        uint32_t bytes = 0;
        CHECK(g->line_count && g->line_count <= 500);
        for (uint32_t i = 0; i < g->line_count; i++) {
            uint32_t sum = 0, column = 0;
            for (uint32_t k = 0; k < i; k++) CHECK(g->lines[k].item != g->lines[i].item);
            for (uint32_t r = 0; r < g->lines[i].run_count; r++) {
                CHECK(g->lines[i].runs[r].column >= column && g->lines[i].runs[r].bytes && g->lines[i].runs[r].cells);
                column = g->lines[i].runs[r].column + g->lines[i].runs[r].cells;
                sum += g->lines[i].runs[r].bytes;
            }
            CHECK(sum == g->lines[i].text.len && g->lines[i].item);
            memcpy(shown + shown_len, g->lines[i].text.data, sum);
            shown_len += sum;
            shown[shown_len++] = '\n';
            bytes += sum;
        }
        shown[shown_len] = 0;
        CHECK(bytes <= 64 << 10);
        grids++;
        break;
    }
    case VIVA_OP_PAINT_RECT: rects++; break;
    case VIVA_OP_IMAGE_REGISTER: {
        const VivaStr *data = ((const VivaImageRegisterArgs *)args)->data;
        CHECK(data->len > 57 && data->len <= 16 << 20 && !memcmp(data->data, "\x89PNG", 4) && images < 256);
        static uint64_t next;
        *(uint64_t *)out = ++next;
        images++;
        break;
    }
    case VIVA_OP_IMAGE_RELEASE: CHECK(images--); break;
    case VIVA_OP_PAINT_CLIP: CHECK(!clips++ && ((const VivaPaintClipArgs *)args)->width > 0 && ((const VivaPaintClipArgs *)args)->height > 0); break;
    case VIVA_OP_PAINT_UNCLIP: CHECK(clips--); break;
    case VIVA_OP_PAINT_IMAGE: CHECK(clips == 1 && ((const VivaPaintImageArgs *)args)->handle); painted++; break;
    case VIVA_OP_REQUEST_FRAME_IN: frames++; break;
    case VIVA_OP_PARAGRAPH: paragraphs++; break;
    case VIVA_OP_SLOT: case VIVA_OP_LAYOUT: break;
    default: return settings_op(op, args, out);
    }
    return VIVA_OK;
}

static int32_t wake(uint64_t id) { CHECK(id == 42); wakes++; return LITHE_TERM_OK; }
static int32_t emit(uint64_t id, const uint8_t *data, uint32_t len) {
    CHECK(id == 42);
    strncat(events, (const char *)data, len);
    return LITHE_TERM_OK;
}
static int32_t pull(uint64_t id, uint8_t *data, uint32_t cap, uint32_t *n) {
    CHECK(id == 42);
    *n = incoming_len < cap ? (uint32_t)incoming_len : cap;
    if (!*n) return LITHE_TERM_LATER;
    memcpy(data, incoming, *n);
    memmove(incoming, incoming + *n, incoming_len -= *n);
    return LITHE_TERM_OK;
}
static int32_t push(uint64_t id, const uint8_t *data, uint32_t len, uint32_t *n) {
    CHECK(id == 42);
    *n = 0;
    if (write_result != LITHE_TERM_OK) return write_result;
    *n = len < write_limit ? len : write_limit;
    memcpy(outgoing + outgoing_len, data, *n);
    outgoing[outgoing_len += *n] = 0;
    return LITHE_TERM_OK;
}
static int32_t resize(uint64_t id, uint32_t cols, uint32_t rows, uint32_t w, uint32_t h) {
    CHECK(id == 42 && w == cols * 10 && h == rows * 22);
    resizes++;
    return LITHE_TERM_OK;
}

static void pump_all(void) {
    do CHECK(term.pump(instance, LITHE_TERM_READABLE | LITHE_TERM_TICK, 100000) == LITHE_TERM_OK); while (incoming_len);
    CHECK(term.pump(instance, LITHE_TERM_READABLE, 100000) == LITHE_TERM_OK);
}
static void render(void) {
    VivaPaintInfo info = {.size = sizeof info, .width = 828, .height = 544, .opacity = 1, .now_ns = 1234, .flags = VIVA_PAINT_FLAG_HAS_CLOCK};
    layer_count = rects = grids = frames = painted = 0;
    shown_len = 0;
    shown[0] = 0;
    CHECK(plugin->draw(1, instance) == VIVA_OK && layer_count);
    for (uint32_t i = 0; i < layer_count; i++) {
        ops = 0;
        CHECK(layers[i].on_paint(1, 42, 7, &info, layers[i].user) == VIVA_OK);
        CHECK(ops <= 16384);
    }
}
static void expect(const char *want) {
    if (strcmp(outgoing, want)) {
        fprintf(stderr, "sent:");
        for (size_t i = 0; i < outgoing_len; i++) fprintf(stderr, " %02x", (unsigned char)outgoing[i]);
        fprintf(stderr, ", want %s\n", want);
        exit(1);
    }
    outgoing[outgoing_len = 0] = 0;
}
static int32_t text(uint32_t kind, const char *value, uint32_t command, VivaTextState *state) {
    VivaTextEvent e = {.size = sizeof e, .kind = kind, .command = command, .text = {value, (uint32_t)strlen(value), 0}};
    *state = (VivaTextState){.size = sizeof *state};
    return control.on_text(42, 7, &e, state, control.text_user);
}
static int32_t key(uint32_t code, uint32_t mods, const char *value) {
    VivaKeyEvent e = {.size = sizeof e, .key = code, .modifiers = mods, .text = {value, (uint32_t)strlen(value), 0}};
    e.typed = e.text;
    return control.on_key(42, 7, &e, control.key_user);
}
static int32_t plain(uint32_t flags, uint32_t mods, const char *base, const char *typed) { // a key that types
    VivaKeyEvent e = {.size = sizeof e, .modifiers = mods, .flags = flags, .text = {base, (uint32_t)strlen(base), 0},
        .typed = {typed, (uint32_t)strlen(typed), 0}};
    return control.on_key(42, 7, &e, control.key_user);
}
static int32_t pointer(uint32_t kind, uint32_t mods, uint32_t clicks, int col, int row) {
    VivaPointerEvent e = {.size = sizeof e, .kind = kind, .button = kind == VIVA_POINTER_MOVE ? 0 : 1, .modifiers = mods, .click_count = clicks,
        .flags = VIVA_POINTER_CAPTURED | VIVA_POINTER_ON_SURFACE, .x = 100 + 14 + col * 10 + 5, .y = 50 + 8 + row * 22 + 11};
    return control.on_pointer(42, 7, &e, control.pointer_user);
}
static int32_t wheel(uint32_t mods, float dy) {
    VivaScrollEvent e = {.size = sizeof e, .modifiers = mods, .flags = VIVA_SCROLL_PRECISE, .x = 119, .y = 69, .delta_y = dy};
    return control.on_scroll(42, 7, &e, control.scroll_user);
}
static const char *copied(void) {
    static uint8_t data[4096];
    uint32_t n = 0;
    CHECK(term.extras->copy(instance, data, sizeof data - 1, &n) == LITHE_TERM_OK && n < sizeof data);
    data[n] = 0;
    return (const char *)data;
}

int main(int argc, char **argv) {
    CHECK(argc == 2);
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) fprintf(stderr, "%s\n", dlerror());
    CHECK(lib);
    VivaPluginOpen open_plugin = (VivaPluginOpen)dlsym(lib, "viva_plugin_open");
    Bind bind = (Bind)dlsym(lib, "lithe_native_terminal_bind_v1");
    BindSettings bind_settings = (BindSettings)dlsym(lib, "lithe_native_terminal_settings_bind_v1");
    CHECK(open_plugin && bind && bind_settings && !dlsym(lib, "lithe_native_bind_v2"));

    CHECK(open_plugin(dispatch, VIVA_HOST_ABI(1, 1, 1, 0), 42, 7, &plugin, &instance) == VIVA_ERR_INCOMPATIBLE && !instance);
    CHECK(open_plugin(dispatch, VIVA_HOST_ABI(1, 1, 2, 0), 42, 7, &plugin, &instance) == VIVA_OK && instance);
    CHECK(plugin == dlsym(lib, "lithe_native_terminal_viva_v1_2d2aecb2bae0d71a8657feda4a51298832290fc41cacc7e893e793ed0fddfd13"));
#define ID "io.github.xiaoyumuxi.terminal-ghostty.ghostty"
    const uint8_t selection[] = "{\"provider\":\"" ID "\",\"variant\":\"canvas\",\"session\":\"stream\",\"surface\":\"canvas\"}";
    const uint32_t features = LITHE_TERM_INTERACTIVE | LITHE_TERM_HIDDEN_START | LITHE_TERM_CLEAR | LITHE_TERM_RETAINED_TEXT | LITHE_TERM_COPY;
    LitheTerminalStreamV1 stream = {sizeof stream, 1, pull, push, resize};
    LitheTerminalHostV1 host = {.size = sizeof host, .abi = 1, .binding = 42, .selection = selection, .selection_len = sizeof selection - 1,
        .stream = &stream, .wake = wake, .emit = emit, .allowed = features, .required = features | LITHE_TERM_FIND};
    CHECK(bind(instance, &host, sizeof term, &term) == LITHE_TERM_UNSUPPORTED);
    host.required = features;
    CHECK(bind(instance, &host, sizeof term - 1, &term) == LITHE_TERM_INVALID);
    CHECK(bind(instance, &host, sizeof term, &term) == LITHE_TERM_OK && term.features == (features | LITHE_TERM_STREAM));
    const LitheTerminalExtrasV1 *x = term.extras;
    CHECK(x->snapshot && x->prefill && x->clear && x->copy && !x->find);

    // Before the start: history, look and size, and no byte to the program.
    CHECK(x->prefill(instance, (const uint8_t *)"\x1b[c", 3) == LITHE_TERM_INVALID);
    CHECK(x->prefill(instance, (const uint8_t *)"\xc2\x9b" "c", 3) == LITHE_TERM_INVALID);
    CHECK(x->prefill(instance, (const uint8_t *)"saved\nlast", 10) == LITHE_TERM_OK);
    const char look[] = "{\"colors\":{\"background\":\"#ffffff\",\"foreground\":\"#1f2328\",\"cursor\":\"#0969da\"},"
        "\"font\":{\"face\":3,\"size\":15,\"cellWidth\":10,\"cellHeight\":22},\"behavior\":{\"optionAsMeta\":true},\"scrollback\":1000}";
    CHECK(term.configure(instance, (const uint8_t *)"[", 1) == LITHE_TERM_INVALID);
    CHECK(term.configure(instance, (const uint8_t *)look, sizeof look - 1) == LITHE_TERM_OK && !resizes);
    CHECK(term.pump(instance, LITHE_TERM_READABLE, 1000) == LITHE_TERM_GONE);
    LitheViewportV1 view = {sizeof view, 828, 544, 1, 1, 828, 544, 1, 1, 100, 50}; // 80 x 24 cells
    CHECK(term.viewport(instance, &view) == LITHE_TERM_OK && resizes == 1);
    CHECK(term.start(instance, (const uint8_t *)"{}", 2) == LITHE_TERM_OK);
    CHECK(!strcmp(events, "{\"event\":\"ready\",\"program\":\"ghostty\",\"programVersion\":\"1.1.0\"}"));
    expect("");
    render();
    CHECK(layer_count == 1 && grids == 1 && !strncmp(shown, "saved\nlast\n", 11));
    CHECK(frames == 1); // the blink

    // Replies, modes and keys.
    SEND("\x1b[6n");
    expect("\x1b[3;1R");
    SEND("\x1b[>q");
    expect("\x1bP>|ghostty 1.1.0\x1b\\");
    SEND("\x1b[18t");
    expect("\x1b[8;24;80t");
    VivaTextState state;
    CHECK(text(VIVA_TEXT_EVENT_INSERT, "你好", 0, &state) == VIVA_OK);
    expect("你好");
    CHECK(!key(0, 0, "a") && !key(0, VIVA_MODIFIER_META, "c"));
    CHECK(key(0, VIVA_MODIFIER_CONTROL, "c"));
    expect("\x03");
    CHECK(key(0, VIVA_MODIFIER_ALT, "b"));
    expect("\x1b" "b");
    CHECK(key(VIVA_KEYCODE_LEFT, VIVA_MODIFIER_META, "") == (PRIMARY == VIVA_MODIFIER_META));
    expect(PRIMARY == VIVA_MODIFIER_META ? "\x01" : "");
    CHECK(key(VIVA_KEYCODE_UP, 0, ""));
    expect("\x1b[A");
    SEND("\x1b[?1h");
    CHECK(key(VIVA_KEYCODE_UP, 0, ""));
    expect("\x1bOA");
    CHECK(key(VIVA_KEYCODE_RIGHT, VIVA_MODIFIER_ALT, "") && key(VIVA_KEYCODE_TAB, VIVA_MODIFIER_SHIFT, "") && key(VIVA_KEYCODE_ESCAPE, 0, ""));
    expect("\x1b[1;3C\x1b[Z\x1b");
    CHECK(text(VIVA_TEXT_EVENT_COMMAND, "", VIVA_TEXT_COMMAND_INSERT_NEWLINE, &state) == VIVA_OK &&
          text(VIVA_TEXT_EVENT_COMMAND, "", VIVA_TEXT_COMMAND_DELETE_BACKWARD, &state) == VIVA_OK);
    expect("\r\x7f");
    CHECK(text(VIVA_TEXT_EVENT_PASTE, "a\nb", 0, &state) == VIVA_OK);
    expect("a\rb");
    SEND("\x1b[?2004h");
    CHECK(text(VIVA_TEXT_EVENT_PASTE, "a\nb", 0, &state) == VIVA_OK);
    expect("\x1b[200~a\nb\x1b[201~");
    SEND("\x1b[>1u"); // the kitty keyboard protocol
    CHECK(key(0, VIVA_MODIFIER_CONTROL, "c") && key(VIVA_KEYCODE_ENTER, VIVA_MODIFIER_SHIFT, ""));
    expect("\x1b[99;5u\x1b[13;2u");
    CHECK(!plain(0, 0, "a", "a"));
    SEND("\x1b[<u\x1b[>3u"); // with releases: the host then sends the whole keyboard as keys
    render();
    CHECK(control.text_flags & VIVA_CONTROL_TEXT_KEY_RELEASES);
    CHECK(plain(0, 0, "a", "a") && plain(VIVA_KEY_RELEASE, 0, "a", "") && plain(0, VIVA_MODIFIER_SHIFT, "a", "A") && plain(0, 0, "\xc3\xa9", "\xc3\xa9"));
    expect("a\x1b[97;1:3uA\xc3\xa9");
    CHECK(!key(VIVA_KEYCODE_SHIFT_LEFT, VIVA_MODIFIER_SHIFT, ""));
    CHECK(text(VIVA_TEXT_EVENT_INSERT, "\xe4\xbd\xa0", 0, &state) == VIVA_OK);
    expect("\xe4\xbd\xa0");
    SEND("\x1b[<u\x1b[>11u"); // and every key as a sequence
    render();
    CHECK(plain(0, 0, "a", "a") && plain(VIVA_KEY_REPEAT, 0, "a", "a") && plain(0, VIVA_MODIFIER_SHIFT, "a", "A") &&
          key(VIVA_KEYCODE_SHIFT_LEFT, VIVA_MODIFIER_SHIFT, ""));
    expect("\x1b[97u\x1b[97;1:2u\x1b[97;2u\x1b[57441;2u");
    SEND("\x1b[<u");
    CHECK(plain(0, 0, "a", "a")); // before the host heard of it, no key may get lost
    expect("a");
    render();
    CHECK(!(control.text_flags & VIVA_CONTROL_TEXT_KEY_RELEASES) && !plain(0, 0, "a", "a"));
    SEND("\x1b[?1004h");
    view.focused = 0;
    CHECK(term.viewport(instance, &view) == LITHE_TERM_OK);
    view.focused = 1;
    CHECK(term.viewport(instance, &view) == LITHE_TERM_OK);
    expect("\x1b[O\x1b[I");

    // An input method covers cells; the host asks where.
    LitheTerminalCaretV1 caret = {.size = sizeof caret, .abi = 1};
    CHECK(term.caret(instance, &caret) == LITHE_TERM_OK && caret.x == 14 && caret.y == 8 + 2 * 22 && caret.width == 10);
    CHECK(text(VIVA_TEXT_EVENT_SET_MARKED, "中文", 0, &state) == VIVA_OK && state.composition_end == 2 && state.value.len == 6);
    CHECK(term.caret(instance, &caret) == LITHE_TERM_OK && caret.width == 50);
    CHECK(text(VIVA_TEXT_EVENT_UNMARK, "", 0, &state) == VIVA_OK);

    // Selection and links.
    SEND("\x1b[2J\x1b[Halpha beta\r\nsee https://example.com/a. now\r\n\x1b]8;;https://osc.example/x\x1b\\link\x1b]8;;\x1b\\ \xe4\xb8\xad\xe6\x96\x87 src/main.go:12");
    pointer(VIVA_POINTER_DOWN, 0, 1, 1, 0);
    pointer(VIVA_POINTER_UP, 0, 1, 1, 0);
    CHECK(!*copied());
    pointer(VIVA_POINTER_DOWN, 0, 1, 6, 0);
    pointer(VIVA_POINTER_MOVE, 0, 0, 2, 1);
    pointer(VIVA_POINTER_UP, 0, 0, 2, 1);
    CHECK(!strcmp(copied(), "beta\nsee"));
    pointer(VIVA_POINTER_DOWN, VIVA_MODIFIER_SHIFT, 1, 9, 0);
    pointer(VIVA_POINTER_UP, VIVA_MODIFIER_SHIFT, 1, 9, 0);
    CHECK(!strcmp(copied(), "beta") || !strcmp(copied(), "a\nsee"));
    pointer(VIVA_POINTER_DOWN, 0, 2, 7, 0);
    pointer(VIVA_POINTER_UP, 0, 2, 7, 0);
    CHECK(!strcmp(copied(), "beta"));
    pointer(VIVA_POINTER_DOWN, 0, 3, 7, 0);
    pointer(VIVA_POINTER_UP, 0, 3, 7, 0);
    CHECK(!strcmp(copied(), "alpha beta"));
    pointer(VIVA_POINTER_DOWN, VIVA_MODIFIER_ALT, 1, 0, 0);
    pointer(VIVA_POINTER_MOVE, VIVA_MODIFIER_ALT, 0, 2, 1);
    pointer(VIVA_POINTER_UP, VIVA_MODIFIER_ALT, 0, 2, 1);
    CHECK(!strcmp(copied(), "alp\nsee"));
    render();
    events[0] = 0;
    pointer(VIVA_POINTER_MOVE, PRIMARY, 0, 6, 1);
    pointer(VIVA_POINTER_DOWN, PRIMARY, 1, 6, 1);
    CHECK(strstr(events, "openLink") && strstr(events, "example.com") && !strstr(events, "a.\""));
    events[0] = 0;
    pointer(VIVA_POINTER_DOWN, PRIMARY, 1, 1, 2);
    CHECK(strstr(events, "osc.example"));
    events[0] = 0;
    pointer(VIVA_POINTER_DOWN, PRIMARY, 1, 14, 2);
    CHECK(strstr(events, "openTextLink") && strstr(events, "main.go:12"));

    // Mouse reports, and Shift around them.
    SEND("\x1b[?1000h\x1b[?1006h");
    pointer(VIVA_POINTER_DOWN, 0, 1, 79, 23);
    pointer(VIVA_POINTER_UP, 0, 1, 79, 23);
    expect("\x1b[<0;80;24M\x1b[<0;80;24m");
    CHECK(wheel(0, -22));
    expect("\x1b[<64;1;1M");
    SEND("\x1b[?1000l\x1b[?1006l");
    // The whole screen of a pager scrolls with the arrows.
    SEND("\x1b[?1049h");
    CHECK(wheel(0, 44));
    expect("\x1bOB\x1bOB");
    SEND("\x1b[?1049l");
    CHECK(!wheel(PRIMARY, 22));

    // History, scrolled and with input returning to its end.
    for (int i = 0; i < 100; i++) SEND("line\r\n");
    SEND("end");
    render();
    CHECK(strstr(shown, "end"));
    CHECK(wheel(0, -220));
    render();
    CHECK(!strstr(shown, "end"));
    CHECK(text(VIVA_TEXT_EVENT_INSERT, "x", 0, &state) == VIVA_OK);
    render();
    CHECK(strstr(shown, "end"));
    expect("x");

    // Writes that stall keep their order.
    write_result = LITHE_TERM_LATER;
    CHECK(text(VIVA_TEXT_EVENT_INSERT, "one", 0, &state) == VIVA_OK && text(VIVA_TEXT_EVENT_INSERT, "two", 0, &state) == VIVA_OK);
    expect("");
    write_result = LITHE_TERM_OK;
    write_limit = 2;
    for (int i = 0; i < 4; i++) CHECK(term.pump(instance, LITHE_TERM_WRITABLE, 1000) == LITHE_TERM_OK);
    expect("onetwo");
    write_limit = UINT32_MAX;

    // A synchronized update shows as a whole.
    SEND("\x1b[2J\x1b[Hbefore");
    render();
    SEND("\x1b[?2026h\x1b[2J\x1b[Hafter");
    render();
    CHECK(strstr(shown, "before") && !strstr(shown, "after"));
    SEND("\x1b[?2026l");
    render();
    CHECK(strstr(shown, "after"));

    // More pictures than the desktop keeps, and more at once than one frame shows.
    SEND("\x1b" "c\x1b[H");
    for (int i = 1; i <= 400; i++) {
        incoming_len = (size_t)snprintf(incoming, 200, "\x1b[%d;%dH\x1b_Ga=T,f=24,s=1,v=1,i=%d,c=1,r=1,C=1,q=2;/wAA\x1b\\", i / 60 + 1, i % 60 + 1, i);
        pump_all();
        if (i % 7 == 0) render();
    }
    render();
    CHECK(painted > 200 && painted <= 240 && images <= 240);
    SEND("\x1b_Ga=d,d=A\x1b\\");
    render();
    CHECK(!painted);
    // Broken pictures in every format.
    srand(2);
    for (int i = 0; i < 4000; i++) {
        static const char *formats[] = {"24", "32", "100"}, *actions[] = {"T", "t", "f", "a", "p", "q", "d", "c"}, *data[] = {"", "AAAA", "/wAA/w==", "iVBORw0KGgo=", "!"};
        incoming_len = (size_t)snprintf(incoming, 400, "\x1b_Ga=%s,f=%s,s=%d,v=%d,i=%d,c=%d,r=%d,x=%d,y=%d,w=%d,h=%d,z=%d,U=%d,m=%d;%s\x1b\\", actions[rand() % 8],
            formats[rand() % 3], rand() % 3, rand() % 3, rand() % 9, rand() % 200, rand() % 200, rand() % 5, rand() % 5, rand() % 5, rand() % 5,
            rand() % 4 ? rand() % 3 - 1 : (int)0x80000000, rand() % 2, rand() % 9 == 0, data[rand() % 5]);
        pump_all();
        if (i % 16 == 0) render();
    }
    outgoing[outgoing_len = 0] = 0;
    SEND("\x1b" "c");

    // A program may not reach the clipboard, nor crash the parser.
    SEND("\x1b]52;c;?\x07\x1b]52;c;aGk=\x07");
    expect("");
    srand(1);
    for (int i = 0; i < 64; i++) {
        for (incoming_len = 0; incoming_len < 16384; incoming_len++) incoming[incoming_len] = (char)(rand() % 4 ? rand() : "\x1b[;0123456789m\r\n"[rand() % 15]);
        pump_all();
        render();
    }
    outgoing[outgoing_len = 0] = 0;

    // The most complex screen: 1000 x 500 cells, each with its own colors.
    SEND("\x1b" "c");
    view.width = view.width_px = 10028;
    view.height = view.height_px = 11016;
    CHECK(term.viewport(instance, &view) == LITHE_TERM_OK);
    for (int row = 0; row < 500; row++) {
        for (int col = 0; col < 1000; col++) {
            incoming_len = (size_t)snprintf(incoming + incoming_len, 64, "\x1b[3%d;4%dm%s", col % 7, (col + 1) % 7, col % 2 ? "x" : "\xc3\xa9") + incoming_len;
            if (incoming_len > 60000) pump_all();
        }
    }
    pump_all();
    render();
    CHECK(layer_count > 30 && rects > 499000);
    printf("%u layers at 1000 x 500\n", layer_count);

    uint8_t *data = calloc(1, LITHE_TERM_MAX_TEXT + 1);
    uint32_t n = 0;
    CHECK(x->snapshot(instance, data, 100, &n) == LITHE_TERM_OK && n <= 100 && (data[0] & 0xc0) != 0x80);
    CHECK(x->clear(instance) == LITHE_TERM_OK && x->snapshot(instance, data, LITHE_TERM_MAX_TEXT, &n) == LITHE_TERM_OK && n < 3);
    SEND("tail");
    CHECK(term.begin_close(instance, 0) == LITHE_TERM_OK && term.begin_close(instance, 0) == LITHE_TERM_GONE);
    CHECK(x->snapshot(instance, data, LITHE_TERM_MAX_TEXT, &n) == LITHE_TERM_OK && !strncmp((char *)data, "tail", 4));
    CHECK(text(VIVA_TEXT_EVENT_INSERT, "x", 0, &state) != VIVA_OK);
    CHECK(plugin->stop(instance) == VIVA_OK && plugin->destroy(instance) == VIVA_OK);
    free(data);

    CHECK(open_plugin(dispatch, VIVA_HOST_ABI(1, 1, 2, 0), 43, 9, &plugin, &instance) == VIVA_OK);
    LitheTerminalSettingsHostV1 sh = {.size = sizeof sh, .abi = 1, .binding = 43, .update = update};
    LitheTerminalSettingsPluginV1 settings = {0};
    CHECK(bind_settings(instance, &sh, sizeof settings, &settings) == LITHE_TERM_OK);
    CHECK(plugin->draw(1, instance) == VIVA_OK && !paragraphs); // nothing to show yet
    CHECK(settings.configure(instance, (const uint8_t *)"[]", 2) == LITHE_TERM_INVALID);
    static const char *configs[] = {
        "{}",
        "{\"title\":7,\"colors\":{\"text\":[1,2],\"card\":\"x\"},\"labels\":[],\"font\":null,\"fontFamilies\":[1,null,{}],\"shells\":[null,3,{\"path\":[]}],"
            "\"shell\":{},\"behavior\":9,\"scrollback\":[],\"cursor\":\"bar\",\"optionAsMetaOffered\":\"yes\",\"fontsLoaded\":[]}",
        "{\"title\":\"终端\",\"badge\":\"Ghostty\",\"colors\":{\"text\":[1,2,3,255]},\"labels\":{\"fontHelp\":\"?\",\"optionAsMetaHelp\":\"?\"},"
            "\"font\":{\"family\":\"Gone\",\"size\":13,\"weight\":450,\"lineSpacing\":1.2,\"ligatures\":true},\"fontsLoaded\":true,\"fontFamilies\":[\"\",\"Gone\",\"Menlo\"],"
            "\"fontPage\":1,\"fontPages\":3,\"fontMissingLabel\":\"Gone (missing)\",\"shellsLoaded\":true,\"shells\":[{\"path\":\"/bin/zsh\",\"label\":\"zsh\"}],"
            "\"shell\":\"/gone\",\"optionAsMetaOffered\":true,\"ctrlVOffered\":true,\"behavior\":{\"disableWordWrap\":true},"
            "\"scrollback\":{\"value\":10000,\"min\":100,\"max\":50000,\"default\":10000,\"step\":1000},\"cursor\":{\"shape\":\"bar\",\"thickness\":\"\"}}",
    };
    for (uint32_t c = 0; c < 3; c++) {
        for (act = 0, controls = 1; act <= controls; act++) { // each control in turn
            CHECK(settings.configure(instance, (const uint8_t *)configs[c], (uint32_t)strlen(configs[c])) == LITHE_TERM_OK);
            for (int i = 0; i < 2; i++) {
                controls = 0;
                CHECK(plugin->draw(1, instance) == VIVA_OK && paragraphs);
            }
        }
        printf("%u controls\n", controls);
    }
    CHECK(patches > 15);
    CHECK(plugin->stop(instance) == VIVA_OK && plugin->destroy(instance) == VIVA_OK);
    puts("probe: ok");
    return 0;
}
