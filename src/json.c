#include "json.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "session.h"

enum { MAX_DEPTH = 64, BLOCK = 64 };

typedef struct JsonBlock { struct JsonBlock *next; uint32_t used; Json values[BLOCK]; } JsonBlock;
typedef struct { JsonDoc *doc; char *at, *end; int depth; } Reader; // the text ends with a 0 at `end`

static const Json none;

static Json *add(JsonDoc *doc, Json *into, Json *last) {
    if (!doc->blocks || doc->blocks->used == BLOCK) {
        JsonBlock *block = malloc(sizeof *block);
        if (!block) return NULL;
        block->next = doc->blocks;
        block->used = 0;
        doc->blocks = block;
    }
    Json *value = &doc->blocks->values[doc->blocks->used++];
    *value = none;
    if (last) last->next = value;
    else into->first = value;
    return value;
}

static void blank(Reader *r) { while (*r->at == ' ' || *r->at == '\t' || *r->at == '\n' || *r->at == '\r') r->at++; }
static bool take(Reader *r, char c) { return *r->at == c && r->at < r->end ? r->at++, true : false; }

static bool hex4(Reader *r, uint32_t *out) {
    *out = 0;
    for (int i = 0; i < 4; i++) {
        char c = *r->at++; // the 0 at the end is no digit
        int v = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
        if (v < 0) return false;
        *out = *out << 4 | (uint32_t)v;
    }
    return true;
}

// Decoded in place: no escape is shorter than what it stands for.
static const char *string(Reader *r) {
    if (!take(r, '"')) return NULL;
    char *start = r->at, *to = start;
    for (;;) {
        uint8_t c = (uint8_t)*r->at;
        if (c < 0x20) return NULL; // the end of the text as well
        r->at++;
        if (c == '"') break;
        if (c != '\\') {
            *to++ = (char)c;
            continue;
        }
        static const char from[] = "\"\\/bfnrt", into[] = "\"\\/\b\f\n\r\t";
        const char *known = *r->at ? strchr(from, *r->at) : NULL;
        if (known) {
            *to++ = into[known - from];
            r->at++;
            continue;
        }
        uint32_t u = 0, low = 0;
        if (*r->at++ != 'u' || !hex4(r, &u)) return NULL;
        if (u >= 0xd800 && u < 0xe000) {
            if (u >= 0xdc00 || r->at[0] != '\\' || r->at[1] != 'u') return NULL;
            r->at += 2;
            if (!hex4(r, &low) || low < 0xdc00 || low > 0xdfff) return NULL;
            u = 0x10000 + ((u - 0xd800) << 10) + (low - 0xdc00);
        }
        if (u < 0x80) *to++ = (char)u;
        else {
            int more = u < 0x800 ? 1 : u < 0x10000 ? 2 : 3;
            *to++ = (char)((0xff00 >> (more + 1) & 0xff) | u >> 6 * more);
            while (more--) *to++ = (char)(0x80 | (u >> 6 * more & 0x3f));
        }
    }
    *to = 0;
    return start;
}

static bool digits(Reader *r, uint64_t *value, int *scale, int step) {
    char *start = r->at;
    for (; *r->at >= '0' && *r->at <= '9'; r->at++) {
        if (*value < UINT64_MAX / 10 - 1) {
            *value = *value * 10 + (uint64_t)(*r->at - '0');
            *scale += step;
        } else {
            *scale += step + 1; // too long to matter
        }
    }
    return r->at > start;
}

// By hand, because strtod reads the decimal point of the user's language.
static bool number(Reader *r, Json *out) {
    char *start = r->at;
    uint64_t value = 0, power = 0;
    int scale = 0, unused = 0;
    bool minus = take(r, '-'), small = false;
    if (*r->at == '0' && r->at[1] >= '0' && r->at[1] <= '9') return false;
    if (!digits(r, &value, &scale, 0)) return false;
    if (take(r, '.') && !digits(r, &value, &scale, -1)) return false;
    if (take(r, 'e') || take(r, 'E')) {
        small = take(r, '-');
        if (!small) take(r, '+');
        if (!digits(r, &power, &unused, 0)) return false;
    }
    if (power > 9999) power = 9999;
    scale += small ? -(int)power : (int)power;
    double v = scale < 0 ? (double)value / pow(10, -scale) : (double)value * pow(10, scale);
    if (!isfinite(v)) v = value ? HUGE_VAL : 0;
    out->type = JSON_NUMBER;
    out->text = start;
    out->len = (uint32_t)(r->at - start);
    out->number = minus ? -v : v;
    return true;
}

static bool word(Reader *r, const char *text) {
    size_t n = strlen(text);
    if (strncmp(r->at, text, n)) return false;
    r->at += n;
    return true;
}

