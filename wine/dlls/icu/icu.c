/*
 * ICU (icu.dll) implementation backed by the host Unix ICU library
 *
 * Copyright 2026 EmuPC contributors
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301, USA
 */

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ntstatus.h"
#define WIN32_NO_STATUS
#include "windef.h"
#include "winbase.h"
#include "icu.h"
#include "unixlib.h"
#include "wine/debug.h"

WINE_DEFAULT_DEBUG_CHANNEL(icu);

#define U_SUCCESS(x) ((x) <= U_ZERO_ERROR)
#define U_FAILURE(x) ((x) > U_ZERO_ERROR)

struct icu_cal
{
    UINT64 host;
};

struct UEnumeration
{
    UINT64 host;
    UChar *ubuf;
    INT32  ucap;
    char  *cbuf;
    INT32  ccap;
};

static BOOL unix_ready;

static INIT_ONCE tzdata_ver_once = INIT_ONCE_STATIC_INIT;
static char tzdata_ver_buf[64];
static BOOL tzdata_ver_ok;

static INIT_ONCE default_loc_once = INIT_ONCE_STATIC_INIT;
static char default_loc_buf[160] = "en_US";

BOOL WINAPI DllMain( HINSTANCE instance, DWORD reason, void *reserved )
{
    TRACE( "(%p, %lu, %p)\n", instance, reason, reserved );

    if (reason == DLL_PROCESS_ATTACH)
    {
        DisableThreadLibraryCalls( instance );
        unix_ready = !__wine_init_unix_call();
        if (!unix_ready)
            ERR( "No ICU unix library support\n" );
    }
    return TRUE;
}

static inline UINT64 guest_addr( const void *ptr )
{
    return (UINT64)(ULONG_PTR)ptr;
}

static BOOL icu_unix_call( enum icu_unix_funcs code, void *params, UErrorCode *status )
{
    if (status && U_FAILURE(*status))
        return FALSE;
    if (!unix_ready || WINE_UNIX_CALL( code, params ))
    {
        if (status) *status = U_UNSUPPORTED_ERROR;
        return FALSE;
    }
    return TRUE;
}

static int32_t terminate_uchars( UChar *dest, int32_t cap, int32_t len, UErrorCode *status )
{
    if (!status || U_FAILURE(*status)) return len;
    if (len < cap)
    {
        if (dest) dest[len] = 0;
    }
    else if (len == cap)
    {
        *status = U_STRING_NOT_TERMINATED_WARNING;
    }
    else
    {
        *status = U_BUFFER_OVERFLOW_ERROR;
    }
    return len;
}

/***********************************************************************
 * Core / version / UTF-8 & UTF-16 string helpers
 */

void __cdecl u_init( UErrorCode *status )
{
    struct icu_status_params params = { 0 };

    if (!status || U_FAILURE(*status)) return;
    params.status = *status;
    if (!icu_unix_call( unix_icu_init, &params, status )) return;
    *status = params.status;
}

void __cdecl u_cleanup(void)
{
}

const char * __cdecl u_errorName( UErrorCode code )
{
    switch (code)
    {
    case U_USING_FALLBACK_WARNING:        return "U_USING_FALLBACK_WARNING";
    case U_USING_DEFAULT_WARNING:         return "U_USING_DEFAULT_WARNING";
    case U_SAFECLONE_ALLOCATED_WARNING:   return "U_SAFECLONE_ALLOCATED_WARNING";
    case U_STATE_OLD_WARNING:             return "U_STATE_OLD_WARNING";
    case U_STRING_NOT_TERMINATED_WARNING: return "U_STRING_NOT_TERMINATED_WARNING";
    case U_SORT_KEY_TOO_SHORT_WARNING:    return "U_SORT_KEY_TOO_SHORT_WARNING";
    case U_AMBIGUOUS_ALIAS_WARNING:       return "U_AMBIGUOUS_ALIAS_WARNING";
    case U_DIFFERENT_UCA_VERSION:         return "U_DIFFERENT_UCA_VERSION";
    case U_PLUGIN_CHANGED_LEVEL_WARNING:  return "U_PLUGIN_CHANGED_LEVEL_WARNING";
    case U_ZERO_ERROR:                    return "U_ZERO_ERROR";
    case U_ILLEGAL_ARGUMENT_ERROR:        return "U_ILLEGAL_ARGUMENT_ERROR";
    case U_MISSING_RESOURCE_ERROR:        return "U_MISSING_RESOURCE_ERROR";
    case U_INVALID_FORMAT_ERROR:          return "U_INVALID_FORMAT_ERROR";
    case U_FILE_ACCESS_ERROR:             return "U_FILE_ACCESS_ERROR";
    case U_INTERNAL_PROGRAM_ERROR:        return "U_INTERNAL_PROGRAM_ERROR";
    case U_MESSAGE_PARSE_ERROR:           return "U_MESSAGE_PARSE_ERROR";
    case U_MEMORY_ALLOCATION_ERROR:       return "U_MEMORY_ALLOCATION_ERROR";
    case U_INDEX_OUTOFBOUNDS_ERROR:       return "U_INDEX_OUTOFBOUNDS_ERROR";
    case U_PARSE_ERROR:                   return "U_PARSE_ERROR";
    case U_INVALID_CHAR_FOUND:            return "U_INVALID_CHAR_FOUND";
    case U_TRUNCATED_CHAR_FOUND:          return "U_TRUNCATED_CHAR_FOUND";
    case U_ILLEGAL_CHAR_FOUND:            return "U_ILLEGAL_CHAR_FOUND";
    case U_INVALID_TABLE_FORMAT:          return "U_INVALID_TABLE_FORMAT";
    case U_INVALID_TABLE_FILE:            return "U_INVALID_TABLE_FILE";
    case U_BUFFER_OVERFLOW_ERROR:         return "U_BUFFER_OVERFLOW_ERROR";
    case U_UNSUPPORTED_ERROR:             return "U_UNSUPPORTED_ERROR";
    case U_RESOURCE_TYPE_MISMATCH:        return "U_RESOURCE_TYPE_MISMATCH";
    case U_INVALID_STATE_ERROR:           return "U_INVALID_STATE_ERROR";
    default:                              return "[BOGUS UErrorCode]";
    }
}

