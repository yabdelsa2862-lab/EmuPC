/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Copyright 2026 EmuPC contributors
 *
 * iOS / macOS unix side for dlls/icu (icu.dll), backed by /usr/lib/libicucore.A.dylib.
 *
 * Modern MSVC C++20 <chrono> timezone code (microsoft/STL stl/src/tzdb.cpp,
 * shipped both in msvcp140_atomic_wait.dll and statically linked into 32-bit
 * and 64-bit programs such as Ubisoft Connect's upc.exe) loads icu.dll from
 * system32 via LoadLibraryExW(..., LOAD_LIBRARY_SEARCH_SYSTEM32) and resolves
 * ucal_* / uenum_* entry points to enumerate IANA timezones, query the default
 * timezone, and compute DST transitions. Without icu.dll, upc.exe throws an
 * uncaught std::system_error and aborts during achievement cloud sync
 * (Rayman Legends, EmuPC #36).
 *
 * Apple ships the full ICU C library + IANA tzdata in the dyld shared cache at
 * /usr/lib/libicucore.A.dylib with unversioned C symbol names. Resolving it via
 * dlopen/dlsym avoids adding link flags to the Xcode project while supporting
 * both iOS device builds and macOS host tests.
 */

#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "ntstatus.h"
#define WIN32_NO_STATUS
#include "windef.h"
#include "winternl.h"
#include "wine/unixlib.h"
#include "icu.h"
#include "unixlib.h"

#define U_SUCCESS(x) ((x) <= U_ZERO_ERROR)
#define U_FAILURE(x) ((x) > U_ZERO_ERROR)

static pthread_once_t ios_icu_once = PTHREAD_ONCE_INIT;
static void *ios_icu_lib;

static void ios_icu_load(void)
{
    static const char * const paths[] =
    {
        "/usr/lib/libicucore.A.dylib",
        "libicucore.A.dylib",
        "/usr/lib/libicucore.dylib",
        "libicucore.dylib",
    };
    unsigned int i;

    for (i = 0; i < sizeof(paths) / sizeof(paths[0]) && !ios_icu_lib; i++)
        ios_icu_lib = dlopen( paths[i], RTLD_NOW | RTLD_LOCAL );

    if (ios_icu_lib)
        dprintf( STDERR_FILENO, "[unixlib] icu: libicucore loaded (%p)\n", ios_icu_lib );
    else
        dprintf( STDERR_FILENO, "[unixlib] icu: NO libicucore on this device (%s)\n", dlerror() );
}

static void *ios_icu_sym( const char *name )
{
    pthread_once( &ios_icu_once, ios_icu_load );
    return ios_icu_lib ? dlsym( ios_icu_lib, name ) : NULL;
}

#define IOS_ICU_SYM( var, type, sym )               \
    static type var;                                \
    static int var##_done;                          \
    if (!var##_done)                                \
    {                                               \
        var = (type)ios_icu_sym( sym );             \
        var##_done = 1;                             \
    }

static inline void *icu_ptr( UINT64 addr, BOOL wow )
{
    if (!addr) return NULL;
    return wow ? ios_wow_host_ptr( (ULONG)addr ) : (void *)(uintptr_t)addr;
}

static int32_t copy_uchars_out( UChar *dst, int32_t cap, const UChar *src, int32_t len, UErrorCode *err )
{
    if (cap < 0 || (cap > 0 && !dst))
    {
        *err = U_ILLEGAL_ARGUMENT_ERROR;
        return 0;
    }
    if (dst && len > 0)
    {
        int32_t n = len < cap ? len : cap;
        if (n > 0) memcpy( dst, src, (size_t)n * sizeof(UChar) );
    }
    if (len < cap)
    {
        if (dst) dst[len] = 0;
    }
    else if (len == cap)
    {
        *err = U_STRING_NOT_TERMINATED_WARNING;
    }
    else
    {
        *err = U_BUFFER_OVERFLOW_ERROR;
    }
    return len;
}

struct host_icu_enum
{
    void        *en;
    const UChar *pending_u;
    int32_t      pending_ulen;
    const char  *pending_c;
    int32_t      pending_clen;
};

typedef void (*fn_u_init)( UErrorCode * );
typedef void (*fn_u_getVersion)( UVersionInfo );
typedef void (*fn_u_getDataVersion)( UVersionInfo, UErrorCode * );
typedef char *(*fn_u_strToUTF8)( char *, int32_t, int32_t *, const UChar *, int32_t, UErrorCode * );
typedef UChar *(*fn_u_strFromUTF8)( UChar *, int32_t, int32_t *, const char *, int32_t, UErrorCode * );

typedef const char *(*fn_ucal_getTZDataVersion)( UErrorCode * );
typedef int32_t (*fn_ucal_getDefaultTimeZone)( UChar *, int32_t, UErrorCode * );
typedef void (*fn_ucal_setDefaultTimeZone)( const UChar *, UErrorCode * );
typedef int32_t (*fn_ucal_getCanonicalTimeZoneID)( const UChar *, int32_t, UChar *, int32_t, UBool *, UErrorCode * );
typedef int32_t (*fn_ucal_getTimeZoneIDForWindowsID)( const UChar *, int32_t, const char *, UChar *, int32_t, UErrorCode * );
typedef int32_t (*fn_ucal_getWindowsTimeZoneID)( const UChar *, int32_t, UChar *, int32_t, UErrorCode * );

typedef void *(*fn_ucal_openTimeZoneIDEnumeration)( int32_t, const char *, const int32_t *, UErrorCode * );
typedef void *(*fn_ucal_openTimeZones)( UErrorCode * );
typedef void *(*fn_ucal_openCountryTimeZones)( const char *, UErrorCode * );

typedef void (*fn_uenum_close)( void * );
typedef int32_t (*fn_uenum_count)( void *, UErrorCode * );
typedef void (*fn_uenum_reset)( void *, UErrorCode * );
typedef const UChar *(*fn_uenum_unext)( void *, int32_t *, UErrorCode * );
typedef const char *(*fn_uenum_next)( void *, int32_t *, UErrorCode * );

typedef void *(*fn_ucal_open)( const UChar *, int32_t, const char *, int32_t, UErrorCode * );
typedef void *(*fn_ucal_clone)( const void *, UErrorCode * );
typedef void (*fn_ucal_close)( void * );
typedef UDate (*fn_ucal_getNow)( void );
typedef UDate (*fn_ucal_getMillis)( const void *, UErrorCode * );
typedef void (*fn_ucal_setMillis)( void *, UDate, UErrorCode * );
typedef UBool (*fn_ucal_isWeekend)( const void *, UDate, UErrorCode * );
typedef int32_t (*fn_ucal_getFieldDifference)( void *, UDate, int32_t, UErrorCode * );

typedef int32_t (*fn_ucal_get)( const void *, int32_t, UErrorCode * );
typedef void (*fn_ucal_set)( void *, int32_t, int32_t );
typedef void (*fn_ucal_add)( void *, int32_t, int32_t, UErrorCode * );
typedef void (*fn_ucal_clear)( void * );
typedef void (*fn_ucal_clearField)( void *, int32_t );
typedef UBool (*fn_ucal_isSet)( const void *, int32_t );
typedef int32_t (*fn_ucal_getAttribute)( const void *, int32_t );
typedef int32_t (*fn_ucal_getLimit)( const void *, int32_t, int32_t, UErrorCode * );
typedef UBool (*fn_ucal_inDaylightTime)( const void *, UErrorCode * );
typedef UBool (*fn_ucal_equivalentTo)( const void *, const void * );

typedef void (*fn_ucal_setDate)( void *, int32_t, int32_t, int32_t, UErrorCode * );
typedef void (*fn_ucal_setDateTime)( void *, int32_t, int32_t, int32_t, int32_t, int32_t, int32_t, UErrorCode * );
typedef int32_t (*fn_ucal_getTimeZoneDisplayName)( const void *, int32_t, const char *, UChar *, int32_t, UErrorCode * );
typedef int32_t (*fn_ucal_getTimeZoneID)( const void *, UChar *, int32_t, UErrorCode * );
typedef void (*fn_ucal_setTimeZone)( void *, const UChar *, int32_t, UErrorCode * );
typedef int32_t (*fn_ucal_getDSTSavings)( const UChar *, UErrorCode * );
typedef UBool (*fn_ucal_getTimeZoneTransitionDate)( const void *, int32_t, UDate *, UErrorCode * );
typedef void (*fn_ucal_getTimeZoneOffsetFromLocal)( const void *, int32_t, int32_t, int32_t *, int32_t *, UErrorCode * );

typedef const char *(*fn_uloc_getDefault)( void );
typedef int32_t (*fn_uloc_str_op)( const char *, char *, int32_t, UErrorCode * );
typedef int32_t (*fn_uloc_forLanguageTag)( const char *, char *, int32_t, int32_t *, UErrorCode * );
typedef int32_t (*fn_uloc_toLanguageTag)( const char *, char *, int32_t, UBool, UErrorCode * );

static NTSTATUS icu_init_impl( void *args, BOOL wow )
{
    struct icu_status_params *p = args;
    UErrorCode err = (UErrorCode)p->status;

    (void)wow;
    IOS_ICU_SYM( p_init, fn_u_init, "u_init" );
    if (!ios_icu_lib)
    {
        p->status = U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    if (p_init) p_init( &err );
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_version_impl( void *args, BOOL wow )
{
    struct icu_version_params *p = args;
    uint8_t *ver = icu_ptr( p->version, wow );
    UErrorCode err = (UErrorCode)p->status;

    if (!ver)
    {
        p->status = U_ILLEGAL_ARGUMENT_ERROR;
        return STATUS_SUCCESS;
    }
    if (p->which == 0)
    {
        IOS_ICU_SYM( p_fn, fn_u_getVersion, "u_getVersion" );
        if (p_fn) p_fn( ver );
    }
    else if (p->which == 1)
    {
        IOS_ICU_SYM( p_fn, fn_u_getVersion, "u_getUnicodeVersion" );
        if (p_fn) p_fn( ver );
    }
    else
    {
        IOS_ICU_SYM( p_fn, fn_u_getDataVersion, "u_getDataVersion" );
        if (p_fn) p_fn( ver, &err );
        else err = U_UNSUPPORTED_ERROR;
        p->status = err;
    }
    return STATUS_SUCCESS;
}

static NTSTATUS icu_str_to_utf8_impl( void *args, BOOL wow )
{
    struct icu_str_utf8_params *p = args;
    char *dest = icu_ptr( p->dest, wow );
    int32_t *dest_len = icu_ptr( p->dest_len, wow );
    const UChar *src = icu_ptr( p->src, wow );
    UErrorCode err = (UErrorCode)p->status;

    IOS_ICU_SYM( p_fn, fn_u_strToUTF8, "u_strToUTF8" );
    if (!p_fn)
    {
        p->status = U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    p_fn( dest, p->dest_cap, dest_len, src, p->src_len, &err );
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_str_from_utf8_impl( void *args, BOOL wow )
{
    struct icu_str_utf8_params *p = args;
    UChar *dest = icu_ptr( p->dest, wow );
    int32_t *dest_len = icu_ptr( p->dest_len, wow );
    const char *src = icu_ptr( p->src, wow );
    UErrorCode err = (UErrorCode)p->status;

    IOS_ICU_SYM( p_fn, fn_u_strFromUTF8, "u_strFromUTF8" );
    if (!p_fn)
    {
        p->status = U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    p_fn( dest, p->dest_cap, dest_len, src, p->src_len, &err );
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_get_tzdata_version_impl( void *args, BOOL wow )
{
    struct icu_tzdata_version_params *p = args;
    char *buf = icu_ptr( p->buf, wow );
    UErrorCode err = (UErrorCode)p->status;
    const char *ver;

    IOS_ICU_SYM( p_fn, fn_ucal_getTZDataVersion, "ucal_getTZDataVersion" );
    if (!p_fn || !buf || p->cap <= 0)
    {
        p->status = p_fn ? U_ILLEGAL_ARGUMENT_ERROR : U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    ver = p_fn( &err );
    if (U_SUCCESS(err) && ver && ver[0])
    {
        size_t len = strlen( ver );
        if (len >= (size_t)p->cap) len = (size_t)p->cap - 1;
        memcpy( buf, ver, len );
        buf[len] = 0;
    }
    else if (U_SUCCESS(err))
    {
        err = U_MISSING_RESOURCE_ERROR;
    }
    p->status = err;
    return STATUS_SUCCESS;
}

static BOOL is_etc_unknown( const UChar *s, int32_t len )
{
    static const UChar unknown[] = { 'E','t','c','/','U','n','k','n','o','w','n' };
    return len == 11 && !memcmp( s, unknown, sizeof(unknown) );
}

static NTSTATUS icu_default_tz_impl( void *args, BOOL wow )
{
    struct icu_default_tz_params *p = args;
    UChar *buf = icu_ptr( p->result, wow );
    UErrorCode err = (UErrorCode)p->status;

    if (p->op == 2)
    {
        IOS_ICU_SYM( p_set, fn_ucal_setDefaultTimeZone, "ucal_setDefaultTimeZone" );
        if (!p_set) err = U_UNSUPPORTED_ERROR;
        else p_set( buf, &err );
        p->status = err;
        return STATUS_SUCCESS;
    }

    {
        static const UChar utc_id[] = { 'E','t','c','/','U','T','C', 0 };
        UChar tmp[128];
        UErrorCode probe_err = U_ZERO_ERROR;
        int32_t len = 0;

        IOS_ICU_SYM( p_def, fn_ucal_getDefaultTimeZone, "ucal_getDefaultTimeZone" );
        IOS_ICU_SYM( p_host, fn_ucal_getDefaultTimeZone, "ucal_getHostTimeZone" );

        if (p->result_cap < 0 || (p->result_cap > 0 && !buf))
        {
            p->status = U_ILLEGAL_ARGUMENT_ERROR;
            p->ret = 0;
            return STATUS_SUCCESS;
        }

        if (p->op == 1 && p_host)
            len = p_host( tmp, (int32_t)(sizeof(tmp) / sizeof(tmp[0])), &probe_err );
        else if (p_def)
            len = p_def( tmp, (int32_t)(sizeof(tmp) / sizeof(tmp[0])), &probe_err );
        else
        {
            p->status = U_UNSUPPORTED_ERROR;
            p->ret = 0;
            return STATUS_SUCCESS;
        }

        if (U_FAILURE(probe_err) || len <= 0 || len >= (int32_t)(sizeof(tmp) / sizeof(tmp[0])) ||
            is_etc_unknown( tmp, len ))
        {
            /* Never return Etc/Unknown: MSVC's std::chrono::current_zone() throws
             * std::runtime_error if the OS timezone cannot be located in tzdb. */
            p->ret = copy_uchars_out( buf, p->result_cap, utc_id, 7, &err );
            p->status = err;
            return STATUS_SUCCESS;
        }

        p->ret = copy_uchars_out( buf, p->result_cap, tmp, len, &err );
        p->status = err;
    }
    return STATUS_SUCCESS;
}

static NTSTATUS icu_canonical_tz_impl( void *args, BOOL wow )
{
    struct icu_canonical_tz_params *p = args;
    const UChar *id = icu_ptr( p->id, wow );
    UChar *result = icu_ptr( p->result, wow );
    UErrorCode err = (UErrorCode)p->status;
    UBool is_sys = 0;

    IOS_ICU_SYM( p_fn, fn_ucal_getCanonicalTimeZoneID, "ucal_getCanonicalTimeZoneID" );
    if (!p_fn)
    {
        p->status = U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    p->ret = p_fn( id, p->id_len, result, p->result_cap,
                   p->is_system >= 0 ? &is_sys : NULL, &err );
    if (p->is_system >= 0) p->is_system = is_sys;
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_win_tz_impl( void *args, BOOL wow )
{
    struct icu_win_tz_params *p = args;
    const UChar *id = icu_ptr( p->id, wow );
    const char *region = icu_ptr( p->region, wow );
    UChar *result = icu_ptr( p->result, wow );
    UErrorCode err = (UErrorCode)p->status;

    if (p->to_windows)
    {
        IOS_ICU_SYM( p_fn, fn_ucal_getWindowsTimeZoneID, "ucal_getWindowsTimeZoneID" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( id, p->id_len, result, p->result_cap, &err );
    }
    else
    {
        IOS_ICU_SYM( p_fn, fn_ucal_getTimeZoneIDForWindowsID, "ucal_getTimeZoneIDForWindowsID" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( id, p->id_len, region, result, p->result_cap, &err );
    }
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_open_tz_enum_impl( void *args, BOOL wow )
{
    struct icu_open_tz_enum_params *p = args;
    const char *region = icu_ptr( p->region, wow );
    UErrorCode err = (UErrorCode)p->status;
    int32_t offset = p->raw_offset;
    void *en = NULL;

    if (p->zone_type == -1)
    {
        IOS_ICU_SYM( p_fn, fn_ucal_openTimeZones, "ucal_openTimeZones" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        en = p_fn( &err );
    }
    else if (p->zone_type == -2)
    {
        IOS_ICU_SYM( p_fn, fn_ucal_openCountryTimeZones, "ucal_openCountryTimeZones" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        en = p_fn( region, &err );
    }
    else
    {
        IOS_ICU_SYM( p_fn, fn_ucal_openTimeZoneIDEnumeration, "ucal_openTimeZoneIDEnumeration" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        en = p_fn( p->zone_type, region, p->has_offset ? &offset : NULL, &err );
    }

    if (U_SUCCESS(err) && en)
    {
        struct host_icu_enum *he = calloc( 1, sizeof(*he) );
        if (!he)
        {
            IOS_ICU_SYM( p_close, fn_uenum_close, "uenum_close" );
            if (p_close) p_close( en );
            err = U_MEMORY_ALLOCATION_ERROR;
        }
        else
        {
            he->en = en;
            p->handle = (UINT64)(uintptr_t)he;
        }
    }
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_uenum_close_impl( void *args, BOOL wow )
{
    struct icu_uenum_params *p = args;
    struct host_icu_enum *he = (struct host_icu_enum *)(uintptr_t)p->handle;

    (void)wow;
    if (he)
    {
        IOS_ICU_SYM( p_close, fn_uenum_close, "uenum_close" );
        if (p_close && he->en) p_close( he->en );
        free( he );
    }
    return STATUS_SUCCESS;
}

static NTSTATUS icu_uenum_count_impl( void *args, BOOL wow )
{
    struct icu_uenum_params *p = args;
    struct host_icu_enum *he = (struct host_icu_enum *)(uintptr_t)p->handle;
    UErrorCode err = (UErrorCode)p->status;

    (void)wow;
    IOS_ICU_SYM( p_count, fn_uenum_count, "uenum_count" );
    if (!p_count || !he || !he->en)
    {
        p->status = p_count ? U_ILLEGAL_ARGUMENT_ERROR : U_UNSUPPORTED_ERROR;
        p->count = -1;
        return STATUS_SUCCESS;
    }
    p->count = p_count( he->en, &err );
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_uenum_reset_impl( void *args, BOOL wow )
{
    struct icu_uenum_params *p = args;
    struct host_icu_enum *he = (struct host_icu_enum *)(uintptr_t)p->handle;
    UErrorCode err = (UErrorCode)p->status;

    (void)wow;
    IOS_ICU_SYM( p_reset, fn_uenum_reset, "uenum_reset" );
    if (!p_reset || !he || !he->en)
    {
        p->status = p_reset ? U_ILLEGAL_ARGUMENT_ERROR : U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    he->pending_u = NULL;
    he->pending_ulen = 0;
    he->pending_c = NULL;
    he->pending_clen = 0;
    p_reset( he->en, &err );
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_uenum_unext_impl( void *args, BOOL wow )
{
    struct icu_uenum_params *p = args;
    struct host_icu_enum *he = (struct host_icu_enum *)(uintptr_t)p->handle;
    UChar *dst = icu_ptr( p->buf, wow );
    UErrorCode err = (UErrorCode)p->status;
    const UChar *s;
    int32_t len = 0;

    IOS_ICU_SYM( p_unext, fn_uenum_unext, "uenum_unext" );
    if (!p_unext || !he || !he->en || !dst || p->buf_cap <= 0)
    {
        p->status = p_unext ? U_ILLEGAL_ARGUMENT_ERROR : U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    if (he->pending_u)
    {
        s = he->pending_u;
        len = he->pending_ulen;
    }
    else
    {
        s = p_unext( he->en, &len, &err );
    }
    p->status = err;
    if (U_FAILURE(err) || !s)
    {
        he->pending_u = NULL;
        he->pending_ulen = 0;
        p->has_str = 0;
        p->out_len = 0;
        return STATUS_SUCCESS;
    }
    if (len + 1 > p->buf_cap)
    {
        he->pending_u = s;
        he->pending_ulen = len;
        p->out_len = len;
        p->need_grow = 1;
        return STATUS_SUCCESS;
    }
    he->pending_u = NULL;
    he->pending_ulen = 0;
    if (len > 0) memcpy( dst, s, (size_t)len * sizeof(UChar) );
    dst[len] = 0;
    p->out_len = len;
    p->has_str = 1;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_uenum_next_impl( void *args, BOOL wow )
{
    struct icu_uenum_params *p = args;
    struct host_icu_enum *he = (struct host_icu_enum *)(uintptr_t)p->handle;
    char *dst = icu_ptr( p->buf, wow );
    UErrorCode err = (UErrorCode)p->status;
    const char *s;
    int32_t len = 0;

    IOS_ICU_SYM( p_next, fn_uenum_next, "uenum_next" );
    if (!p_next || !he || !he->en || !dst || p->buf_cap <= 0)
    {
        p->status = p_next ? U_ILLEGAL_ARGUMENT_ERROR : U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    if (he->pending_c)
    {
        s = he->pending_c;
        len = he->pending_clen;
    }
    else
    {
        s = p_next( he->en, &len, &err );
    }
    p->status = err;
    if (U_FAILURE(err) || !s)
    {
        he->pending_c = NULL;
        he->pending_clen = 0;
        p->has_str = 0;
        p->out_len = 0;
        return STATUS_SUCCESS;
    }
    if (len + 1 > p->buf_cap)
    {
        he->pending_c = s;
        he->pending_clen = len;
        p->out_len = len;
        p->need_grow = 1;
        return STATUS_SUCCESS;
    }
    he->pending_c = NULL;
    he->pending_clen = 0;
    if (len > 0) memcpy( dst, s, (size_t)len );
    dst[len] = 0;
    p->out_len = len;
    p->has_str = 1;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_ucal_open_impl( void *args, BOOL wow )
{
    struct icu_ucal_open_params *p = args;
    const UChar *zone_id = icu_ptr( p->zone_id, wow );
    const char *locale = icu_ptr( p->locale, wow );
    UErrorCode err = (UErrorCode)p->status;
    void *cal;

    IOS_ICU_SYM( p_open, fn_ucal_open, "ucal_open" );
    if (!p_open)
    {
        p->status = U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    cal = p_open( zone_id, p->zone_len, locale, p->cal_type, &err );
    p->handle = (UINT64)(uintptr_t)cal;
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_ucal_clone_impl( void *args, BOOL wow )
{
    struct icu_ucal_clone_params *p = args;
    const void *cal = (const void *)(uintptr_t)p->handle;
    UErrorCode err = (UErrorCode)p->status;

    (void)wow;
    IOS_ICU_SYM( p_clone, fn_ucal_clone, "ucal_clone" );
    if (!p_clone)
    {
        p->status = U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    p->out_handle = (UINT64)(uintptr_t)p_clone( cal, &err );
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_ucal_close_impl( void *args, BOOL wow )
{
    struct icu_ucal_close_params *p = args;
    void *cal = (void *)(uintptr_t)p->handle;

    (void)wow;
    if (cal)
    {
        IOS_ICU_SYM( p_close, fn_ucal_close, "ucal_close" );
        if (p_close) p_close( cal );
    }
    return STATUS_SUCCESS;
}

static NTSTATUS icu_ucal_millis_impl( void *args, BOOL wow )
{
    struct icu_ucal_millis_params *p = args;
    void *cal = (void *)(uintptr_t)p->handle;
    UErrorCode err = (UErrorCode)p->status;

    (void)wow;
    switch (p->op)
    {
    case 0:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_getMillis, "ucal_getMillis" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->millis = p_fn( cal, &err );
        p->status = err;
        break;
    }
    case 1:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_setMillis, "ucal_setMillis" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p_fn( cal, p->millis, &err );
        p->status = err;
        break;
    }
    case 2:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_getNow, "ucal_getNow" );
        p->millis = p_fn ? p_fn() : 0.0;
        break;
    }
    case 3:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_getMillis, "ucal_getGregorianChange" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->millis = p_fn( cal, &err );
        p->status = err;
        break;
    }
    case 4:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_setMillis, "ucal_setGregorianChange" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p_fn( cal, p->millis, &err );
        p->status = err;
        break;
    }
    case 5:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_isWeekend, "ucal_isWeekend" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( cal, p->millis, &err );
        p->status = err;
        break;
    }
    case 6:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_getFieldDifference, "ucal_getFieldDifference" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( cal, p->millis, p->field, &err );
        p->status = err;
        break;
    }
    }
    return STATUS_SUCCESS;
}

static NTSTATUS icu_ucal_field_impl( void *args, BOOL wow )
{
    struct icu_ucal_field_params *p = args;
    void *cal = (void *)(uintptr_t)p->handle;
    UErrorCode err = (UErrorCode)p->status;

    (void)wow;
    switch (p->op)
    {
    case 0:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_get, "ucal_get" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( cal, p->field, &err );
        p->status = err;
        break;
    }
    case 1:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_set, "ucal_set" );
        if (p_fn) p_fn( cal, p->field, p->value );
        break;
    }
    case 2:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_add, "ucal_add" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p_fn( cal, p->field, p->value, &err );
        p->status = err;
        break;
    }
    case 3:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_add, "ucal_roll" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p_fn( cal, p->field, p->value, &err );
        p->status = err;
        break;
    }
    case 4:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_clear, "ucal_clear" );
        if (p_fn) p_fn( cal );
        break;
    }
    case 5:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_clearField, "ucal_clearField" );
        if (p_fn) p_fn( cal, p->field );
        break;
    }
    case 6:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_isSet, "ucal_isSet" );
        p->ret = p_fn ? p_fn( cal, p->field ) : 0;
        break;
    }
    case 7:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_getAttribute, "ucal_getAttribute" );
        p->ret = p_fn ? p_fn( cal, p->field ) : -1;
        break;
    }
    case 8:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_set, "ucal_setAttribute" );
        if (p_fn) p_fn( cal, p->field, p->value );
        break;
    }
    case 9:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_getLimit, "ucal_getLimit" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( cal, p->field, p->value, &err );
        p->status = err;
        break;
    }
    case 10:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_inDaylightTime, "ucal_inDaylightTime" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( cal, &err );
        p->status = err;
        break;
    }
    case 11:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_equivalentTo, "ucal_equivalentTo" );
        p->ret = p_fn ? p_fn( cal, (const void *)(uintptr_t)p->other ) : 0;
        break;
    }
    }
    return STATUS_SUCCESS;
}

static NTSTATUS icu_ucal_datetime_impl( void *args, BOOL wow )
{
    struct icu_ucal_datetime_params *p = args;
    void *cal = (void *)(uintptr_t)p->handle;
    UErrorCode err = (UErrorCode)p->status;

    (void)wow;
    if (p->has_time)
    {
        IOS_ICU_SYM( p_fn, fn_ucal_setDateTime, "ucal_setDateTime" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p_fn( cal, p->year, p->month, p->date, p->hour, p->minute, p->second, &err );
    }
    else
    {
        IOS_ICU_SYM( p_fn, fn_ucal_setDate, "ucal_setDate" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p_fn( cal, p->year, p->month, p->date, &err );
    }
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_ucal_tz_display_impl( void *args, BOOL wow )
{
    struct icu_ucal_tz_display_params *p = args;
    const void *cal = (const void *)(uintptr_t)p->handle;
    const char *locale = icu_ptr( p->locale, wow );
    UChar *result = icu_ptr( p->result, wow );
    UErrorCode err = (UErrorCode)p->status;

    IOS_ICU_SYM( p_fn, fn_ucal_getTimeZoneDisplayName, "ucal_getTimeZoneDisplayName" );
    if (!p_fn)
    {
        p->status = U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    p->ret = p_fn( cal, p->display_type, locale, result, p->result_cap, &err );
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_ucal_tz_id_impl( void *args, BOOL wow )
{
    struct icu_ucal_tz_id_params *p = args;
    void *cal = (void *)(uintptr_t)p->handle;
    UChar *buf = icu_ptr( p->buf, wow );
    UErrorCode err = (UErrorCode)p->status;

    switch (p->op)
    {
    case 0:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_getTimeZoneID, "ucal_getTimeZoneID" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( cal, buf, p->len, &err );
        break;
    }
    case 1:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_setTimeZone, "ucal_setTimeZone" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p_fn( cal, buf, p->len, &err );
        break;
    }
    case 2:
    {
        IOS_ICU_SYM( p_fn, fn_ucal_getDSTSavings, "ucal_getDSTSavings" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( buf, &err );
        break;
    }
    }
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_ucal_transition_impl( void *args, BOOL wow )
{
    struct icu_ucal_transition_params *p = args;
    const void *cal = (const void *)(uintptr_t)p->handle;
    UErrorCode err = (UErrorCode)p->status;
    UDate transition = 0.0;

    (void)wow;
    IOS_ICU_SYM( p_fn, fn_ucal_getTimeZoneTransitionDate, "ucal_getTimeZoneTransitionDate" );
    if (!p_fn)
    {
        p->status = U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    p->ret = p_fn( cal, p->type, &transition, &err );
    p->transition = transition;
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_ucal_local_offset_impl( void *args, BOOL wow )
{
    struct icu_ucal_local_offset_params *p = args;
    const void *cal = (const void *)(uintptr_t)p->handle;
    UErrorCode err = (UErrorCode)p->status;
    int32_t raw = 0, dst = 0;

    (void)wow;
    IOS_ICU_SYM( p_fn, fn_ucal_getTimeZoneOffsetFromLocal, "ucal_getTimeZoneOffsetFromLocal" );
    if (!p_fn)
    {
        p->status = U_UNSUPPORTED_ERROR;
        return STATUS_SUCCESS;
    }
    p_fn( cal, p->non_existing_opt, p->duplicated_opt, &raw, &dst, &err );
    p->raw_offset = raw;
    p->dst_offset = dst;
    p->status = err;
    return STATUS_SUCCESS;
}

static NTSTATUS icu_uloc_impl( void *args, BOOL wow )
{
    struct icu_uloc_params *p = args;
    const char *loc = icu_ptr( p->locale, wow );
    char *out = icu_ptr( p->out_buf, wow );
    UErrorCode err = (UErrorCode)p->status;

    switch (p->op)
    {
    case 0:
    {
        IOS_ICU_SYM( p_fn, fn_uloc_getDefault, "uloc_getDefault" );
        const char *def = p_fn ? p_fn() : NULL;
        if (out && p->out_cap > 0 && def && def[0])
        {
            size_t len = strlen( def );
            if (len >= (size_t)p->out_cap) len = (size_t)p->out_cap - 1;
            memcpy( out, def, len );
            out[len] = 0;
        }
        return STATUS_SUCCESS;
    }
    case 1:
    {
        IOS_ICU_SYM( p_fn, fn_uloc_str_op, "uloc_canonicalize" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( loc, out, p->out_cap, &err );
        break;
    }
    case 2:
    {
        IOS_ICU_SYM( p_fn, fn_uloc_str_op, "uloc_getName" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( loc, out, p->out_cap, &err );
        break;
    }
    case 3:
    {
        IOS_ICU_SYM( p_fn, fn_uloc_str_op, "uloc_getBaseName" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( loc, out, p->out_cap, &err );
        break;
    }
    case 4:
    {
        IOS_ICU_SYM( p_fn, fn_uloc_str_op, "uloc_getLanguage" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( loc, out, p->out_cap, &err );
        break;
    }
    case 5:
    {
        IOS_ICU_SYM( p_fn, fn_uloc_str_op, "uloc_getScript" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( loc, out, p->out_cap, &err );
        break;
    }
    case 6:
    {
        IOS_ICU_SYM( p_fn, fn_uloc_str_op, "uloc_getCountry" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( loc, out, p->out_cap, &err );
        break;
    }
    case 7:
    {
        IOS_ICU_SYM( p_fn, fn_uloc_str_op, "uloc_addLikelySubtags" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( loc, out, p->out_cap, &err );
        break;
    }
    case 8:
    {
        IOS_ICU_SYM( p_fn, fn_uloc_str_op, "uloc_minimizeSubtags" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( loc, out, p->out_cap, &err );
        break;
    }
    case 9:
    {
        IOS_ICU_SYM( p_fn, fn_uloc_forLanguageTag, "uloc_forLanguageTag" );
        int32_t parsed = 0;
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( loc, out, p->out_cap, &parsed, &err );
        p->parsed_len = parsed;
        break;
    }
    case 10:
    {
        IOS_ICU_SYM( p_fn, fn_uloc_toLanguageTag, "uloc_toLanguageTag" );
        if (!p_fn) { p->status = U_UNSUPPORTED_ERROR; return STATUS_SUCCESS; }
        p->ret = p_fn( loc, out, p->out_cap, (UBool)p->arg, &err );
        break;
    }
    }
    p->status = err;
    return STATUS_SUCCESS;
}

#define DEFINE_ICU_ENTRY( name )                                               \
    static NTSTATUS icu_##name( void *args )                                   \
    {                                                                          \
        return icu_##name##_impl( args, FALSE );                               \
    }                                                                          \
    static NTSTATUS wow64_icu_##name( void *args )                             \
    {                                                                          \
        return icu_##name##_impl( args, TRUE );                                \
    }

DEFINE_ICU_ENTRY( init )
DEFINE_ICU_ENTRY( version )
DEFINE_ICU_ENTRY( str_to_utf8 )
DEFINE_ICU_ENTRY( str_from_utf8 )
DEFINE_ICU_ENTRY( get_tzdata_version )
DEFINE_ICU_ENTRY( default_tz )
DEFINE_ICU_ENTRY( canonical_tz )
DEFINE_ICU_ENTRY( win_tz )
DEFINE_ICU_ENTRY( open_tz_enum )
DEFINE_ICU_ENTRY( uenum_close )
DEFINE_ICU_ENTRY( uenum_count )
DEFINE_ICU_ENTRY( uenum_reset )
DEFINE_ICU_ENTRY( uenum_unext )
DEFINE_ICU_ENTRY( uenum_next )
DEFINE_ICU_ENTRY( ucal_open )
DEFINE_ICU_ENTRY( ucal_clone )
DEFINE_ICU_ENTRY( ucal_close )
DEFINE_ICU_ENTRY( ucal_millis )
DEFINE_ICU_ENTRY( ucal_field )
DEFINE_ICU_ENTRY( ucal_datetime )
DEFINE_ICU_ENTRY( ucal_tz_display )
DEFINE_ICU_ENTRY( ucal_tz_id )
DEFINE_ICU_ENTRY( ucal_transition )
DEFINE_ICU_ENTRY( ucal_local_offset )
DEFINE_ICU_ENTRY( uloc )

const unixlib_entry_t __wine_unix_call_funcs[] =
{
    icu_init,
    icu_version,
    icu_str_to_utf8,
    icu_str_from_utf8,
    icu_get_tzdata_version,
    icu_default_tz,
    icu_canonical_tz,
    icu_win_tz,
    icu_open_tz_enum,
    icu_uenum_close,
    icu_uenum_count,
    icu_uenum_reset,
    icu_uenum_unext,
    icu_uenum_next,
    icu_ucal_open,
    icu_ucal_clone,
    icu_ucal_close,
    icu_ucal_millis,
    icu_ucal_field,
    icu_ucal_datetime,
    icu_ucal_tz_display,
    icu_ucal_tz_id,
    icu_ucal_transition,
    icu_ucal_local_offset,
    icu_uloc,
};
C_ASSERT( ARRAY_SIZE(__wine_unix_call_funcs) == unix_icu_funcs_count );

const unixlib_entry_t __wine_unix_call_wow64_funcs[] =
{
    wow64_icu_init,
    wow64_icu_version,
    wow64_icu_str_to_utf8,
    wow64_icu_str_from_utf8,
    wow64_icu_get_tzdata_version,
    wow64_icu_default_tz,
    wow64_icu_canonical_tz,
    wow64_icu_win_tz,
    wow64_icu_open_tz_enum,
    wow64_icu_uenum_close,
    wow64_icu_uenum_count,
    wow64_icu_uenum_reset,
    wow64_icu_uenum_unext,
    wow64_icu_uenum_next,
    wow64_icu_ucal_open,
    wow64_icu_ucal_clone,
    wow64_icu_ucal_close,
    wow64_icu_ucal_millis,
    wow64_icu_ucal_field,
    wow64_icu_ucal_datetime,
    wow64_icu_ucal_tz_display,
    wow64_icu_ucal_tz_id,
    wow64_icu_ucal_transition,
    wow64_icu_ucal_local_offset,
    wow64_icu_uloc,
};
C_ASSERT( ARRAY_SIZE(__wine_unix_call_wow64_funcs) == unix_icu_funcs_count );
