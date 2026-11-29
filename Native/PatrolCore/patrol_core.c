// PatrolCore - the Ski patrol mod's UE4SS C++ mod (dlls/main.dll in the mod folder).
//
// UE4SS starts it next to the mod's Lua scripts. Just before the mod's main.lua runs, it adds Lua functions
// that read the game's snow inside the game, in one call per batch, with no files in between:
//
//   PatrolCoreInfo()                      -> "PatrolCore <version>", status ("ok" / "unsupported: ..." )
//   PatrolCoreSnow(cache, class, count, points) -> answer, status
//       cache, class: the addresses of the SnowStateCache object and of its class (UE4SS GetAddress()).
//       count: how many points (1..PATROL_CORE_MAX).
//       points: string.pack('<dd', x, y) per point, world position in cm. UE4SS's get_string measures a string
//       with strlen, so for binary data only its address is used and the length comes from count.
//       answer: per point 4 x f32 (ready 1 or 0, packed cm, fresh cm, cell size cm), or nil with the status.
//   PatrolCoreRoot(object address, keep)  -> true
//       keep 1: puts the object in the root set, so the engine's garbage collector leaves it (and everything it
//       references) alone; keep 0 takes it out again. Lua can't hold a UObject alive: the snow dots widget is
//       only referenced from Lua, so without this the collector freed it under the overlay and the game crashed.
//
// The reading itself is the same as PatrolSnow.dll's (patrol_snow_core.h): it only READS the game's memory, on
// the game thread (it is called from Lua), and only after four exact fingerprints of the game's own snow cache
// routines match this game build. On any other build the status says "unsupported" and no memory is read.
//
// It is written in freestanding C, like PatrolSnow.dll, so it needs neither the RE-UE4SS source nor MSVC: it
// calls the C++ functions UE4SS.dll exports by their exported (decorated) names, listed in ue4ss.def, and never
// derives a C++ class. start_mod builds a plain RC::CppUserModBase with UE4SS's own constructor (so its vtable
// and members are UE4SS's), and registers one callback on it: "this mod's Lua has started". C++ types only
// cross the boundary by reference or as two-word string views, whose layout is fixed by the MSVC ABI.
//
// Build (from this folder):
//   clang --target=x86_64-pc-windows-msvc -O2 -ffreestanding -fno-stack-protector -fno-builtin
//         -mno-stack-arg-probe -c patrol_core.c -o patrol_core.obj
//   llvm-dlltool -m i386:x86-64 -d ../kernel32.def -l kernel32.lib
//   llvm-dlltool -m i386:x86-64 -d ue4ss.def -l ue4ss.lib
//   lld-link /dll /nodefaultlib /entry:DllMain /out:main.dll patrol_core.obj kernel32.lib ue4ss.lib
// and copy main.dll to <mod folder>/dlls/main.dll.
#include "../patrol_snow_core.h"

#define PATROL_CORE_VERSION "0.1.2"
#define PATROL_CORE_MAX 16384           // points per call

typedef unsigned short wch;
typedef unsigned int u32;
typedef void *HANDLE;
typedef int BOOL;

typedef struct {
    void *BaseAddress, *AllocationBase;
    u32 AllocationProtect; u32 PartitionPad;
    size_t RegionSize;
    u32 State, Protect, Type, Pad;
} MBI;

#define W __declspec(dllimport)
W void *__stdcall GetModuleHandleW(const wch *);
W size_t __stdcall VirtualQuery(const void *, MBI *, size_t);
W void *__stdcall GetProcessHeap(void);
W void *__stdcall HeapAlloc(void *, u32, size_t);
W BOOL __stdcall HeapFree(void *, u32, void *);

int _fltused = 0;
BOOL __stdcall DllMain(HANDLE h, u32 reason, void *r) { (void)h; (void)reason; (void)r; return 1; }
void *memset(void *d, int c, size_t n) { volatile uint8_t *p = d; while (n--) *p++ = (uint8_t)c; return d; }
void *memcpy(void *d, const void *s, size_t n) {
    volatile uint8_t *p = d; const uint8_t *q = s; while (n--) *p++ = *q++; return d;
}