void __cdecl u_getVersion( UVersionInfo versionArray )
{
    struct icu_version_params params = { 0 };

    if (!versionArray) return;
    memset( versionArray, 0, U_MAX_VERSION_LENGTH );
    params.version = guest_addr( versionArray );
    params.which = 0;
    icu_unix_call( unix_icu_version, &params, NULL );
}

void __cdecl u_getUnicodeVersion( UVersionInfo versionArray )
{
    struct icu_version_params params = { 0 };

    if (!versionArray) return;
    memset( versionArray, 0, U_MAX_VERSION_LENGTH );
    params.version = guest_addr( versionArray );
    params.which = 1;
    icu_unix_call( unix_icu_version, &params, NULL );
}

void __cdecl u_getDataVersion( UVersionInfo dataVersionFillin, UErrorCode *status )
{
    struct icu_version_params params = { 0 };

    if (!status || U_FAILURE(*status)) return;
    if (!dataVersionFillin)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    memset( dataVersionFillin, 0, U_MAX_VERSION_LENGTH );
    params.version = guest_addr( dataVersionFillin );
    params.which = 2;
    params.status = *status;
    if (!icu_unix_call( unix_icu_version, &params, status )) return;
    *status = params.status;
}

void __cdecl u_versionFromString( UVersionInfo versionArray, const char *versionString )
{
    unsigned int i = 0;
    const char *p = versionString;

    if (!versionArray) return;
    memset( versionArray, 0, U_MAX_VERSION_LENGTH );
    if (!p) return;
    while (*p && i < U_MAX_VERSION_LENGTH)
    {
        char *end = NULL;
        unsigned long v = strtoul( p, &end, 10 );
        if (end == p) break;
        versionArray[i++] = (uint8_t)(v & 0xff);
        if (*end != '.') break;
        p = end + 1;
    }
}

void __cdecl u_versionToString( const UVersionInfo versionArray, char *versionString )
{
    unsigned int len = U_MAX_VERSION_LENGTH;

    if (!versionString) return;
    if (!versionArray)
    {
        versionString[0] = 0;
        return;
    }
    while (len > 2 && versionArray[len - 1] == 0) len--;
    if (len == 2)
        sprintf( versionString, "%u.%u", versionArray[0], versionArray[1] );
    else if (len == 3)
        sprintf( versionString, "%u.%u.%u", versionArray[0], versionArray[1], versionArray[2] );
    else
        sprintf( versionString, "%u.%u.%u.%u", versionArray[0], versionArray[1], versionArray[2], versionArray[3] );
}

int32_t __cdecl u_strlen( const UChar *s )
{
    const UChar *p = s;
    while (*p) p++;
    return (int32_t)(p - s);
}

UChar * __cdecl u_strcpy( UChar *dst, const UChar *src )
{
    UChar *d = dst;
    while ((*d++ = *src++)) {}
    return dst;
}

UChar * __cdecl u_strncpy( UChar *dst, const UChar *src, int32_t n )
{
    int32_t i = 0;
    for (; i < n && src[i]; i++) dst[i] = src[i];
    for (; i < n; i++) dst[i] = 0;
    return dst;
}

UChar * __cdecl u_strcat( UChar *dst, const UChar *src )
{
    u_strcpy( dst + u_strlen( dst ), src );
    return dst;
}

UChar * __cdecl u_strncat( UChar *dst, const UChar *src, int32_t n )
{
    if (n > 0)
    {
        UChar *d = dst + u_strlen( dst );
        while (n-- > 0 && *src) *d++ = *src++;
        *d = 0;
    }
    return dst;
}

int32_t __cdecl u_strcmp( const UChar *s1, const UChar *s2 )
{
    while (*s1 && *s1 == *s2) { s1++; s2++; }
    return (int32_t)*s1 - (int32_t)*s2;
}

int32_t __cdecl u_strncmp( const UChar *s1, const UChar *s2, int32_t n )
{
    for (; n > 0; n--, s1++, s2++)
    {
        if (*s1 != *s2 || !*s1)
            return (int32_t)*s1 - (int32_t)*s2;
    }
    return 0;
}

UChar * __cdecl u_strchr( const UChar *s, UChar c )
{
    for (;; s++)
    {
        if (*s == c) return (UChar *)s;
        if (!*s) return NULL;
    }
}

UChar * __cdecl u_strrchr( const UChar *s, UChar c )
{
    const UChar *found = NULL;
    for (;; s++)
    {
        if (*s == c) found = s;
        if (!*s) return (UChar *)found;
    }
}

int32_t __cdecl u_memcmp( const UChar *buf1, const UChar *buf2, int32_t count )
{
    for (int32_t i = 0; i < count; i++)
        if (buf1[i] != buf2[i]) return (int32_t)buf1[i] - (int32_t)buf2[i];
    return 0;
}

UChar * __cdecl u_memcpy( UChar *dest, const UChar *src, int32_t count )
{
    if (count > 0) memcpy( dest, src, (size_t)count * sizeof(UChar) );
    return dest;
}

UChar * __cdecl u_memmove( UChar *dest, const UChar *src, int32_t count )
{
    if (count > 0) memmove( dest, src, (size_t)count * sizeof(UChar) );
    return dest;
}

UChar * __cdecl u_memset( UChar *dest, UChar c, int32_t count )
{
    for (int32_t i = 0; i < count; i++) dest[i] = c;
    return dest;
}

