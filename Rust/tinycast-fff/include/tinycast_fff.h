#ifndef TINYCAST_FFF_H
#define TINYCAST_FFF_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint32_t index;
    uint16_t score;
} TinycastFFFMatch;

/// Batch SIMD Smith-Waterman typo-resistant match (powered by dmtrKovalenko's neo_frizbee).
/// Writes up to `out_capacity` matches (sorted by score descending) into `out_matches`.
/// Returns number of matches written.
size_t tinycast_fff_match_list(
    const char *needle,
    size_t needle_len,
    const char *const *haystacks,
    const size_t *haystack_lens,
    size_t count,
    uint16_t max_typos,
    TinycastFFFMatch *out_matches,
    size_t out_capacity
);

/// Single-string SIMD Smith-Waterman typo-resistant match with thread-local cached Matcher.
/// Returns score >= 0 on match, or -1 if no match.
int32_t tinycast_fff_match_single(
    const char *needle,
    size_t needle_len,
    const char *haystack,
    size_t haystack_len,
    uint16_t max_typos
);

#ifdef __cplusplus
}
#endif

#endif
