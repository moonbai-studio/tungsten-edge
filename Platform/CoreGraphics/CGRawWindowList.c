#include "CGRawWindowList.h"
#include <stdlib.h>

int64_t cg_extract_raw_window_ids(
    CFArrayRef _Nullable array,
    uint32_t * _Nullable inline_buf,
    size_t inline_capacity,
    uint32_t * _Nullable * _Nonnull out_heap_buf
) {
    *out_heap_buf = NULL;
    if (array == NULL) {
        return -1;
    }

    CFIndex count = CFArrayGetCount(array);
    if (count < 0) {
        return -1;
    }
    if (count == 0) {
        return 0;
    }

    size_t total = (size_t)count;
    uint32_t *dst = NULL;
    if (total <= inline_capacity && inline_buf != NULL) {
        dst = inline_buf;
    } else {
        dst = (uint32_t *)malloc(total * sizeof(uint32_t));
        if (dst == NULL) {
            return -1;
        }
        *out_heap_buf = dst;
    }

    for (CFIndex i = 0; i < count; i++) {
        // Elements are raw CGWindowID integers packed as pointer values, NOT CF objects.
        const void *raw = CFArrayGetValueAtIndex(array, i);
        dst[i] = (uint32_t)(uintptr_t)raw;
    }
    return (int64_t)total;
}

int64_t cg_copy_all_raw_window_ids(
    uint32_t * _Nullable inline_buf,
    size_t inline_capacity,
    uint32_t * _Nullable * _Nonnull out_heap_buf
) {
    *out_heap_buf = NULL;
    CFArrayRef array = CGWindowListCreate(kCGWindowListOptionAll, kCGNullWindowID);
    if (array == NULL) {
        return -1;
    }
    int64_t result = cg_extract_raw_window_ids(array, inline_buf, inline_capacity, out_heap_buf);
    CFRelease(array);
    return result;
}