UChar * __cdecl u_memchr( const UChar *s, UChar c, int32_t count )
{
    for (int32_t i = 0; i < count; i++)
        if (s[i] == c) return (UChar *)(s + i);
    return NULL;
}

void __cdecl u_UCharsToChars( const UChar *us, char *cs, int32_t length )
{
    for (int32_t i = 0; i < length; i++) cs[i] = (char)(uint8_t)us[i];
}

void __cdecl u_charsToUChars( const char *cs, UChar *us, int32_t length )
{
    for (int32_t i = 0; i < length; i++) us[i] = (uint8_t)cs[i];
}

char * __cdecl u_austrcpy( char *s1, const UChar *ucs2 )
{
    char *d = s1;
    while ((*d++ = (char)(uint8_t)*ucs2++)) {}
    return s1;
}

char * __cdecl u_austrncpy( char *s1, const UChar *ucs2, int32_t n )
{
    int32_t i = 0;
    for (; i < n && ucs2[i]; i++) s1[i] = (char)(uint8_t)ucs2[i];
    for (; i < n; i++) s1[i] = 0;
    return s1;
}

UChar * __cdecl u_uastrcpy( UChar *ucs1, const char *s2 )
{
    UChar *d = ucs1;
    while ((*d++ = (uint8_t)*s2++)) {}
    return ucs1;
}

UChar * __cdecl u_uastrncpy( UChar *ucs1, const char *s2, int32_t n )
{
    int32_t i = 0;
    for (; i < n && s2[i]; i++) ucs1[i] = (uint8_t)s2[i];
    for (; i < n; i++) ucs1[i] = 0;
    return ucs1;
}

char * __cdecl u_strToUTF8( char *dest, int32_t destCapacity, int32_t *pDestLength,
                            const UChar *pSrc, int32_t srcLength, UErrorCode *pErrorCode )
{
    struct icu_str_utf8_params params = { 0 };

    if (!pErrorCode || U_FAILURE(*pErrorCode)) return NULL;
    params.dest = guest_addr( dest );
    params.dest_len = guest_addr( pDestLength );
    params.src = guest_addr( pSrc );
    params.dest_cap = destCapacity;
    params.src_len = srcLength;
    params.status = *pErrorCode;
    if (!icu_unix_call( unix_icu_str_to_utf8, &params, pErrorCode )) return NULL;
    *pErrorCode = params.status;
    return U_SUCCESS(*pErrorCode) ? dest : NULL;
}

UChar * __cdecl u_strFromUTF8( UChar *dest, int32_t destCapacity, int32_t *pDestLength,
                               const char *src, int32_t srcLength, UErrorCode *pErrorCode )
{
    struct icu_str_utf8_params params = { 0 };

    if (!pErrorCode || U_FAILURE(*pErrorCode)) return NULL;
    params.dest = guest_addr( dest );
    params.dest_len = guest_addr( pDestLength );
    params.src = guest_addr( src );
    params.dest_cap = destCapacity;
    params.src_len = srcLength;
    params.status = *pErrorCode;
    if (!icu_unix_call( unix_icu_str_from_utf8, &params, pErrorCode )) return NULL;
    *pErrorCode = params.status;
    return U_SUCCESS(*pErrorCode) ? dest : NULL;
}

WCHAR * __cdecl u_strToWCS( WCHAR *dest, int32_t destCapacity, int32_t *pDestLength,
                            const UChar *src, int32_t srcLength, UErrorCode *pErrorCode )
{
    int32_t len;

    if (!pErrorCode || U_FAILURE(*pErrorCode)) return NULL;
    if ((!src && srcLength != 0) || destCapacity < 0 || (destCapacity > 0 && !dest) || srcLength < -1)
    {
        *pErrorCode = U_ILLEGAL_ARGUMENT_ERROR;
        return NULL;
    }
    len = (srcLength < 0) ? u_strlen( src ) : srcLength;
    if (pDestLength) *pDestLength = len;
    if (dest && len > 0 && len <= destCapacity)
        memcpy( dest, src, (size_t)len * sizeof(WCHAR) );
    terminate_uchars( (UChar *)dest, destCapacity, len, pErrorCode );
    return U_SUCCESS(*pErrorCode) ? dest : NULL;
}

UChar * __cdecl u_strFromWCS( UChar *dest, int32_t destCapacity, int32_t *pDestLength,
                              const WCHAR *src, int32_t srcLength, UErrorCode *pErrorCode )
{
    return (UChar *)u_strToWCS( (WCHAR *)dest, destCapacity, pDestLength,
                                (const UChar *)src, srcLength, pErrorCode );
}

/***********************************************************************
 * UEnumeration API
 */

static UEnumeration *wrap_host_enum( UINT64 host_handle, UErrorCode *status )
{
    UEnumeration *en;

    if (!host_handle) return NULL;
    en = calloc( 1, sizeof(*en) );
    if (!en)
    {
        struct icu_uenum_params close_params = { 0 };
        close_params.handle = host_handle;
        WINE_UNIX_CALL( unix_icu_uenum_close, &close_params );
        if (status) *status = U_MEMORY_ALLOCATION_ERROR;
        return NULL;
    }
    en->host = host_handle;
    en->ucap = 128;
    en->ubuf = malloc( (size_t)en->ucap * sizeof(UChar) );
    en->ccap = 128;
    en->cbuf = malloc( (size_t)en->ccap );
    if (!en->ubuf || !en->cbuf)
    {
        uenum_close( en );
        if (status) *status = U_MEMORY_ALLOCATION_ERROR;
        return NULL;
    }
    return en;
}

void __cdecl uenum_close( UEnumeration *en )
{
    struct icu_uenum_params params = { 0 };

    if (!en) return;
    if (en->host && unix_ready)
    {
        params.handle = en->host;
        WINE_UNIX_CALL( unix_icu_uenum_close, &params );
    }
    free( en->ubuf );
    free( en->cbuf );
    free( en );
}

