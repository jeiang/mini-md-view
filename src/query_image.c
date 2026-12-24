// Compiled highlight queries as constant data. tree-sitter takes up to 20 ms to compile the query
// of one language, so `tools/queries.zig` does that during the build, and the app reads the
// result in place. `TSQuery` is private to the runtime, so this file includes the whole runtime.

#include "lib.c"

// The arrays that running a query reads.
#define QUERY_ARRAYS(X) \
  X(captures.characters) \
  X(captures.slices) \
  X(predicate_values.characters) \
  X(predicate_values.slices) \
  X(steps) \
  X(pattern_map) \
  X(predicate_steps) \
  X(patterns) \
  X(negated_fields) \
  X(repeat_symbols_with_rootless_patterns)

_Static_assert(sizeof(TSQuery) == 224, "TSQuery has other fields: check QUERY_ARRAYS");

#define CHECK(name) \
  _Static_assert(__alignof__(*((TSQuery *)0)->name.contents) <= 4, #name " can have pointers");
QUERY_ARRAYS(CHECK)
#undef CHECK

#define ARRAY_BYTES(name) (query->name.size * sizeof(*query->name.contents))
#define ARRAY_WORDS(name) ((ARRAY_BYTES(name) + 3) / 4)

// Writes the image of a compiled query. Returns its size in words, or 0 when it does not fit.
uint32_t query_image_write(const TSQuery *query, uint32_t *image, uint32_t words_max) {
  uint32_t words = 0;
  if (words_max == 0) return 0;
  image[words++] = query->wildcard_root_pattern_count;
#define WRITE(name) \
  if (words_max - words < 1 + ARRAY_WORDS(name)) return 0; \
  image[words++] = query->name.size; \
  if (query->name.size > 0) memcpy(&image[words], query->name.contents, ARRAY_BYTES(name)); \
  words += ARRAY_WORDS(name);
  QUERY_ARRAYS(WRITE)
#undef WRITE
  return words;
}

// Returns a query whose arrays are in the image. It must not be changed or deleted.
const TSQuery *query_image_read(const uint32_t *image, const TSLanguage *language) {
  TSQuery *query = ts_calloc(1, sizeof(TSQuery));
  query->language = language;
  query->wildcard_root_pattern_count = *image++;
#define READ(name) \
  query->name.size = *image++; \
  query->name.capacity = query->name.size; \
  query->name.contents = (void *)image; \
  image += ARRAY_WORDS(name);
  QUERY_ARRAYS(READ)
#undef READ
  return query;
}
