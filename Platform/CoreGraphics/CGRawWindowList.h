#ifndef CG_RAW_WINDOW_LIST_H
#define CG_RAW_WINDOW_LIST_H

#include <CoreGraphics/CoreGraphics.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Fetches raw CGWindowIDs from `CGWindowListCreate(kCGWindowListOptionAll, kCGNullWindowID)`.
/// Elements in the returned CFArray are pointer-sized raw integers, NOT CF objects — never bridge
/// them to Objective-C/Swift objects or call `CFGetTypeID` / `CFRetain` on them.
///
/// If count <= inline_capacity, writes IDs into `inline_buf` and sets `*out_heap_buf = NULL`.
/// If count > inline_capacity, allocates `*out_heap_buf` via `malloc` (caller must `free`) and
/// writes all IDs there from the same capture.
/// Returns total count (>= 0) on success, or -1 if the API returned NULL or allocation failed.
int64_t cg_copy_all_raw_window_ids(
    uint32_t * _Nullable inline_buf,
    size_t inline_capacity,
    uint32_t * _Nullable * _Nonnull out_heap_buf
);

/// Pure helper that unpacks raw pointer-sized CGWindowIDs from an existing non-retaining CFArray.
/// Returns total count (>= 0) on success, or -1 if `array` is NULL or allocation failed.
int64_t cg_extract_raw_window_ids(
    CFArrayRef _Nullable array,
    uint32_t * _Nullable inline_buf,
    size_t inline_capacity,
    uint32_t * _Nullable * _Nonnull out_heap_buf
);

#ifdef __cplusplus
}
#endif

#endif