int32_t __cdecl uenum_count( UEnumeration *en, UErrorCode *status )
{
    struct icu_uenum_params params = { 0 };

    if (!status || U_FAILURE(*status)) return -1;
    if (!en || !en->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return -1;
    }
    params.handle = en->host;
    params.status = *status;
    if (!icu_unix_call( unix_icu_uenum_count, &params, status )) return -1;
    *status = params.status;
    return params.count;
}

void __cdecl uenum_reset( UEnumeration *en, UErrorCode *status )
{
    struct icu_uenum_params params = { 0 };

    if (!status || U_FAILURE(*status)) return;
    if (!en || !en->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    params.handle = en->host;
    params.status = *status;
    if (!icu_unix_call( unix_icu_uenum_reset, &params, status )) return;
    *status = params.status;
}

const UChar * __cdecl uenum_unext( UEnumeration *en, int32_t *resultLength, UErrorCode *status )
{
    struct icu_uenum_params params = { 0 };

    if (!status || U_FAILURE(*status)) return NULL;
    if (!en || !en->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return NULL;
    }
    for (;;)
    {
        memset( &params, 0, sizeof(params) );
        params.handle = en->host;
        params.buf = guest_addr( en->ubuf );
        params.buf_cap = en->ucap;
        params.status = *status;
        if (!icu_unix_call( unix_icu_uenum_unext, &params, status )) return NULL;
        if (!params.need_grow) break;
        {
            INT32 new_cap = params.out_len + 16;
            UChar * grown = realloc( en->ubuf, (size_t)new_cap * sizeof(UChar) );
            if (!grown)
            {
                *status = U_MEMORY_ALLOCATION_ERROR;
                return NULL;
            }
            en->ubuf = grown;
            en->ucap = new_cap;
        }
    }
    *status = params.status;
    if (resultLength) *resultLength = params.out_len;
    return (U_SUCCESS(*status) && params.has_str) ? en->ubuf : NULL;
}

const char * __cdecl uenum_next( UEnumeration *en, int32_t *resultLength, UErrorCode *status )
{
    struct icu_uenum_params params = { 0 };

    if (!status || U_FAILURE(*status)) return NULL;
    if (!en || !en->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return NULL;
    }
    for (;;)
    {
        memset( &params, 0, sizeof(params) );
        params.handle = en->host;
        params.buf = guest_addr( en->cbuf );
        params.buf_cap = en->ccap;
        params.status = *status;
        if (!icu_unix_call( unix_icu_uenum_next, &params, status )) return NULL;
        if (!params.need_grow) break;
        {
            INT32 new_cap = params.out_len + 16;
            char *grown = realloc( en->cbuf, (size_t)new_cap );
            if (!grown)
            {
                *status = U_MEMORY_ALLOCATION_ERROR;
                return NULL;
            }
            en->cbuf = grown;
            en->ccap = new_cap;
        }
    }
    *status = params.status;
    if (resultLength) *resultLength = params.out_len;
    return (U_SUCCESS(*status) && params.has_str) ? en->cbuf : NULL;
}

/***********************************************************************
 * UCalendar & TimeZone API
 */

static BOOL WINAPI init_tzdata_ver_once( INIT_ONCE *once, void *param, void **ctx )
{
    struct icu_tzdata_version_params params = { 0 };

    params.buf = guest_addr( tzdata_ver_buf );
    params.cap = sizeof(tzdata_ver_buf);
    params.status = U_ZERO_ERROR;
    if (unix_ready && !WINE_UNIX_CALL( unix_icu_get_tzdata_version, &params ) &&
        U_SUCCESS(params.status) && tzdata_ver_buf[0])
    {
        tzdata_ver_ok = TRUE;
    }
    return TRUE;
}

const char * __cdecl ucal_getTZDataVersion( UErrorCode *status )
{
    if (!status || U_FAILURE(*status)) return NULL;
    InitOnceExecuteOnce( &tzdata_ver_once, init_tzdata_ver_once, NULL, NULL );
    if (!tzdata_ver_ok)
    {
        *status = unix_ready ? U_MISSING_RESOURCE_ERROR : U_UNSUPPORTED_ERROR;
        return NULL;
    }
    return tzdata_ver_buf;
}

int32_t __cdecl ucal_getDefaultTimeZone( UChar *result, int32_t resultCapacity, UErrorCode *ec )
{
    struct icu_default_tz_params params = { 0 };

    if (!ec || U_FAILURE(*ec)) return 0;
    params.result = guest_addr( result );
    params.result_cap = resultCapacity;
    params.status = *ec;
    params.op = 0;
    if (!icu_unix_call( unix_icu_default_tz, &params, ec )) return 0;
    *ec = params.status;
    return params.ret;
}

int32_t __cdecl ucal_getHostTimeZone( UChar *result, int32_t resultCapacity, UErrorCode *ec )
{
    struct icu_default_tz_params params = { 0 };

    if (!ec || U_FAILURE(*ec)) return 0;
    params.result = guest_addr( result );
    params.result_cap = resultCapacity;
    params.status = *ec;
    params.op = 1;
    if (!icu_unix_call( unix_icu_default_tz, &params, ec )) return 0;
    *ec = params.status;
    return params.ret;
}

void __cdecl ucal_setDefaultTimeZone( const UChar *zoneID, UErrorCode *ec )
{
    struct icu_default_tz_params params = { 0 };

    if (!ec || U_FAILURE(*ec)) return;
    params.result = guest_addr( zoneID );
    params.status = *ec;
    params.op = 2;
    if (!icu_unix_call( unix_icu_default_tz, &params, ec )) return;
    *ec = params.status;
}

int32_t __cdecl ucal_getCanonicalTimeZoneID( const UChar *id, int32_t len, UChar *result,
                                             int32_t resultCapacity, UBool *isSystemID, UErrorCode *status )
{
    struct icu_canonical_tz_params params = { 0 };

    if (!status || U_FAILURE(*status)) return 0;
    params.id = guest_addr( id );
    params.id_len = len;
    params.result = guest_addr( result );
    params.result_cap = resultCapacity;
    params.is_system = isSystemID ? 0 : -1;
    params.status = *status;
    if (!icu_unix_call( unix_icu_canonical_tz, &params, status )) return 0;
    *status = params.status;
    if (isSystemID && U_SUCCESS(*status)) *isSystemID = (UBool)params.is_system;
    return params.ret;
}

int32_t __cdecl ucal_getTimeZoneIDForWindowsID( const UChar *winid, int32_t len, const char *region,
                                                UChar *id, int32_t idCapacity, UErrorCode *status )
{
    struct icu_win_tz_params params = { 0 };

    if (!status || U_FAILURE(*status)) return 0;
    params.id = guest_addr( winid );
    params.region = guest_addr( region );
    params.result = guest_addr( id );
    params.id_len = len;
    params.result_cap = idCapacity;
    params.to_windows = 0;
    params.status = *status;
    if (!icu_unix_call( unix_icu_win_tz, &params, status )) return 0;
    *status = params.status;
    return params.ret;
}

int32_t __cdecl ucal_getWindowsTimeZoneID( const UChar *id, int32_t len, UChar *winid,
                                           int32_t winidCapacity, UErrorCode *status )
{
    struct icu_win_tz_params params = { 0 };

    if (!status || U_FAILURE(*status)) return 0;
    params.id = guest_addr( id );
    params.result = guest_addr( winid );
    params.id_len = len;
    params.result_cap = winidCapacity;
    params.to_windows = 1;
    params.status = *status;
    if (!icu_unix_call( unix_icu_win_tz, &params, status )) return 0;
    *status = params.status;
    return params.ret;
}

UEnumeration * __cdecl ucal_openTimeZoneIDEnumeration( USystemTimeZoneType zoneType, const char *region,
                                                       const int32_t *rawOffset, UErrorCode *ec )
{
    struct icu_open_tz_enum_params params = { 0 };

    if (!ec || U_FAILURE(*ec)) return NULL;
    params.region = guest_addr( region );
    params.zone_type = (INT32)zoneType;
    params.has_offset = rawOffset != NULL;
    params.raw_offset = rawOffset ? *rawOffset : 0;
    params.status = *ec;
    if (!icu_unix_call( unix_icu_open_tz_enum, &params, ec )) return NULL;
    *ec = params.status;
    if (U_FAILURE(*ec) || !params.handle) return NULL;
    return wrap_host_enum( params.handle, ec );
}

UEnumeration * __cdecl ucal_openTimeZones( UErrorCode *ec )
{
    struct icu_open_tz_enum_params params = { 0 };

    if (!ec || U_FAILURE(*ec)) return NULL;
    params.zone_type = -1;
    params.status = *ec;
    if (!icu_unix_call( unix_icu_open_tz_enum, &params, ec )) return NULL;
    *ec = params.status;
    if (U_FAILURE(*ec) || !params.handle) return NULL;
    return wrap_host_enum( params.handle, ec );
}

UEnumeration * __cdecl ucal_openCountryTimeZones( const char *country, UErrorCode *ec )
{
    struct icu_open_tz_enum_params params = { 0 };

    if (!ec || U_FAILURE(*ec)) return NULL;
    params.region = guest_addr( country );
    params.zone_type = -2;
    params.status = *ec;
    if (!icu_unix_call( unix_icu_open_tz_enum, &params, ec )) return NULL;
    *ec = params.status;
    if (U_FAILURE(*ec) || !params.handle) return NULL;
    return wrap_host_enum( params.handle, ec );
}

UCalendar * __cdecl ucal_open( const UChar *zoneID, int32_t len, const char *locale,
                               UCalendarType caltype, UErrorCode *status )
{
    struct icu_ucal_open_params params = { 0 };
    struct icu_cal *cal;

    if (!status || U_FAILURE(*status)) return NULL;
    params.zone_id = guest_addr( zoneID );
    params.locale = guest_addr( locale );
    params.zone_len = len;
    params.cal_type = (INT32)caltype;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_open, &params, status )) return NULL;
    *status = params.status;
    if (U_FAILURE(*status) || !params.handle) return NULL;

    cal = malloc( sizeof(*cal) );
    if (!cal)
    {
        struct icu_ucal_close_params close_params = { params.handle };
        WINE_UNIX_CALL( unix_icu_ucal_close, &close_params );
        *status = U_MEMORY_ALLOCATION_ERROR;
        return NULL;
    }
    cal->host = params.handle;
    return (UCalendar *)cal;
}

