#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

static inline int32_t svd_atomic_load_i32_acquire(const volatile int32_t* ptr) {
    return __atomic_load_n(ptr, __ATOMIC_ACQUIRE);
}

static inline void svd_atomic_store_i32_release(volatile int32_t* ptr, int32_t value) {
    __atomic_store_n(ptr, value, __ATOMIC_RELEASE);
}

#ifdef __cplusplus
}
#endif
