use core::cell::RefCell;
use core::slice;
use neo_frizbee::{Config, Matcher, Pattern, PatternConfig};

thread_local! {
    static CACHED_MATCHER: RefCell<Option<(String, u16, Matcher)>> = const { RefCell::new(None) };
}

#[repr(C)]
pub struct TinycastFFFMatch {
    pub index: u32,
    pub score: u16,
}

/// Batch SIMD Smith-Waterman typo-resistant match (powered by neo_frizbee / fff).
/// Supports multi-word queries + `'substring`, `^prefix`, `suffix$`, `!negated`,
/// with adaptive typo resistance (`len / 4`, or overridden by `max_typos` if >= 0).
#[no_mangle]
pub unsafe extern "C" fn tinycast_fff_match_list(
    needle: *const u8,
    needle_len: usize,
    haystacks: *const *const u8,
    haystack_lens: *const usize,
    count: usize,
    max_typos: u16,
    out_matches: *mut TinycastFFFMatch,
    out_capacity: usize,
) -> usize {
    if needle.is_null()
        || needle_len == 0
        || haystacks.is_null()
        || haystack_lens.is_null()
        || count == 0
        || out_matches.is_null()
        || out_capacity == 0
    {
        return 0;
    }

    let needle_bytes = slice::from_raw_parts(needle, needle_len);
    let Ok(query_str) = core::str::from_utf8(needle_bytes) else {
        return 0;
    };

    let ptrs = slice::from_raw_parts(haystacks, count);
    let lens = slice::from_raw_parts(haystack_lens, count);

    let mut slices: Vec<&str> = Vec::with_capacity(count);
    for i in 0..count {
        let p = ptrs[i];
        let l = lens[i];
        if p.is_null() || l == 0 {
            slices.push("");
        } else {
            let bytes = slice::from_raw_parts(p, l);
            slices.push(core::str::from_utf8(bytes).unwrap_or(""));
        }
    }

    let patterns: Vec<Pattern> = Pattern::parse_query(query_str)
        .into_iter()
        .map(|pattern| {
            let typos = if max_typos == u16::MAX {
                (pattern.needle.len() / 4) as u16
            } else {
                max_typos
            };
            pattern.max_typos(Some(typos))
        })
        .collect();

    if patterns.is_empty() {
        return 0;
    }

    let config = Config::default();
    let mut matcher = Matcher::from_patterns(&patterns, &config);
    let matches = matcher.match_list(&slices);

    let out = slice::from_raw_parts_mut(out_matches, out_capacity);
    let written = matches.len().min(out_capacity);
    for i in 0..written {
        out[i] = TinycastFFFMatch {
            index: matches[i].index,
            score: matches[i].score,
        };
    }
    written
}

/// Single-string SIMD Smith-Waterman typo-resistant match reusing a thread-local Matcher.
/// Returns score >= 0 on match, or -1 if no match.
#[no_mangle]
pub unsafe extern "C" fn tinycast_fff_match_single(
    needle: *const u8,
    needle_len: usize,
    haystack: *const u8,
    haystack_len: usize,
    max_typos: u16,
) -> i32 {
    if needle.is_null() || needle_len == 0 || haystack.is_null() || haystack_len == 0 {
        return -1;
    }
    let Ok(needle_str) = core::str::from_utf8(slice::from_raw_parts(needle, needle_len)) else {
        return -1;
    };
    let Ok(haystack_str) = core::str::from_utf8(slice::from_raw_parts(haystack, haystack_len))
    else {
        return -1;
    };

    let typos = if max_typos == u16::MAX {
        (needle_str.len() / 4) as u16
    } else {
        max_typos
    };

    CACHED_MATCHER.with(|cell| {
        let mut slot = cell.borrow_mut();
        let needs_rebuild = match slot.as_ref() {
            Some((cached_needle, cached_typos, _)) => {
                cached_needle != needle_str || *cached_typos != typos
            }
            None => true,
        };
        if needs_rebuild {
            let pattern = Pattern::new(needle_str, PatternConfig::default()).max_typos(Some(typos));
            let matcher = Matcher::new(pattern, &Config::default());
            *slot = Some((needle_str.to_owned(), typos, matcher));
        }
        let (_, _, matcher) = slot.as_mut().unwrap();
        match matcher.match_one(haystack_str, 0) {
            Some(m) => m.score as i32,
            None => -1,
        }
    })
}
