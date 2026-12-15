/*
 * Unit test suite for ICU
 *
 * Copyright 2025 Zhiyi Zhang for CodeWeavers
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
 *
 */

#include <stdarg.h>
#include <stdint.h>
#include "windef.h"
#include "winbase.h"
#include "icu.h"
#include "wine/test.h"

static void test_u_init(void)
{
    UErrorCode error = U_ZERO_ERROR;

    u_init(&error);
    ok(error == U_ZERO_ERROR, "Got unexpected error %d.\n", error);
}

static void test_tzdb_flow(void)
{
    static const UChar ny_tz[] = {'A','m','e','r','i','c','a','/','N','e','w','_','Y','o','r','k',0};
    UErrorCode err = U_ZERO_ERROR;
    const char *ver;
    UChar def_tz[128], canon_tz[128], disp[128];
    int32_t def_len, canon_len, count, ulen = 0;
    UBool is_sys = 0, has_trans;
    UEnumeration *en;
    const UChar *first;
    UCalendar *cal;
    UDate trans = 0.0;

    ver = ucal_getTZDataVersion(&err);
    ok(err == U_ZERO_ERROR && ver && ver[0], "ucal_getTZDataVersion failed: err=%d\n", err);

    err = U_ZERO_ERROR;
    def_len = ucal_getDefaultTimeZone(def_tz, ARRAY_SIZE(def_tz), &err);
    ok(err == U_ZERO_ERROR && def_len > 0, "ucal_getDefaultTimeZone failed: err=%d len=%d\n", err, def_len);

    err = U_ZERO_ERROR;
    canon_len = ucal_getCanonicalTimeZoneID(ny_tz, -1, canon_tz, ARRAY_SIZE(canon_tz), &is_sys, &err);
    ok(err == U_ZERO_ERROR && canon_len == 16 && is_sys, "ucal_getCanonicalTimeZoneID failed: err=%d len=%d sys=%d\n",
       err, canon_len, is_sys);

    err = U_ZERO_ERROR;
    en = ucal_openTimeZoneIDEnumeration(UCAL_ZONE_TYPE_ANY, NULL, NULL, &err);
    ok(err == U_ZERO_ERROR && en != NULL, "ucal_openTimeZoneIDEnumeration failed: err=%d\n", err);
    if (en)
    {
        count = uenum_count(en, &err);
        ok(err == U_ZERO_ERROR && count > 100, "uenum_count failed: err=%d count=%d\n", err, count);
        first = uenum_unext(en, &ulen, &err);
        ok(err == U_ZERO_ERROR && first != NULL && ulen > 0, "uenum_unext failed: err=%d len=%d\n", err, ulen);
        uenum_close(en);
    }

    err = U_ZERO_ERROR;
    cal = ucal_open(ny_tz, -1, "", UCAL_DEFAULT, &err);
    ok(err == U_ZERO_ERROR && cal != NULL, "ucal_open failed: err=%d\n", err);
    if (cal)
    {
        /* 2024-07-01 00:00:00 UTC -> EDT (-05:00 raw, +01:00 DST) */
        ucal_setMillis(cal, 1719792000000.0, &err);
        ok(err == U_ZERO_ERROR, "ucal_setMillis failed: err=%d\n", err);
        ok(ucal_get(cal, UCAL_ZONE_OFFSET, &err) == -18000000, "unexpected raw offset\n");
        ok(ucal_get(cal, UCAL_DST_OFFSET, &err) == 3600000, "unexpected dst offset\n");
        has_trans = ucal_getTimeZoneTransitionDate(cal, UCAL_TZ_TRANSITION_NEXT, &trans, &err);
        ok(err == U_ZERO_ERROR && has_trans && trans > 1719792000000.0, "expected next transition\n");
        ucal_getTimeZoneDisplayName(cal, UCAL_SHORT_DST, "en_US", disp, ARRAY_SIZE(disp), &err);
        ok(err == U_ZERO_ERROR, "ucal_getTimeZoneDisplayName failed: err=%d\n", err);
        ucal_close(cal);
    }
}

START_TEST(icu)
{
    test_u_init();
    test_tzdb_flow();
}
