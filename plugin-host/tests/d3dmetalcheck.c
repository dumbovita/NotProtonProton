// d3dmetalcheck <plugin-host.dylib> <D3DMetal fixture> <on|off|unknown>
// unknown: switched on, for a D3DMetal version the fixes don't know
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;
static void check(int ok, const char *what) {
    if (!ok) failures++;
    printf("  %s  %s\n", ok ? "PASS" : "FAIL", what);
}

#if defined(__x86_64__)
#define MSABI __attribute__((ms_abi))
#else
#define MSABI
#endif

typedef int32_t (MSABI *query_fn)(void *, uint32_t, int32_t, void *);
typedef int32_t (MSABI *qi_fn)(void *, const void *, void **);
typedef uint32_t (MSABI *ref_fn)(void *);
typedef void (MSABI *gone_fn)(void *);
typedef int32_t (MSABI *register_fn)(void *, gone_fn, void *, uint32_t *);
typedef int32_t (MSABI *unregister_fn)(void *, uint32_t);

static const uint8_t NOTIFIER[16] = { 0x9a, 0xb3, 0x6e, 0xa0, 0xda, 0x50, 0x5b, 0x42,
                                      0x8c, 0x31, 0x4e, 0xec, 0xd6, 0xc2, 0x70, 0xf3 };

static void *slot(void *obj, int i) { return (*(void ***)obj)[i]; }
static MSABI void gone(void *data) { ++*(int *)data; }

static void resource(const char *name, void *res, int on, int *destroyed) {
    void *n = NULL;
    int32_t hr = ((qi_fn)slot(res, 0))(res, NOTIFIER, &n);
    if (!on) {
        check(hr == (int32_t)0x80004002 && !n, name);
        return;
    }
    check(hr == 0 && n, name);
    if (!n) return;
    int kept = 0, dropped = 0, before = *destroyed;
    uint32_t a = 9, b = 9;
    check(((register_fn)slot(n, 3))(n, gone, &kept, &a) == 0, "  a callback registers");
    check(((register_fn)slot(n, 3))(n, gone, &dropped, &b) == 0 && a != b, "  a second one gets its own id");
    check(((unregister_fn)slot(n, 4))(n, b) == 0, "  and unregisters");
    check(((ref_fn)slot(n, 2))(n) == 1 && kept == 0, "  releasing the notifier leaves the resource alive");
    check(((ref_fn)slot(res, 2))(res) == 0, "  the last release returns 0");
    check(kept == 1 && dropped == 0, "  only the registered callback runs, once");
    check(*destroyed == before + 1, "  and the resource is destroyed once");
}

int main(int argc, char **argv) {
    if (argc != 4) return 2;
    int on = strcmp(argv[3], "on") == 0;
    if (on || strcmp(argv[3], "unknown") == 0) setenv("NOTPROTON_D3DMETAL_FIXES", "1", 1);
    else unsetenv("NOTPROTON_D3DMETAL_FIXES");
    if (!dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL)) { printf("%s\n", dlerror()); return 2; }
    void *d3d = dlopen(argv[2], RTLD_NOW);
    if (!d3d) { printf("%s\n", dlerror()); return 2; }
    void *(*adapter)(void) = (void *(*)(void))dlsym(d3d, "np_adapter");
    void *(*texture)(void) = (void *(*)(void))dlsym(d3d, "np_texture");
    void *(*buffer)(void) = (void *(*)(void))dlsym(d3d, "np_buffer");
    int *destroyed = dlsym(d3d, "np_destroyed");
    if (!adapter || !texture || !buffer || !destroyed) return 2;

    query_fn query = (query_fn)slot(adapter(), 0);
    check(query(adapter(), 0, 0, NULL) == 100, "the first GPU node is still answered by D3DMetal");
    check(query(adapter(), 1, 0, NULL) == (on ? (int32_t)0x80070057 : 101),
          on ? "a second GPU node is refused" : "D3DMetal is left alone");
    resource("a texture's destruction notifier", texture(), on, destroyed);
    resource("a buffer's destruction notifier", buffer(), on, destroyed);
    return failures ? 1 : 0;
}