static bool value(Reader *r, Json *out) {
    blank(r);
    char c = *r->at;
    if (c == '"') {
        out->type = JSON_STRING;
        return (out->text = string(r)) != NULL;
    }
    if (c != '[' && c != '{') {
        out->type = c == 't' ? JSON_TRUE : c == 'f' ? JSON_FALSE : JSON_NULL;
        return c == 't' ? word(r, "true") : c == 'f' ? word(r, "false") : c == 'n' ? word(r, "null") : number(r, out);
    }
    char end = c == '[' ? ']' : '}';
    r->at++;
    if (++r->depth > MAX_DEPTH) return false;
    out->type = c == '[' ? JSON_ARRAY : JSON_OBJECT;
    blank(r);
    for (Json *last = NULL; !take(r, end);) {
        if (last && !take(r, ',')) return false;
        blank(r);
        Json item = {0};
        if (c == '{') {
            if (!(item.name = string(r))) return false;
            blank(r);
            if (!take(r, ':')) return false;
        }
        if (!value(r, &item) || !(last = add(r->doc, out, last))) return false;
        *last = item;
        blank(r);
    }
    r->depth--;
    return true;
}

bool json_open(JsonDoc *doc, const uint8_t *text, uint32_t len) {
    *doc = (JsonDoc){0};
    for (uint32_t i = 0, n = 0, c = 0; i < len; i += n)
        if (!(n = rune(text + i, len - i, &c)) || !c) return false;
    if (!(doc->text = malloc(len + 1u))) return false;
    memcpy(doc->text, text, len);
    doc->text[len] = 0;
    Reader r = {doc, doc->text, doc->text + len, 0};
    bool good = value(&r, &doc->root);
    blank(&r);
    if (good && r.at == r.end) return true;
    json_close(doc);
    return false;
}

void json_close(JsonDoc *doc) {
    for (JsonBlock *block = doc->blocks, *next; block; block = next) {
        next = block->next;
        free(block);
    }
    free(doc->text);
    *doc = (JsonDoc){0};
}

static Json *find(const Json *object, const char *name) {
    Json *found = NULL; // the last of several with one name counts
    for (Json *m = object->type == JSON_OBJECT ? object->first : NULL; m; m = m->next)
        if (!strcmp(m->name, name)) found = m;
    return found;
}

const Json *json_get(const Json *object, const char *name) {
    const Json *found = find(object, name);
    return found ? found : &none;
}

Json *json_member(JsonDoc *doc, Json *object, const char *name) {
    Json *found = find(object, name), *last = object->first;
    if (found) return found;
    while (last && last->next) last = last->next;
    if ((found = add(doc, object, last))) found->name = name;
    return found;
}

const char *json_string(const Json *value) { return value->type == JSON_STRING ? value->text : ""; }
double json_number(const Json *value) { return value->type == JSON_NUMBER ? value->number : value->type == JSON_TRUE; }

bool json_same(const Json *a, const Json *b) {
    return a->type == b->type && (a->type != JSON_STRING || !strcmp(a->text, b->text)) && (a->type != JSON_NUMBER || a->number == b->number);
}

uint32_t json_count(const Json *value) {
    uint32_t n = 0;
    for (const Json *item = value->type == JSON_ARRAY ? value->first : NULL; item; item = item->next) n++;
    return n;
}

static void put(JsonText *to, const char *text, size_t len) {
    if (to->failed || !grow(&to->data, &to->cap, to->len + len + 1, 1)) {
        to->failed = true;
        return;
    }
    memcpy(to->data + to->len, text, len);
    to->data[to->len += len] = 0;
}

void json_put(JsonText *to, const char *text) { put(to, text, strlen(text)); }

void json_put_string(JsonText *to, const char *text, size_t len) {
    put(to, "\"", 1);
    for (size_t i = 0, from = 0; i <= len; i++) {
        uint8_t c = i < len ? (uint8_t)text[i] : 0;
        if (i < len && c >= 0x20 && c != '"' && c != '\\') continue;
        put(to, text + from, i - from);
        from = i + 1;
        if (i == len) break;
        char escape[8];
        snprintf(escape, sizeof escape, c < 0x20 ? "\\u%04x" : "\\%c", c);
        json_put(to, escape);
    }
    put(to, "\"", 1);
}

void json_put_value(JsonText *to, const Json *v) {
    static const char *const words[] = {[JSON_NULL] = "null", [JSON_FALSE] = "false", [JSON_TRUE] = "true"};
    switch (v->type) {
    case JSON_NONE: break;
    case JSON_NULL: case JSON_FALSE: case JSON_TRUE: json_put(to, words[v->type]); break;
    case JSON_STRING: json_put_string(to, v->text, strlen(v->text)); break;
    case JSON_NUMBER:
        if (v->text) {
            put(to, v->text, v->len);
        } else { // made here, with one decimal place at most
            char text[32];
            long long tenths = llround(v->number * 10);
            snprintf(text, sizeof text, tenths % 10 ? "%s%lld.%lld" : "%s%lld", tenths < 0 ? "-" : "", llabs(tenths) / 10, llabs(tenths) % 10);
            json_put(to, text);
        }
        break;
    case JSON_ARRAY: case JSON_OBJECT: {
        bool first = true;
        json_put(to, v->type == JSON_ARRAY ? "[" : "{");
        for (const Json *item = v->first; item; item = item->next) {
            if (item->type == JSON_NONE) continue;
            if (!first) json_put(to, ",");
            first = false;
            if (v->type == JSON_OBJECT) {
                json_put_string(to, item->name, strlen(item->name));
                json_put(to, ":");
            }
            json_put_value(to, item);
        }
        json_put(to, v->type == JSON_ARRAY ? "]" : "}");
    }
    }
}
