/* C++ operator new/delete on top of musl malloc (the SDK gets them from mimalloc). */
typedef unsigned long size_t;
void *malloc(size_t); void free(void *); void *aligned_alloc(size_t, size_t); _Noreturn void abort(void);
static void *al(size_t n, size_t a) { if (a < sizeof(void *)) a = sizeof(void *); return aligned_alloc(a, (n + a - 1) / a * a ?: a); }
static void *must(void *p) { if (!p) abort(); return p; }
void *_Znwm(size_t n) { return must(malloc(n ? n : 1)); }
void *_Znam(size_t n) { return must(malloc(n ? n : 1)); }
void *_ZnwmRKSt9nothrow_t(size_t n, const void *t) { return malloc(n ? n : 1); }
void *_ZnamRKSt9nothrow_t(size_t n, const void *t) { return malloc(n ? n : 1); }
void *_ZnwmSt11align_val_t(size_t n, size_t a) { return must(al(n, a)); }
void *_ZnamSt11align_val_t(size_t n, size_t a) { return must(al(n, a)); }
void *_ZnwmSt11align_val_tRKSt9nothrow_t(size_t n, size_t a, const void *t) { return al(n, a); }
void *_ZnamSt11align_val_tRKSt9nothrow_t(size_t n, size_t a, const void *t) { return al(n, a); }
void _ZdlPv(void *p) { free(p); }
void _ZdaPv(void *p) { free(p); }
void _ZdlPvm(void *p, size_t n) { free(p); }
void _ZdaPvm(void *p, size_t n) { free(p); }
void _ZdlPvRKSt9nothrow_t(void *p, const void *t) { free(p); }
void _ZdaPvRKSt9nothrow_t(void *p, const void *t) { free(p); }
void _ZdlPvSt11align_val_t(void *p, size_t a) { free(p); }
void _ZdaPvSt11align_val_t(void *p, size_t a) { free(p); }
void _ZdlPvmSt11align_val_t(void *p, size_t n, size_t a) { free(p); }
void _ZdaPvmSt11align_val_t(void *p, size_t n, size_t a) { free(p); }
void _ZdlPvSt11align_val_tRKSt9nothrow_t(void *p, size_t a, const void *t) { free(p); }
void _ZdaPvSt11align_val_tRKSt9nothrow_t(void *p, size_t a, const void *t) { free(p); }
