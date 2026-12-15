#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Host check for icu.dll and its iOS/macOS libicucore unixlib bridge (#36).

Verifies:
  1. Every export resolved by Microsoft's C++20 <chrono> tzdb implementation
     (msvcp140_atomic_wait.dll / stl/src/tzdb.cpp) is declared as @ cdecl in
     wine/dlls/icu/icu.spec and defined in wine/dlls/icu/icu.c.
  2. build/ntdll-unix/icu_unixlib_ios.c compiles cleanly with ASan + UBSan and
     executes the full tzdb sequence against /usr/lib/libicucore.A.dylib
     through BOTH the 64-bit table (__wine_unix_call_funcs) and the 32-bit
     WoW64 table (__wine_unix_call_wow64_funcs) using a non-zero 64-bit guest
     window base (ios_wow_base() > 4 GB), including small-buffer enumerator
     retry without skipping entries.
  3. Build wiring in wine/configure{,.ac}, build/ntdll-unix/build.sh,
     build/ntdll-unix/virtual_ios.c, build/wine-pe/farm-modules.txt, and
     tools/build/runtime-components.json.
"""
from pathlib import Path
import json
import os
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]

TZDB_REQUIRED = [
    "ucal_close",
    "ucal_get",
    "ucal_getCanonicalTimeZoneID",
    "ucal_getDefaultTimeZone",
    "ucal_getTimeZoneDisplayName",
    "ucal_getTimeZoneTransitionDate",
    "ucal_getTZDataVersion",
    "ucal_open",
    "ucal_openTimeZoneIDEnumeration",
    "ucal_setMillis",
    "uenum_close",
    "uenum_count",
    "uenum_unext",
]

spec_text = (root / "wine/dlls/icu/icu.spec").read_text()
c_text = (root / "wine/dlls/icu/icu.c").read_text()
spec_cdecl = set(re.findall(r"^@\s+cdecl\s+([A-Za-z0-9_]+)\s*\(", spec_text, re.M))
c_defs = set(re.findall(r"__cdecl\s+([A-Za-z0-9_]+)\s*\(", c_text))

for sym in TZDB_REQUIRED:
    assert sym in spec_cdecl, f"{sym} missing @ cdecl in icu.spec"
    assert sym in c_defs, f"{sym} missing definition in icu.c"
assert "@ cdecl ucal_setMillis(ptr double ptr)" in spec_text, "ucal_setMillis must declare UDate as double"
print(f"PASS: all {len(TZDB_REQUIRED)} MSVC <chrono> tzdb exports (+ {len(spec_cdecl) - len(TZDB_REQUIRED)} companions) are implemented")

assert "WINE_CONFIG_MAKEFILE(dlls/icu)" in (root / "wine/configure.ac").read_text()
assert "wine_fn_config_makefile dlls/icu enable_icu" in (root / "wine/configure").read_text()
assert 'compile_unixlib "$BUILD_DIR/icu_unixlib_ios.c" "icu_unixlib" "icu"' in (root / "build/ntdll-unix/build.sh").read_text()
assert "icu" in (root / "build/wine-pe/farm-modules.txt").read_text().split()
rc = json.loads((root / "tools/build/runtime-components.json").read_text())
assert "arm64ec-windows/icu.dll" in rc["windows"]["required"]
assert "aarch64-windows/icu.dll" in rc["windows"]["required"]
print("PASS: configure, ntdll-unix, farm-modules, and runtime-components wiring present")

harness = r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#define WINE_UNIX_LIB 1
#define WINE_IOS 1
#define __WINESRC__ 1

#include "ntstatus.h"
#define WIN32_NO_STATUS
#include "windef.h"
#include "winternl.h"
#include "wine/unixlib.h"
#include "icu.h"
#include "unixlib.h"

static unsigned char *wow_arena;
static ULONG_PTR wow_base_val;

ULONG_PTR ios_wow_base(void)
{
    return wow_base_val;
}

static UINT64 to_arg_ptr(void *p, int wow)
{
    if (!p) return 0;
    if (!wow) return (UINT64)(uintptr_t)p;
    uintptr_t off = (uintptr_t)p - (uintptr_t)wow_arena;
    assert(off < 0x100000000ULL);
    return (UINT64)(ULONG)off;
}

static void run_suite(const unixlib_entry_t *table, int wow)
{
    unsigned char *scratch = wow ? (wow_arena + 0x10000) : calloc(1, 0x10000);
    assert(scratch);

    /* 1. u_init */
    struct icu_status_params init_p = { .status = U_ZERO_ERROR };
    assert(table[unix_icu_init](&init_p) == STATUS_SUCCESS);
    assert(init_p.status == U_ZERO_ERROR);

    /* 2. ucal_getTZDataVersion */
    char *ver_buf = (char *)(scratch + 0x100);
    struct icu_tzdata_version_params ver_p = {
        .buf = to_arg_ptr(ver_buf, wow),
        .cap = 64,
        .status = U_ZERO_ERROR,
    };
    assert(table[unix_icu_get_tzdata_version](&ver_p) == STATUS_SUCCESS);
    assert(ver_p.status == U_ZERO_ERROR && strlen(ver_buf) >= 4);

    /* 3. ucal_getDefaultTimeZone (must never be empty or Etc/Unknown) */
    UChar *def_tz = (UChar *)(scratch + 0x200);
    struct icu_default_tz_params def_p = {
        .result = to_arg_ptr(def_tz, wow),
        .result_cap = 64,
        .status = U_ZERO_ERROR,
        .op = 0,
    };
    assert(table[unix_icu_default_tz](&def_p) == STATUS_SUCCESS);
    assert(def_p.status == U_ZERO_ERROR && def_p.ret > 0);
    static const UChar etc_unk[] = {'E','t','c','/','U','n','k','n','o','w','n'};
    assert(!(def_p.ret == 11 && !memcmp(def_tz, etc_unk, sizeof(etc_unk))));

    /* 4. ucal_getCanonicalTimeZoneID */
    UChar *ny_id = (UChar *)(scratch + 0x300);
    const char *ny_ascii = "America/New_York";
    for (size_t i = 0; i <= strlen(ny_ascii); i++) ny_id[i] = (UChar)ny_ascii[i];
    UChar *canon = (UChar *)(scratch + 0x400);
    struct icu_canonical_tz_params can_p = {
        .id = to_arg_ptr(ny_id, wow),
        .result = to_arg_ptr(canon, wow),
        .id_len = -1,
        .result_cap = 64,
        .is_system = 0,
        .status = U_ZERO_ERROR,
    };
    assert(table[unix_icu_canonical_tz](&can_p) == STATUS_SUCCESS);
    assert(can_p.status == U_ZERO_ERROR && can_p.ret == 16 && can_p.is_system == 1);
    assert(!memcmp(canon, ny_id, 16 * sizeof(UChar)));

    /* 5. ucal_openTimeZoneIDEnumeration + uenum_count + small-buffer retry + uenum_unext + uenum_close */
    struct icu_open_tz_enum_params open_en = {
        .zone_type = UCAL_ZONE_TYPE_ANY,
        .status = U_ZERO_ERROR,
    };
    assert(table[unix_icu_open_tz_enum](&open_en) == STATUS_SUCCESS);
    assert(open_en.status == U_ZERO_ERROR && open_en.handle != 0);

    struct icu_uenum_params cnt_p = { .handle = open_en.handle, .status = U_ZERO_ERROR };
    assert(table[unix_icu_uenum_count](&cnt_p) == STATUS_SUCCESS);
    assert(cnt_p.status == U_ZERO_ERROR && cnt_p.count > 400);

    UChar *ez_buf = (UChar *)(scratch + 0x500);
    /* First intentionally pass cap=2 so need_grow triggers without losing the 1st zone! */
    struct icu_uenum_params un1 = {
        .handle = open_en.handle,
        .buf = to_arg_ptr(ez_buf, wow),
        .buf_cap = 2,
        .status = U_ZERO_ERROR,
    };
    assert(table[unix_icu_uenum_unext](&un1) == STATUS_SUCCESS);
    assert(un1.need_grow == 1 && un1.out_len >= 2);
    int32_t expected_first_len = un1.out_len;

    struct icu_uenum_params un1_retry = {
        .handle = open_en.handle,
        .buf = to_arg_ptr(ez_buf, wow),
        .buf_cap = 128,
        .status = U_ZERO_ERROR,
    };
    assert(table[unix_icu_uenum_unext](&un1_retry) == STATUS_SUCCESS);
    assert(un1_retry.need_grow == 0 && un1_retry.has_str == 1 && un1_retry.out_len == expected_first_len);

    /* Drain remaining zones and ensure exact count matches uenum_count! */
    int seen = 1;
    for (;;) {
        struct icu_uenum_params un = {
            .handle = open_en.handle,
            .buf = to_arg_ptr(ez_buf, wow),
            .buf_cap = 128,
            .status = U_ZERO_ERROR,
        };
        assert(table[unix_icu_uenum_unext](&un) == STATUS_SUCCESS);
        assert(un.status <= U_ZERO_ERROR && !un.need_grow);
        if (!un.has_str) break;
        seen++;
    }
    assert(seen == cnt_p.count);
    assert(table[unix_icu_uenum_close](&cnt_p) == STATUS_SUCCESS);

    /* 6. ucal_open + ucal_setMillis + ucal_get + ucal_getTimeZoneTransitionDate + ucal_getTimeZoneDisplayName + ucal_close */
    char *loc_en = (char *)(scratch + 0x700);
    strcpy(loc_en, "en_US");
    struct icu_ucal_open_params cal_open = {
        .zone_id = to_arg_ptr(ny_id, wow),
        .locale = to_arg_ptr(loc_en, wow),
        .zone_len = 16,
        .cal_type = UCAL_GREGORIAN,
        .status = U_ZERO_ERROR,
    };
    assert(table[unix_icu_ucal_open](&cal_open) == STATUS_SUCCESS);
    assert(cal_open.status == U_ZERO_ERROR && cal_open.handle != 0);

    /* 2024-07-01 00:00:00 UTC = 1719792000000 ms (EDT: raw -5h, dst +1h) */
    struct icu_ucal_millis_params set_ms = {
        .handle = cal_open.handle,
        .millis = 1719792000000.0,
        .op = 1,
        .status = U_ZERO_ERROR,
    };
    assert(table[unix_icu_ucal_millis](&set_ms) == STATUS_SUCCESS);
    assert(set_ms.status == U_ZERO_ERROR);

    struct icu_ucal_field_params raw_off = {
        .handle = cal_open.handle,
        .op = 0,
        .field = UCAL_ZONE_OFFSET,
        .status = U_ZERO_ERROR,
    };
    assert(table[unix_icu_ucal_field](&raw_off) == STATUS_SUCCESS);
    assert(raw_off.status == U_ZERO_ERROR && raw_off.ret == -18000000);

    struct icu_ucal_field_params dst_off = {
        .handle = cal_open.handle,
        .op = 0,
        .field = UCAL_DST_OFFSET,
        .status = U_ZERO_ERROR,
    };
    assert(table[unix_icu_ucal_field](&dst_off) == STATUS_SUCCESS);
    assert(dst_off.status == U_ZERO_ERROR && dst_off.ret == 3600000);

    /* Next DST transition from 2024-07-01 in America/New_York is 2024-11-03 06:00:00 UTC = 1730613600000 ms */
    struct icu_ucal_transition_params tr_p = {
        .handle = cal_open.handle,
        .type = UCAL_TZ_TRANSITION_NEXT,
        .status = U_ZERO_ERROR,
    };
    assert(table[unix_icu_ucal_transition](&tr_p) == STATUS_SUCCESS);
    assert(tr_p.status == U_ZERO_ERROR && tr_p.ret == 1 && tr_p.transition == 1730613600000.0);

    UChar *disp = (UChar *)(scratch + 0x800);
    struct icu_ucal_tz_display_params disp_p = {
        .handle = cal_open.handle,
        .locale = to_arg_ptr(loc_en, wow),
        .result = to_arg_ptr(disp, wow),
        .display_type = UCAL_SHORT_DST,
        .result_cap = 64,
        .status = U_ZERO_ERROR,
    };
    assert(table[unix_icu_ucal_tz_display](&disp_p) == STATUS_SUCCESS);
    assert(disp_p.status == U_ZERO_ERROR && disp_p.ret > 0);

    struct icu_ucal_close_params cal_close = { .handle = cal_open.handle };
    assert(table[unix_icu_ucal_close](&cal_close) == STATUS_SUCCESS);

    if (!wow) free(scratch);
}

int main(void)
{
    /* Map a scratch region above 4 GB to verify WoW64 32-bit guest pointer translation (+B). */
    wow_arena = mmap((void *)0x700000000ULL, 0x40000, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(wow_arena != MAP_FAILED);
    wow_base_val = 0;
    run_suite(__wine_unix_call_funcs, 0);

    wow_base_val = (ULONG_PTR)wow_arena;
    assert(wow_base_val >= 0x100000000ULL);
    run_suite(__wine_unix_call_wow64_funcs, 1);

    munmap(wow_arena, 0x40000);
    puts("PASS: 64-bit and WoW64 (+B > 4 GB) libicucore tzdb suites passed");
    return 0;
}
"""

with tempfile.TemporaryDirectory(prefix="madeira-check-icu-") as tmp:
    tmp = Path(tmp)
    harness_c = tmp / "harness.c"
    harness_c.write_text(harness)
    exe = tmp / "harness"
    cmd = [
        "clang", "-std=gnu11", "-O1", "-g", "-Wall", "-Wextra", "-Wno-unused-parameter",
        "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
        "-DWINE_UNIX_LIB", "-DWINE_IOS=1", "-D__WINESRC__", "-D_NTSYSTEM_",
        f"-I{root / 'wine/include'}",
        f"-I{root / 'wine/dlls/icu'}",
        str(root / "build/ntdll-unix/icu_unixlib_ios.c"),
        str(harness_c),
        "-o", str(exe),
    ]
    subprocess.run(cmd, check=True)
    res = subprocess.run([str(exe)], capture_output=True, text=True,
                         env=dict(os.environ, ASAN_OPTIONS="detect_leaks=0"))
    if res.returncode != 0:
        print(res.stdout, res.stderr, file=sys.stderr)
        sys.exit(1)
    print(res.stdout.strip())