// ---- UE4SS.dll (see ue4ss.def). A member function is called like a free one with `this` first; one that
// returns a class takes the address for the result right after `this` (MSVC x64).
typedef struct { const char *data; size_t size; } string_view;       // std::string_view
typedef struct {                                                     // std::string (MSVC): 16-byte buffer, size, capacity
    union { char buf[16]; const char *ptr; } u;
    size_t size, capacity;
} msvc_string;
typedef void lua_t;                                                  // RC::LuaMadeSimple::Lua
typedef void mod_t;                                                  // RC::CppUserModBase
typedef int (*lua_function)(const lua_t *);
typedef void (*on_lua_start_self)(mod_t *, lua_t *lua, lua_t *main_lua, lua_t *async_lua, lua_t *hook_lua);

#define UE(name) __asm__(name)
W mod_t *base_construct(mod_t *) UE("??0CppUserModBase@RC@@QEAA@XZ");
W void base_destruct(mod_t *) UE("??1CppUserModBase@RC@@UEAA@XZ");
W void register_on_lua_start(mod_t *, on_lua_start_self)
    UE("?register_on_lua_start@CppUserModBase@RC@@IEAAXP6AXPEAV12@AEAVLua@LuaMadeSimple@2@11PEAV342@@Z@Z");
W void lua_register(const lua_t *, const msvc_string *, const lua_function *)
    UE("?register_function@Lua@LuaMadeSimple@RC@@QEBAXAEBV?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@AEBQ6AHAEBV123@@Z@Z");
W int lua_stack_size(const lua_t *) UE("?get_stack_size@Lua@LuaMadeSimple@RC@@QEBAHXZ");
// The getters take a stack index and remove that value from the stack.
W int64_t lua_get_integer(const lua_t *, int) UE("?get_integer@Lua@LuaMadeSimple@RC@@QEBA_JH@Z");
W unsigned char lua_is_string(const lua_t *, int) UE("?is_string@Lua@LuaMadeSimple@RC@@QEBA_NH@Z");
W string_view *lua_get_string(const lua_t *, string_view *, int)
    UE("?get_string@Lua@LuaMadeSimple@RC@@QEBA?AV?$basic_string_view@DU?$char_traits@D@std@@@std@@H@Z");
W void lua_push_string(const lua_t *, const char *, size_t) UE("?set_string@Lua@LuaMadeSimple@RC@@QEBAXPEBD_K@Z");
W void lua_push_nil(const lua_t *) UE("?set_nil@Lua@LuaMadeSimple@RC@@QEBAXXZ");
W void lua_push_bool(const lua_t *, unsigned char) UE("?set_bool@Lua@LuaMadeSimple@RC@@QEBAX_N@Z");
W void object_set_root(void *) UE("?SetRootSet@UObject@Unreal@RC@@QEAAXXZ");
W void object_clear_root(void *) UE("?ClearRootSet@UObject@Unreal@RC@@QEAAXXZ");

// ---- the fingerprint check, shared with PatrolSnow.dll
static char g_status[96] = "not checked yet";
static void set_status(const char *text) {
    int i = 0;
    while (text[i] && i < (int)sizeof(g_status) - 2) { g_status[i] = text[i]; i++; }
    g_status[i] = 0;
}
#include "../patrol_snow_win.h"

static size_t text_length(const char *t) { size_t n = 0; while (t[n]) n++; return n; }
static void push_text(const lua_t *lua, const char *t) { lua_push_string(lua, t, text_length(t)); }
static void drop_arguments(const lua_t *lua) { for (int n = lua_stack_size(lua); n > 0; n--) (void)lua_get_integer(lua, 1); }

// PatrolCoreInfo() -> "PatrolCore <version>", status
static int lua_info(const lua_t *lua) {
    drop_arguments(lua);
    check_game();
    push_text(lua, "PatrolCore " PATROL_CORE_VERSION);
    push_text(lua, g_status);
    return 2;
}

