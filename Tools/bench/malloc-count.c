// 数内存分配的垫片（只给基准用，Linux / glibc）。
//
// 用 LD_PRELOAD 垫在被测进程前面，替掉 malloc 这一族，每次分配记一笔（次数、要了多少字节），然后照常交给
// glibc。被测程序用 dlsym 找 castlink_alloc_counters 读数；没垫的时候找不到这个符号，基准就不报这两项。
//
//   gcc -O2 -shared -fPIC -o malloc-count.so malloc-count.c
//   LD_PRELOAD=$PWD/malloc-count.so castlink-preview bench-carplay ...
//
// 只数、不改行为；计数用原子操作，多线程下也准。释放不数（要看的是「每帧新要了几次、多少字节」）。
#define _GNU_SOURCE
#include <errno.h>
#include <stdatomic.h>
#include <stddef.h>

extern void *__libc_malloc(size_t);
extern void *__libc_calloc(size_t, size_t);
extern void *__libc_realloc(void *, size_t);
extern void *__libc_memalign(size_t, size_t);
extern void __libc_free(void *);

static atomic_ullong calls;
static atomic_ullong bytes;
// 「大块」单独数：一次要 4096 字节以上的。画面帧有十几 KB，装得下一帧的内存都算在这里——
// 每帧几次大块，大致就是这一帧被整个拷了几遍。
#define CASTLINK_BIG_ALLOCATION 4096
static atomic_ullong big_calls;
static atomic_ullong big_bytes;

static inline void note(size_t size) {
    atomic_fetch_add_explicit(&calls, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&bytes, size, memory_order_relaxed);
    if (size >= CASTLINK_BIG_ALLOCATION) {
        atomic_fetch_add_explicit(&big_calls, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&big_bytes, size, memory_order_relaxed);
    }
}

/// 至今分配了多少次、一共要了多少字节。
void castlink_alloc_counters(unsigned long long *out_calls, unsigned long long *out_bytes) {
    *out_calls = atomic_load_explicit(&calls, memory_order_relaxed);
    *out_bytes = atomic_load_explicit(&bytes, memory_order_relaxed);
}

/// 其中大块（一次 4096 字节以上）的次数和字节数。
void castlink_big_alloc_counters(unsigned long long *out_calls, unsigned long long *out_bytes) {
    *out_calls = atomic_load_explicit(&big_calls, memory_order_relaxed);
    *out_bytes = atomic_load_explicit(&big_bytes, memory_order_relaxed);
}

void *malloc(size_t size) {
    note(size);
    return __libc_malloc(size);
}

void *calloc(size_t count, size_t size) {
    note(count * size);
    return __libc_calloc(count, size);
}

void *realloc(void *pointer, size_t size) {
    note(size);
    return __libc_realloc(pointer, size);
}

void *memalign(size_t alignment, size_t size) {
    note(size);
    return __libc_memalign(alignment, size);
}

void *aligned_alloc(size_t alignment, size_t size) {
    note(size);
    return __libc_memalign(alignment, size);
}

int posix_memalign(void **out, size_t alignment, size_t size) {
    note(size);
    void *pointer = __libc_memalign(alignment, size);
    if (pointer == NULL) return ENOMEM;
    *out = pointer;
    return 0;
}

void free(void *pointer) {
    __libc_free(pointer);
}
