/*
 * Unix library interface for icu.dll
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

#ifndef __ICU_UNIXLIB_H
#define __ICU_UNIXLIB_H

#include <stddef.h>
#include <stdint.h>
#include "windef.h"
#include "winternl.h"
#include "wine/unixlib.h"

/*
 * Every parameter block places 64-bit fields (UINT64 / double) first at 8-byte
 * boundaries, followed by 32-bit integers, padded to a multiple of 8 bytes so
 * 32-bit i386 (WoW64) and 64-bit ARM64EC/aarch64 share identical struct sizes
 * and field offsets. Guest pointers are stored in UINT64 fields and translated
 * on the Unix side via ios_wow_host_ptr() for 32-bit callers.
 */

struct icu_status_params
{
    INT32 status;
    INT32 pad;
};
C_ASSERT( sizeof(struct icu_status_params) == 8 );

struct icu_version_params
{
    UINT64 version;     /* uint8_t[4] * */
    INT32  which;       /* 0 = u_getVersion, 1 = u_getUnicodeVersion, 2 = u_getDataVersion */
    INT32  status;
};
C_ASSERT( sizeof(struct icu_version_params) == 16 );

struct icu_str_utf8_params
{
    UINT64 dest;        /* char * (to_utf8) or UChar * (from_utf8) */
    UINT64 dest_len;    /* int32_t * (optional) */
    UINT64 src;         /* const UChar * (to_utf8) or const char * (from_utf8) */
    INT32  dest_cap;
    INT32  src_len;
    INT32  status;
    INT32  pad;
};
C_ASSERT( sizeof(struct icu_str_utf8_params) == 40 );

struct icu_tzdata_version_params
{
    UINT64 buf;         /* char * guest buffer */
    INT32  cap;
    INT32  status;
};
C_ASSERT( sizeof(struct icu_tzdata_version_params) == 16 );

struct icu_default_tz_params
{
    UINT64 result;      /* UChar * (get) or const UChar * (set) */
    INT32  result_cap;
    INT32  status;
    INT32  ret;
    INT32  op;          /* 0 = getDefault, 1 = getHost, 2 = setDefault */
};
C_ASSERT( sizeof(struct icu_default_tz_params) == 24 );

struct icu_canonical_tz_params
{
    UINT64 id;          /* const UChar * */
    UINT64 result;      /* UChar * */
    INT32  id_len;
    INT32  result_cap;
    INT32  is_system;   /* out: UBool (-1 if caller passed NULL) */
    INT32  status;
    INT32  ret;
    INT32  pad;
};
C_ASSERT( sizeof(struct icu_canonical_tz_params) == 40 );

struct icu_win_tz_params
{
    UINT64 id;          /* const UChar * (winid or iana id) */
    UINT64 region;      /* const char * (optional, for getTimeZoneIDForWindowsID) */
    UINT64 result;      /* UChar * */
    INT32  id_len;
    INT32  result_cap;
    INT32  to_windows;  /* 0 = getTimeZoneIDForWindowsID, 1 = getWindowsTimeZoneID */
    INT32  status;
    INT32  ret;
    INT32  pad;
};
C_ASSERT( sizeof(struct icu_win_tz_params) == 48 );

struct icu_open_tz_enum_params
{
    UINT64 region;      /* const char * (optional) */
    UINT64 handle;      /* out: host enum wrapper handle */
    INT32  zone_type;   /* USystemTimeZoneType, or -1 for openTimeZones, -2 for openCountryTimeZones */
    INT32  has_offset;
    INT32  raw_offset;
    INT32  status;
};
C_ASSERT( sizeof(struct icu_open_tz_enum_params) == 32 );

struct icu_uenum_params
{
    UINT64 handle;      /* host enum wrapper handle */
    UINT64 buf;         /* UChar * or char * guest buffer (for unext / next) */
    INT32  buf_cap;     /* capacity in code units (UChar or char) */
    INT32  out_len;     /* out: string length (excluding NUL) */
    INT32  need_grow;   /* out: 1 if buf_cap < out_len + 1 (iterator NOT lost) */
    INT32  has_str;     /* out: 1 if non-NULL element returned, 0 if end */
    INT32  count;       /* out: for uenum_count */
    INT32  status;
};
C_ASSERT( sizeof(struct icu_uenum_params) == 40 );

struct icu_ucal_open_params
{
    UINT64 zone_id;     /* const UChar * (optional) */
    UINT64 locale;      /* const char * (optional) */
    UINT64 handle;      /* out: host UCalendar * */
    INT32  zone_len;
    INT32  cal_type;
    INT32  status;
    INT32  pad;
};
C_ASSERT( sizeof(struct icu_ucal_open_params) == 40 );

struct icu_ucal_clone_params
{
    UINT64 handle;      /* in: const UCalendar * */
    UINT64 out_handle;  /* out: cloned UCalendar * */
    INT32  status;
    INT32  pad;
};
C_ASSERT( sizeof(struct icu_ucal_clone_params) == 24 );

struct icu_ucal_close_params
{
    UINT64 handle;
};
C_ASSERT( sizeof(struct icu_ucal_close_params) == 8 );

