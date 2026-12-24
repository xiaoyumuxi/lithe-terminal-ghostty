// One terminal: a libghostty-vt screen, the host's stream and the state of the view.
// Everything here runs on the desktop's UI thread.
#pragma once

#include <ghostty/vt.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "json.h"
#include "lithe_native_terminal.h"
#include "viva.h"

#define PROVIDER_ID "io.github.xiaoyumuxi.terminal-ghostty.ghostty"

// The key that opens links and zooms.
#ifdef __APPLE__
#define PRIMARY VIVA_MODIFIER_META
#else
#define PRIMARY VIVA_MODIFIER_CONTROL
#endif

enum {
    PAD_X = 14, PAD_Y = 8,          // the margins the desktop's own terminal keeps
    MAX_COLS = 1000, MAX_ROWS = 500,
    READ_SIZE = 32 << 10,
    PARSE_SIZE = 4 << 10,           // checks time and reply pressure between parser calls
    MAX_PAINT_OPS = 16000,          // Viva allows 16384 for each callback; the rest is for the overlay
    MAX_PAINT_TEXT = 64 << 10,
    MAX_PAINT_RUNS = 32768,
    MAX_LAYERS = 1024,
    CELL_TEXT = 60,                 // the longest cluster drawn, so that a row always fits a layer
    PLACEHOLDER = 0x10eeee,         // the character that stands for a cell of a picture
    WHEEL_STEPS = 5,
    MAX_PICTURES = 240,             // Viva keeps 256 for each terminal
    MAX_PLACEMENTS = 320,           // three paint operations each, so that a layer holds them all
    IMAGE_STORAGE = 320000000,      // for each screen, as Ghostty
    BAR_WIDTH = 10, BAR_INSET = 2, BAR_MIN_THUMB = 20,
};

typedef struct { uint8_t r, g, b, a; } Rgba;
typedef struct { float x, y, w, h; } Box;

// A picture command on its way to the library.
typedef struct {
    enum { COMMAND_NONE, COMMAND_ESCAPE, COMMAND_APC, COMMAND_CONTROL, COMMAND_FILE, COMMAND_SKIP } state;
    size_t count, control;                                                    // bytes held, and where the first ';' is
    uint8_t data[4096];
} Command;

// What the user chose for the terminals in the desktop.
typedef struct {
    Rgba ground, solid, foreground, cursor, selection;
    GhosttyColorRgb palette[256];
    uint32_t face;
    float size, weight, cell_w, cell_h;
    bool ligatures, option_as_meta;
    GhosttyCursorStyle shape;
    float bar, underline;
    size_t scrollback;
} Look;

typedef struct { uint16_t left, right; Rgba color; } Fill;                     // half-open cells
typedef struct { uint16_t left, right; uint32_t start, end; Rgba color; uint8_t flags; bool bold, ascii; } Run;
typedef struct {
    uint64_t item;
    uint32_t run, runs, text, bytes;
    uint16_t select_from, select_to;                                          // half-open, empty for none
} Row;
typedef struct { uint32_t fill, fills, row, rows; bool under, text; } Layer;
typedef struct { uint32_t id, factor, width, height; uint64_t generation, handle, used; size_t bytes; } Picture; // sizes before shrinking
typedef struct {
    uint32_t id, layer; int32_t z; bool slice;
    uint64_t generation, handle;
    int64_t x, y;                                                             // device pixels from the grid's corner
    uint32_t w, h, sx, sy, sw, sh;                                            // shown size, and the part of the image
    Box all, clip;                                                            // the whole image, and what shows of it
} Placement;
typedef struct Session Session;
typedef struct { Session *owner; uint32_t index; } PaintLayer;

typedef struct {
    Fill *fills; size_t fill_count, fill_cap;
    Run *runs; size_t run_count, run_cap;
    char *text; size_t text_count, text_cap;
    uint16_t *fill_rows; size_t fill_row_cap;                                 // the row of each fill
    Row rows[MAX_ROWS];
    uint32_t row_count, cols;
    Layer layers[MAX_LAYERS];
    uint32_t layer_count;
    Placement placements[MAX_PLACEMENTS];                                     // by layer, then z
    uint32_t placement_count, placed[3];
    Rgba ground, solid, foreground, cursor_color;
    GhosttyRenderStateCursor cursor;
    bool cursor_shown;
    int64_t cursor_next;
} Frame;

struct Session {
    VivaCall call;
    uint64_t owner, generation;
    bool bound, settings;           // a terminal, or the page in the Settings window

    JsonDoc config;                 // the page: what the desktop last said, and changes since
    int32_t (*update)(uint64_t, const uint8_t *, uint32_t);
    uint32_t help_open;
    bool lines_editing, lines_sync; // the number being typed, and whether the field must show the stored one

    LitheTerminalStreamV1 stream;
    int32_t (*wake)(uint64_t);
    int32_t (*emit)(uint64_t, const uint8_t *, uint32_t);