// PatrolCoreSnow(cache address, class address, count, packed points) -> answer or nil, status
static double g_xy[PATROL_CORE_MAX * 2];
static float g_out[PATROL_CORE_MAX][4];
static int lua_snow(const lua_t *lua) {
    const char *failure = 0;
    unsigned count = 0;
    uint64_t owner = 0, cls = 0;
    if (lua_stack_size(lua) != 4) failure = "error: PatrolCoreSnow takes 4 arguments";
    else {
        owner = (uint64_t)lua_get_integer(lua, 1);
        cls = (uint64_t)lua_get_integer(lua, 1);
        int64_t declared = lua_get_integer(lua, 1);
        if (!lua_is_string(lua, 1)) failure = "error: points must be a string";
        else {
            string_view points = {0, 0};
            lua_get_string(lua, &points, 1);
            // points.size stops at the first zero byte, so it can only be shorter than the real string.
            if (!points.data || declared < 1 || declared > PATROL_CORE_MAX || points.size > (size_t)declared * 16)
                failure = "error: bad points";
            else if (!owner || !cls) failure = "error: no snow cache";
            else {
                count = (unsigned)declared;
                ps_memcpy(g_xy, points.data, (size_t)count * 16);    // copied before anything is pushed onto the stack
            }
        }
    }
    drop_arguments(lua);
    if (!failure && check_game()) failure = g_status;
    if (!failure) {
        const char *why = sample_snow((const uint8_t *)(size_t)owner, cls, g_xy, count, g_out);
        if (why) {
            static char text[96];
            const char *pre = "error: ";
            int n = 0;
            for (int i = 0; pre[i]; i++) text[n++] = pre[i];
            for (int i = 0; why[i] && n < (int)sizeof(text) - 1; i++) text[n++] = why[i];
            text[n] = 0;
            failure = text;
        }
    }
    if (failure) { lua_push_nil(lua); push_text(lua, failure); return 2; }
    lua_push_string(lua, (const char *)g_out, (size_t)count * 16);
    push_text(lua, "ok");
    return 2;
}

// PatrolCoreRoot(object address, keep 1 or 0) -> true, or false when the call was wrong
static int lua_root(const lua_t *lua) {
    int ok = 0;
    if (lua_stack_size(lua) == 2) {
        void *object = (void *)(size_t)lua_get_integer(lua, 1);
        int64_t keep = lua_get_integer(lua, 1);
        if (object && readable(object, 0x30)) {
            if (keep) object_set_root(object); else object_clear_root(object);
            ok = 1;
        }
    }
    drop_arguments(lua);
    lua_push_bool(lua, (unsigned char)ok);
    return 1;
}

static void name_string(msvc_string *s, const char *name) {
    size_t n = text_length(name);
    memset(s, 0, sizeof(*s));
    if (n < 16) { for (size_t i = 0; i <= n; i++) s->u.buf[i] = name[i]; s->capacity = 15; }
    else { s->u.ptr = name; s->capacity = n; }                        // never freed by UE4SS (it only reads it)
    s->size = n;
}
static void add_function(const lua_t *lua, const char *name, lua_function fn) {
    msvc_string s; name_string(&s, name);
    lua_register(lua, &s, &fn);
}

// Runs when the Lua mod of the same folder has started, just before its main.lua.
static void on_lua_start(mod_t *mod, lua_t *lua, lua_t *main_lua, lua_t *async_lua, lua_t *hook_lua) {
    (void)mod; (void)main_lua; (void)async_lua; (void)hook_lua;
    add_function(lua, "PatrolCoreInfo", lua_info);
    add_function(lua, "PatrolCoreSnow", lua_snow);
    add_function(lua, "PatrolCoreRoot", lua_root);
}

// sizeof(RC::CppUserModBase) is 192 (vtable pointer, a vector, five wide strings); the room is generous.
#define MOD_ROOM 1024
__declspec(dllexport) mod_t *start_mod(void) {
    mod_t *mod = HeapAlloc(GetProcessHeap(), 8 /* HEAP_ZERO_MEMORY */, MOD_ROOM);
    if (!mod) return 0;
    base_construct(mod);
    register_on_lua_start(mod, on_lua_start);
    return mod;
}
__declspec(dllexport) void uninstall_mod(mod_t *mod) {
    if (!mod) return;
    base_destruct(mod);
    HeapFree(GetProcessHeap(), 0, mod);
}