UCalendar * __cdecl ucal_clone( const UCalendar *cal, UErrorCode *status )
{
    const struct icu_cal *src = (const struct icu_cal *)cal;
    struct icu_ucal_clone_params params = { 0 };
    struct icu_cal *dst;

    if (!status || U_FAILURE(*status)) return NULL;
    if (!src || !src->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return NULL;
    }
    params.handle = src->host;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_clone, &params, status )) return NULL;
    *status = params.status;
    if (U_FAILURE(*status) || !params.out_handle) return NULL;

    dst = malloc( sizeof(*dst) );
    if (!dst)
    {
        struct icu_ucal_close_params close_params = { params.out_handle };
        WINE_UNIX_CALL( unix_icu_ucal_close, &close_params );
        *status = U_MEMORY_ALLOCATION_ERROR;
        return NULL;
    }
    dst->host = params.out_handle;
    return (UCalendar *)dst;
}

void __cdecl ucal_close( UCalendar *cal )
{
    struct icu_cal *c = (struct icu_cal *)cal;

    if (!c) return;
    if (c->host && unix_ready)
    {
        struct icu_ucal_close_params params = { c->host };
        WINE_UNIX_CALL( unix_icu_ucal_close, &params );
    }
    free( c );
}

UDate __cdecl ucal_getNow(void)
{
    struct icu_ucal_millis_params params = { 0 };

    params.op = 2;
    if (!icu_unix_call( unix_icu_ucal_millis, &params, NULL )) return 0.0;
    return params.millis;
}

