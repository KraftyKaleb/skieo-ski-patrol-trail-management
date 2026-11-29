/* Windows side shared by PatrolSnow.dll (patrol_snow.c) and the PatrolCore C++ mod (PatrolCore/patrol_core.c):
   the memory-readability test and the one-time check that this game build's snow cache routines match the four
   fingerprints in patrol_snow_layouts.h. The includer declares VirtualQuery, GetModuleHandleW and
   set_status(const char *) first. */
#ifndef PATROL_SNOW_WIN_H
#define PATROL_SNOW_WIN_H
#include "patrol_snow_core.h"
#include "patrol_snow_layouts.h"

// 1 when [p, p+n) is committed, readable memory (not a guard page).
static int readable(const void *p, size_t n) {
    if (!p) return 0;
    if (!n) return 1;
    const uint8_t *cur = p;
    size_t left = n;
    while (left) {
        MBI m;
        if (VirtualQuery(cur, &m, sizeof(m)) < sizeof(m)) return 0;
        if (m.State != 0x1000) return 0;                                   // MEM_COMMIT
        if (m.Protect & 0x101) return 0;                                   // PAGE_NOACCESS, PAGE_GUARD
        if (!(m.Protect & 0xEE)) return 0;                                 // some read right
        size_t avail = (size_t)((const uint8_t *)m.BaseAddress + m.RegionSize - cur);
        if (avail >= left) return 1;
        cur += avail; left -= avail;
    }
    return 1;
}

// The game's code sections, scanned once for the four fingerprints.
static int g_support = -1;                         // -1 not checked, 0 supported, else which routine failed
static int check_game(void) {
    if (g_support >= 0) return g_support;
    g_support = 99;
    const uint8_t *exe = GetModuleHandleW(L"skieogame.exe");
    if (!exe || !readable(exe, 0x1000)) { set_status("unsupported: game module not found"); return g_support; }
    int32_t lfanew; ps_memcpy(&lfanew, exe + 0x3c, 4);
    if (lfanew <= 0 || lfanew > 0x100000 || !readable(exe + lfanew, 0x108)) { set_status("unsupported: bad PE header"); return g_support; }
    const uint8_t *nt = exe + lfanew;
    uint16_t sections, optsize; uint32_t image;
    ps_memcpy(&sections, nt + 6, 2); ps_memcpy(&optsize, nt + 20, 2); ps_memcpy(&image, nt + 24 + 56, 4);
    if (!sections || sections > 96) { set_status("unsupported: bad PE header"); return g_support; }
    const uint8_t *table = nt + 24 + optsize;
    if (!readable(table, (size_t)sections * 40)) { set_status("unsupported: bad PE header"); return g_support; }
    const uint8_t *ranges[32]; size_t sizes[32]; unsigned count = 0;
    for (unsigned i = 0; i < sections && count < 32; i++) {
        const uint8_t *s = table + i * 40;
        uint32_t vsize, va, flags;
        ps_memcpy(&vsize, s + 8, 4); ps_memcpy(&va, s + 12, 4); ps_memcpy(&flags, s + 36, 4);
        if (!(flags & 0x20000000)) continue;                               // not executable
        if (va > image || vsize > image - va || !readable(exe + va, vsize)) continue;
        ranges[count] = exe + va; sizes[count] = vsize; count++;
    }
    if (layouts_supported(layouts, 4, ranges, sizes, count)) {
        set_status("unsupported: this game build's snow cache layout is not recognised");
        return g_support = 98;
    }
    g_support = 0;
    set_status("ok");
    return 0;
}
#endif
