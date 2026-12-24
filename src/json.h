// Just enough JSON for what the desktop hands over and takes back.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef enum { JSON_NONE, JSON_NULL, JSON_FALSE, JSON_TRUE, JSON_NUMBER, JSON_STRING, JSON_ARRAY, JSON_OBJECT } JsonType;

typedef struct Json {
    JsonType type;                  // JSON_NONE for a member that is not there
    const char *name;               // of a member of an object
    const char *text;               // a string; or a number as it was written, NULL for one made here
    uint32_t len;                   // of that number
    double number;
    struct Json *first, *next;      // what an array or an object holds
} Json;

// Everything a document consists of lives until json_close.
typedef struct { Json root; char *text; struct JsonBlock *blocks; } JsonDoc;

typedef struct { char *data; size_t len, cap; bool failed; } JsonText;

bool json_open(JsonDoc *doc, const uint8_t *text, uint32_t len);
void json_close(JsonDoc *doc);

const Json *json_get(const Json *object, const char *name);       // never NULL
Json *json_member(JsonDoc *doc, Json *object, const char *name);  // added when missing; NULL without memory
const char *json_string(const Json *value);                       // "" for anything else
double json_number(const Json *value);                            // 0 for anything else, 1 for true
bool json_same(const Json *a, const Json *b);                     // strings, numbers and booleans
uint32_t json_count(const Json *value);

void json_put(JsonText *to, const char *text);
void json_put_string(JsonText *to, const char *text, size_t len);
void json_put_value(JsonText *to, const Json *value);