UDate __cdecl ucal_getMillis( const UCalendar *cal, UErrorCode *status )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_millis_params params = { 0 };

    if (!status || U_FAILURE(*status)) return 0.0;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return 0.0;
    }
    params.handle = c->host;
    params.op = 0;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_millis, &params, status )) return 0.0;
    *status = params.status;
    return params.millis;
}

void __cdecl ucal_setMillis( UCalendar *cal, UDate dateTime, UErrorCode *status )
{
    struct icu_cal *c = (struct icu_cal *)cal;
    struct icu_ucal_millis_params params = { 0 };

    if (!status || U_FAILURE(*status)) return;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    params.handle = c->host;
    params.millis = dateTime;
    params.op = 1;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_millis, &params, status )) return;
    *status = params.status;
}

UDate __cdecl ucal_getGregorianChange( const UCalendar *cal, UErrorCode *pErrorCode )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_millis_params params = { 0 };

    if (!pErrorCode || U_FAILURE(*pErrorCode)) return 0.0;
    if (!c || !c->host)
    {
        *pErrorCode = U_ILLEGAL_ARGUMENT_ERROR;
        return 0.0;
    }
    params.handle = c->host;
    params.op = 3;
    params.status = *pErrorCode;
    if (!icu_unix_call( unix_icu_ucal_millis, &params, pErrorCode )) return 0.0;
    *pErrorCode = params.status;
    return params.millis;
}

void __cdecl ucal_setGregorianChange( UCalendar *cal, UDate date, UErrorCode *pErrorCode )
{
    struct icu_cal *c = (struct icu_cal *)cal;
    struct icu_ucal_millis_params params = { 0 };

    if (!pErrorCode || U_FAILURE(*pErrorCode)) return;
    if (!c || !c->host)
    {
        *pErrorCode = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    params.handle = c->host;
    params.millis = date;
    params.op = 4;
    params.status = *pErrorCode;
    if (!icu_unix_call( unix_icu_ucal_millis, &params, pErrorCode )) return;
    *pErrorCode = params.status;
}

UBool __cdecl ucal_isWeekend( const UCalendar *cal, UDate date, UErrorCode *status )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_millis_params params = { 0 };

    if (!status || U_FAILURE(*status)) return 0;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return 0;
    }
    params.handle = c->host;
    params.millis = date;
    params.op = 5;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_millis, &params, status )) return 0;
    *status = params.status;
    return (UBool)params.ret;
}

int32_t __cdecl ucal_getFieldDifference( UCalendar *cal, UDate target, UCalendarDateFields field, UErrorCode *status )
{
    struct icu_cal *c = (struct icu_cal *)cal;
    struct icu_ucal_millis_params params = { 0 };

    if (!status || U_FAILURE(*status)) return 0;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return 0;
    }
    params.handle = c->host;
    params.millis = target;
    params.op = 6;
    params.field = (INT32)field;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_millis, &params, status )) return 0;
    *status = params.status;
    return params.ret;
}

int32_t __cdecl ucal_get( const UCalendar *cal, UCalendarDateFields field, UErrorCode *status )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_field_params params = { 0 };

    if (!status || U_FAILURE(*status)) return 0;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return 0;
    }
    params.handle = c->host;
    params.op = 0;
    params.field = (INT32)field;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_field, &params, status )) return 0;
    *status = params.status;
    return params.ret;
}

void __cdecl ucal_set( UCalendar *cal, UCalendarDateFields field, int32_t value )
{
    struct icu_cal *c = (struct icu_cal *)cal;
    struct icu_ucal_field_params params = { 0 };

    if (!c || !c->host) return;
    params.handle = c->host;
    params.op = 1;
    params.field = (INT32)field;
    params.value = value;
    icu_unix_call( unix_icu_ucal_field, &params, NULL );
}

void __cdecl ucal_add( UCalendar *cal, UCalendarDateFields field, int32_t amount, UErrorCode *status )
{
    struct icu_cal *c = (struct icu_cal *)cal;
    struct icu_ucal_field_params params = { 0 };

    if (!status || U_FAILURE(*status)) return;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    params.handle = c->host;
    params.op = 2;
    params.field = (INT32)field;
    params.value = amount;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_field, &params, status )) return;
    *status = params.status;
}

void __cdecl ucal_roll( UCalendar *cal, UCalendarDateFields field, int32_t amount, UErrorCode *status )
{
    struct icu_cal *c = (struct icu_cal *)cal;
    struct icu_ucal_field_params params = { 0 };

    if (!status || U_FAILURE(*status)) return;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    params.handle = c->host;
    params.op = 3;
    params.field = (INT32)field;
    params.value = amount;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_field, &params, status )) return;
    *status = params.status;
}

void __cdecl ucal_clear( UCalendar *calendar )
{
    struct icu_cal *c = (struct icu_cal *)calendar;
    struct icu_ucal_field_params params = { 0 };

    if (!c || !c->host) return;
    params.handle = c->host;
    params.op = 4;
    icu_unix_call( unix_icu_ucal_field, &params, NULL );
}