    GhosttyTerminal term;
    GhosttyRenderState render;
    GhosttyRenderStateRowIterator rows;
    GhosttyRenderStateRowCells cells;
    GhosttyRenderStateImageIterator images;
    GhosttyKeyEncoder keys;
    GhosttyKeyEvent key_event;
    GhosttyMouseEncoder mice;
    GhosttyMouseEvent mouse_event;

    bool started, closing, ended, broken, blocked, reading;
    bool dirty;                     // the screen changed while hidden
    bool stale;                     // the frame does not show the screen as it is
    bool held;                      // the program is in a synchronized update
    int64_t held_since;
    uint8_t *pending; size_t pending_count;
    uint8_t *input; uint32_t input_at, input_count;

    Command command;

    Look look;
    bool configured;
    LitheViewportV1 view;           // the last one with a size
    bool visible, focused;
    uint32_t cols, rows_count, cell_px_w, cell_px_h;

    Frame frame;
    PaintLayer paint[MAX_LAYERS];
    VivaGridRun *grid_runs; size_t grid_run_cap;
    int64_t blink_since; uint16_t blink_x, blink_y; bool blink_seen;

    Picture pictures[MAX_PICTURES]; uint32_t picture_count; uint64_t picture_turn;
    int64_t animate_at;             // when the next frame of an animation is due, or 0

    bool whole_keyboard;            // the host was asked for every press and release
    char *marked; uint32_t composing;                                         // cells an input method covers

    GhosttyTrackedGridRef anchor[2]; bool anchored, dragging, block; int unit; // 0 cell, 1 word, 2 line
    uint32_t mouse_button;
    float wheel_x, wheel_y;
    bool bar_dragging, bar_hover, on_surface; float bar_grab;
    bool link; GhosttyPointCoordinate link_from, link_to;                      // in the viewport
};

// platform.c
int64_t clock_ns(void);
size_t temporary_directory(char *path, size_t size);                        // its length, 0 for none
bool plain_file(const char *path);

// look.c
bool look_parse(Look *out, const uint8_t *json, uint32_t len);
void look_default(Look *out);
bool selection_matches(const uint8_t *json, uint32_t len);
void emit_link(Session *s, bool uri, const char *text, size_t len);

// session.c
bool grow(void *buffer, size_t *capacity, size_t need, size_t size);
uint32_t rune(const uint8_t *p, size_t left, uint32_t *out);                // the bytes of one UTF-8 character, 0 for an invalid one
int32_t session_open(Session *s);
void session_close(Session *s);
int32_t session_configure(Session *s, const uint8_t *json, uint32_t len);
int32_t session_viewport(Session *s, const LitheViewportV1 *view);
int32_t session_start(Session *s);
int32_t session_pump(Session *s, uint32_t events, uint32_t budget_us);
int32_t session_begin_close(Session *s);
int32_t session_prefill(Session *s, const uint8_t *text, uint32_t len);
int32_t session_snapshot(Session *s, uint8_t *dst, uint32_t cap, uint32_t *n);
int32_t session_copy(Session *s, uint8_t *dst, uint32_t cap, uint32_t *n);
int32_t session_clear(Session *s);
void session_invalidate(Session *s);
bool session_can_input(const Session *s);
bool session_input(Session *s, const uint8_t *data, size_t len);
bool session_send(Session *s, const uint8_t *data, size_t len);             // without touching the view
bool session_mode(const Session *s, GhosttyMode mode);
bool session_alternate(const Session *s);
GhosttyTerminalScrollbar session_scrollbar(const Session *s);
bool session_scroll(Session *s, intptr_t rows);
bool session_scroll_bottom(Session *s);
bool session_deselect(Session *s);
char *session_text(Session *s, const GhosttySelection *selection, size_t *len);

// paint.c
VivaStatus frame_declare(Session *s, VivaCtx ctx);
bool bar_geometry(const Session *s, float width, float height, Box *thumb);
int32_t frame_caret(Session *s, Box *out);

// image.c, and image.m or png.c for the files
void image_setup(void);
void image_feed(Session *s, const uint8_t *data, size_t len);
void image_tick(Session *s);
void image_prepare(Session *s, VivaCtx ctx);

// settings.c
VivaStatus settings_draw(Session *s, VivaCtx ctx);
int32_t settings_configure(Session *s, const uint8_t *json, uint32_t len);
void settings_close(Session *s);

// input.c
bool keyboard_whole(const Session *s);
int32_t VIVA_CALL on_key(uint64_t owner, uint64_t generation, const VivaKeyEvent *e, void *user);
int32_t VIVA_CALL on_text(uint64_t owner, uint64_t generation, const VivaTextEvent *e, VivaTextState *state, void *user);
int32_t VIVA_CALL on_pointer(uint64_t owner, uint64_t generation, const VivaPointerEvent *e, void *user);
int32_t VIVA_CALL on_scroll(uint64_t owner, uint64_t generation, const VivaScrollEvent *e, void *user);
uint32_t pointer_shape(const Session *s);