struct icu_ucal_millis_params
{
    UINT64 handle;      /* UCalendar * (ignored for op == 2 getNow) */
    double millis;      /* in for setMillis/isWeekend/setGregorianChange/fieldDiff, out for getMillis/getNow/getGregorianChange */
    INT32  op;          /* 0 = getMillis, 1 = setMillis, 2 = getNow, 3 = getGregorianChange, 4 = setGregorianChange, 5 = isWeekend, 6 = getFieldDifference */
    INT32  field;       /* used for op == 6 */
    INT32  ret;         /* used for op == 5 (UBool) or op == 6 (int32_t) */
    INT32  status;
};
C_ASSERT( offsetof(struct icu_ucal_millis_params, millis) == 8 );
C_ASSERT( sizeof(struct icu_ucal_millis_params) == 32 );

struct icu_ucal_field_params
{
    UINT64 handle;
    UINT64 other;       /* for equivalentTo */
    INT32  op;          /* 0 = get, 1 = set, 2 = add, 3 = roll, 4 = clear, 5 = clearField, 6 = isSet, 7 = getAttribute, 8 = setAttribute, 9 = getLimit, 10 = inDaylightTime, 11 = equivalentTo */
    INT32  field;       /* field or attr */
    INT32  value;       /* value, amount, or limit_type */
    INT32  ret;
    INT32  status;
    INT32  pad;
};
C_ASSERT( sizeof(struct icu_ucal_field_params) == 40 );

struct icu_ucal_datetime_params
{
    UINT64 handle;
    INT32  year;
    INT32  month;
    INT32  date;
    INT32  hour;
    INT32  minute;
    INT32  second;
    INT32  has_time;    /* 0 = setDate, 1 = setDateTime */
    INT32  status;
};
C_ASSERT( sizeof(struct icu_ucal_datetime_params) == 40 );

struct icu_ucal_tz_display_params
{
    UINT64 handle;
    UINT64 locale;      /* const char * (optional) */
    UINT64 result;      /* UChar * */
    INT32  display_type;
    INT32  result_cap;
    INT32  ret;
    INT32  status;
};
C_ASSERT( sizeof(struct icu_ucal_tz_display_params) == 40 );

struct icu_ucal_tz_id_params
{
    UINT64 handle;      /* UCalendar * (or NULL for getDSTSavings) */
    UINT64 buf;         /* UChar * (getTimeZoneID) or const UChar * (setTimeZone / getDSTSavings) */
    INT32  len;         /* resultLength or zoneID len */
    INT32  op;          /* 0 = getTimeZoneID, 1 = setTimeZone, 2 = getDSTSavings */
    INT32  ret;
    INT32  status;
};
C_ASSERT( sizeof(struct icu_ucal_tz_id_params) == 32 );

struct icu_ucal_transition_params
{
    UINT64 handle;
    double transition;  /* out: UDate */
    INT32  type;        /* UTimeZoneTransitionType */
    INT32  ret;         /* out: UBool */
    INT32  status;
    INT32  pad;
};
C_ASSERT( offsetof(struct icu_ucal_transition_params, transition) == 8 );
C_ASSERT( sizeof(struct icu_ucal_transition_params) == 32 );

struct icu_ucal_local_offset_params
{
    UINT64 handle;
    INT32  non_existing_opt;
    INT32  duplicated_opt;
    INT32  raw_offset;  /* out */
    INT32  dst_offset;  /* out */
    INT32  status;
    INT32  pad;
};
C_ASSERT( sizeof(struct icu_ucal_local_offset_params) == 32 );

struct icu_uloc_params
{
    UINT64 locale;      /* const char * (in) */
    UINT64 out_buf;     /* char * (out) */
    INT32  out_cap;
    INT32  op;          /* 0 = getDefault, 1 = canonicalize, 2 = getName, 3 = getBaseName, 4 = getLanguage, 5 = getScript, 6 = getCountry, 7 = addLikelySubtags, 8 = minimizeSubtags, 9 = forLanguageTag, 10 = toLanguageTag */
    INT32  arg;         /* strict (toLanguageTag) */
    INT32  parsed_len;  /* out (forLanguageTag) */
    INT32  ret;
    INT32  status;
};
C_ASSERT( sizeof(struct icu_uloc_params) == 40 );

enum icu_unix_funcs
{
    unix_icu_init,
    unix_icu_version,
    unix_icu_str_to_utf8,
    unix_icu_str_from_utf8,
    unix_icu_get_tzdata_version,
    unix_icu_default_tz,
    unix_icu_canonical_tz,
    unix_icu_win_tz,
    unix_icu_open_tz_enum,
    unix_icu_uenum_close,
    unix_icu_uenum_count,
    unix_icu_uenum_reset,
    unix_icu_uenum_unext,
    unix_icu_uenum_next,
    unix_icu_ucal_open,
    unix_icu_ucal_clone,
    unix_icu_ucal_close,
    unix_icu_ucal_millis,
    unix_icu_ucal_field,
    unix_icu_ucal_datetime,
    unix_icu_ucal_tz_display,
    unix_icu_ucal_tz_id,
    unix_icu_ucal_transition,
    unix_icu_ucal_local_offset,
    unix_icu_uloc,
    unix_icu_funcs_count
};

#endif /* __ICU_UNIXLIB_H */