void __cdecl ucal_clearField( UCalendar *cal, UCalendarDateFields field )
{
    struct icu_cal *c = (struct icu_cal *)cal;
    struct icu_ucal_field_params params = { 0 };

    if (!c || !c->host) return;
    params.handle = c->host;
    params.op = 5;
    params.field = (INT32)field;
    icu_unix_call( unix_icu_ucal_field, &params, NULL );
}

UBool __cdecl ucal_isSet( const UCalendar *cal, UCalendarDateFields field )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_field_params params = { 0 };

    if (!c || !c->host) return 0;
    params.handle = c->host;
    params.op = 6;
    params.field = (INT32)field;
    if (!icu_unix_call( unix_icu_ucal_field, &params, NULL )) return 0;
    return (UBool)params.ret;
}

int32_t __cdecl ucal_getAttribute( const UCalendar *cal, UCalendarAttribute attr )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_field_params params = { 0 };

    if (!c || !c->host) return -1;
    params.handle = c->host;
    params.op = 7;
    params.field = (INT32)attr;
    if (!icu_unix_call( unix_icu_ucal_field, &params, NULL )) return -1;
    return params.ret;
}

void __cdecl ucal_setAttribute( UCalendar *cal, UCalendarAttribute attr, int32_t newValue )
{
    struct icu_cal *c = (struct icu_cal *)cal;
    struct icu_ucal_field_params params = { 0 };

    if (!c || !c->host) return;
    params.handle = c->host;
    params.op = 8;
    params.field = (INT32)attr;
    params.value = newValue;
    icu_unix_call( unix_icu_ucal_field, &params, NULL );
}

int32_t __cdecl ucal_getLimit( const UCalendar *cal, UCalendarDateFields field,
                               UCalendarLimitType type, UErrorCode *status )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_field_params params = { 0 };

    if (!status || U_FAILURE(*status)) return -1;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return -1;
    }
    params.handle = c->host;
    params.op = 9;
    params.field = (INT32)field;
    params.value = (INT32)type;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_field, &params, status )) return -1;
    *status = params.status;
    return params.ret;
}

UBool __cdecl ucal_inDaylightTime( const UCalendar *cal, UErrorCode *status )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_field_params params = { 0 };

    if (!status || U_FAILURE(*status)) return 0;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return 0;
    }
    params.handle = c->host;
    params.op = 10;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_field, &params, status )) return 0;
    *status = params.status;
    return (UBool)params.ret;
}

UBool __cdecl ucal_equivalentTo( const UCalendar *cal1, const UCalendar *cal2 )
{
    const struct icu_cal *c1 = (const struct icu_cal *)cal1;
    const struct icu_cal *c2 = (const struct icu_cal *)cal2;
    struct icu_ucal_field_params params = { 0 };

    if (!c1 || !c2 || !c1->host || !c2->host) return c1 == c2;
    params.handle = c1->host;
    params.other = c2->host;
    params.op = 11;
    if (!icu_unix_call( unix_icu_ucal_field, &params, NULL )) return 0;
    return (UBool)params.ret;
}

void __cdecl ucal_setDate( UCalendar *cal, int32_t year, int32_t month, int32_t date, UErrorCode *status )
{
    struct icu_cal *c = (struct icu_cal *)cal;
    struct icu_ucal_datetime_params params = { 0 };

    if (!status || U_FAILURE(*status)) return;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    params.handle = c->host;
    params.year = year;
    params.month = month;
    params.date = date;
    params.has_time = 0;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_datetime, &params, status )) return;
    *status = params.status;
}

void __cdecl ucal_setDateTime( UCalendar *cal, int32_t year, int32_t month, int32_t date,
                               int32_t hour, int32_t minute, int32_t second, UErrorCode *status )
{
    struct icu_cal *c = (struct icu_cal *)cal;
    struct icu_ucal_datetime_params params = { 0 };

    if (!status || U_FAILURE(*status)) return;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    params.handle = c->host;
    params.year = year;
    params.month = month;
    params.date = date;
    params.hour = hour;
    params.minute = minute;
    params.second = second;
    params.has_time = 1;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_datetime, &params, status )) return;
    *status = params.status;
}

int32_t __cdecl ucal_getTimeZoneDisplayName( const UCalendar *cal, UCalendarDisplayNameType type,
                                             const char *locale, UChar *result,
                                             int32_t resultLength, UErrorCode *status )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_tz_display_params params = { 0 };

    if (!status || U_FAILURE(*status)) return 0;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return 0;
    }
    params.handle = c->host;
    params.locale = guest_addr( locale );
    params.result = guest_addr( result );
    params.display_type = (INT32)type;
    params.result_cap = resultLength;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_tz_display, &params, status )) return 0;
    *status = params.status;
    return params.ret;
}

int32_t __cdecl ucal_getTimeZoneID( const UCalendar *cal, UChar *result,
                                    int32_t resultLength, UErrorCode *status )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_tz_id_params params = { 0 };

    if (!status || U_FAILURE(*status)) return 0;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return 0;
    }
    params.handle = c->host;
    params.buf = guest_addr( result );
    params.len = resultLength;
    params.op = 0;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_tz_id, &params, status )) return 0;
    *status = params.status;
    return params.ret;
}

void __cdecl ucal_setTimeZone( UCalendar *cal, const UChar *zoneID, int32_t len, UErrorCode *status )
{
    struct icu_cal *c = (struct icu_cal *)cal;
    struct icu_ucal_tz_id_params params = { 0 };

    if (!status || U_FAILURE(*status)) return;
    if (!c || !c->host)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    params.handle = c->host;
    params.buf = guest_addr( zoneID );
    params.len = len;
    params.op = 1;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_tz_id, &params, status )) return;
    *status = params.status;
}

int32_t __cdecl ucal_getDSTSavings( const UChar *zoneID, UErrorCode *ec )
{
    struct icu_ucal_tz_id_params params = { 0 };

    if (!ec || U_FAILURE(*ec)) return 0;
    params.buf = guest_addr( zoneID );
    params.op = 2;
    params.status = *ec;
    if (!icu_unix_call( unix_icu_ucal_tz_id, &params, ec )) return 0;
    *ec = params.status;
    return params.ret;
}

