// A stand-in for D3DMetal 3.0: the same class and method names, so the fixes find it the way they find the real one.
#include <cstdint>
#include <cstring>

#if defined(__x86_64__)
#define MSABI __attribute__((ms_abi))
#else
#define MSABI
#endif
#define KEEP __attribute__((noinline, used))

struct _GUID { uint8_t b[16]; };
enum DXGI_MEMORY_SEGMENT_GROUP { LOCAL };
struct DXGI_QUERY_VIDEO_MEMORY_INFO;
extern "C" int np_destroyed;
int np_destroyed;

class DXGIAdapter {
public:
    MSABI virtual int QueryVideoMemoryInfo(unsigned, DXGI_MEMORY_SEGMENT_GROUP, DXGI_QUERY_VIDEO_MEMORY_INFO *);
};
KEEP MSABI int DXGIAdapter::QueryVideoMemoryInfo(unsigned node, DXGI_MEMORY_SEGMENT_GROUP, DXGI_QUERY_VIDEO_MEMORY_INFO *) {
    return 100 + (int)node;
}

#define RESOURCE(C) \
    class C { \
    public: \
        MSABI virtual int QueryInterface(const _GUID &, void **); \
        MSABI virtual unsigned AddRef(); \
        MSABI virtual unsigned Release(); \
        MSABI virtual int GetPrivateData(const _GUID &, unsigned *, void *); \
        MSABI virtual int SetPrivateData(const _GUID &, unsigned, const void *); \
        unsigned refs = 1, size = 0; \
        _GUID key = {}; \
        char data[16] = {}; \
    }; \
    KEEP MSABI int C::QueryInterface(const _GUID &, void **out) { *out = nullptr; return (int)0x80004002; } \
    KEEP MSABI unsigned C::AddRef() { return ++refs; } \
    KEEP MSABI unsigned C::Release() { if (--refs == 0) np_destroyed++; return refs; } \
    KEEP MSABI int C::GetPrivateData(const _GUID &k, unsigned *n, void *out) { \
        if (!size || memcmp(&k, &key, sizeof(k)) != 0) return (int)0x887A0002; \
        memcpy(out, data, size); *n = size; return 0; \
    } \
    KEEP MSABI int C::SetPrivateData(const _GUID &k, unsigned n, const void *in) { \
        key = k; size = n; memcpy(data, in, n); return 0; \
    }
RESOURCE(D3D12Texture)
RESOURCE(D3D12Buffer)

static DXGIAdapter adapter;
static D3D12Texture texture;
static D3D12Buffer buffer;
extern "C" void *np_adapter() { return &adapter; }
extern "C" void *np_texture() { return &texture; }
extern "C" void *np_buffer() { return &buffer; }