UBool __cdecl ucal_getTimeZoneTransitionDate( const UCalendar *cal, UTimeZoneTransitionType type,
                                              UDate *transition, UErrorCode *status )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_transition_params params = { 0 };

    if (!status || U_FAILURE(*status)) return 0;
    if (!c || !c->host || !transition)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return 0;
    }
    params.handle = c->host;
    params.type = (INT32)type;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_transition, &params, status )) return 0;
    *status = params.status;
    if (U_SUCCESS(*status) && params.ret)
        *transition = params.transition;
    return (UBool)params.ret;
}

void __cdecl ucal_getTimeZoneOffsetFromLocal( const UCalendar *cal,
                                              UTimeZoneLocalOption nonExistingTimeOpt,
                                              UTimeZoneLocalOption duplicatedTimeOpt,
                                              int32_t *rawOffset, int32_t *dstOffset, UErrorCode *status )
{
    const struct icu_cal *c = (const struct icu_cal *)cal;
    struct icu_ucal_local_offset_params params = { 0 };

    if (!status || U_FAILURE(*status)) return;
    if (!c || !c->host || !rawOffset || !dstOffset)
    {
        *status = U_ILLEGAL_ARGUMENT_ERROR;
        return;
    }
    params.handle = c->host;
    params.non_existing_opt = (INT32)nonExistingTimeOpt;
    params.duplicated_opt = (INT32)duplicatedTimeOpt;
    params.status = *status;
    if (!icu_unix_call( unix_icu_ucal_local_offset, &params, status )) return;
    *status = params.status;
    if (U_SUCCESS(*status))
    {
        *rawOffset = params.raw_offset;
        *dstOffset = params.dst_offset;
    }
}

/***********************************************************************
 * Locale API
 */

static BOOL WINAPI init_default_loc_once( INIT_ONCE *once, void *param, void **ctx )
{
    struct icu_uloc_params params = { 0 };

    params.out_buf = guest_addr( default_loc_buf );
    params.out_cap = sizeof(default_loc_buf);
    params.op = 0;
    if (unix_ready)
        WINE_UNIX_CALL( unix_icu_uloc, &params );
    return TRUE;
}

const char * __cdecl uloc_getDefault(void)
{
    InitOnceExecuteOnce( &default_loc_once, init_default_loc_once, NULL, NULL );
    return default_loc_buf;
}

static int32_t call_uloc_op( int op, const char *locale, char *out, int32_t cap,
                             int32_t arg, int32_t *parsed_len, UErrorCode *err )
{
    struct icu_uloc_params params = { 0 };

    if (!err || U_FAILURE(*err)) return 0;
    params.locale = guest_addr( locale );
    params.out_buf = guest_addr( out );
    params.out_cap = cap;
    params.op = op;
    params.arg = arg;
    params.status = *err;
    if (!icu_unix_call( unix_icu_uloc, &params, err )) return 0;
    *err = params.status;
    if (parsed_len) *parsed_len = params.parsed_len;
    return params.ret;
}

int32_t __cdecl uloc_canonicalize( const char *localeID, char *name, int32_t nameCapacity, UErrorCode *err )
{
    return call_uloc_op( 1, localeID, name, nameCapacity, 0, NULL, err );
}

int32_t __cdecl uloc_getName( const char *localeID, char *name, int32_t nameCapacity, UErrorCode *err )
{
    return call_uloc_op( 2, localeID, name, nameCapacity, 0, NULL, err );
}

int32_t __cdecl uloc_getBaseName( const char *localeID, char *name, int32_t nameCapacity, UErrorCode *err )
{
    return call_uloc_op( 3, localeID, name, nameCapacity, 0, NULL, err );
}

int32_t __cdecl uloc_getLanguage( const char *localeID, char *language, int32_t languageCapacity, UErrorCode *err )
{
    return call_uloc_op( 4, localeID, language, languageCapacity, 0, NULL, err );
}

int32_t __cdecl uloc_getScript( const char *localeID, char *script, int32_t scriptCapacity, UErrorCode *err )
{
    return call_uloc_op( 5, localeID, script, scriptCapacity, 0, NULL, err );
}

int32_t __cdecl uloc_getCountry( const char *localeID, char *country, int32_t countryCapacity, UErrorCode *err )
{
    return call_uloc_op( 6, localeID, country, countryCapacity, 0, NULL, err );
}

int32_t __cdecl uloc_addLikelySubtags( const char *localeID, char *maximizedLocaleID,
                                       int32_t maximizedLocaleIDCapacity, UErrorCode *err )
{
    return call_uloc_op( 7, localeID, maximizedLocaleID, maximizedLocaleIDCapacity, 0, NULL, err );
}

int32_t __cdecl uloc_minimizeSubtags( const char *localeID, char *minimizedLocaleID,
                                      int32_t minimizedLocaleIDCapacity, UErrorCode *err )
{
    return call_uloc_op( 8, localeID, minimizedLocaleID, minimizedLocaleIDCapacity, 0, NULL, err );
}

int32_t __cdecl uloc_forLanguageTag( const char *langtag, char *localeID, int32_t localeIDCapacity,
                                     int32_t *parsedLength, UErrorCode *status )
{
    return call_uloc_op( 9, langtag, localeID, localeIDCapacity, 0, parsedLength, status );
}

int32_t __cdecl uloc_toLanguageTag( const char *localeID, char *langtag, int32_t langtagCapacity,
                                    UBool strict, UErrorCode *status )
{
    return call_uloc_op( 10, localeID, langtag, langtagCapacity, (int32_t)strict, NULL, status );
}
