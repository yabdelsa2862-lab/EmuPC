#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""An anonymous JIT alias replaced by an overlapping one keeps the pages the new one does not cover.

Stardew Valley hung loading a save (EmuPC #25). .NET grows its code heap a page at a time, so a new RWX
range often starts inside the last one. ios_jit_anon_alias_add replaced the whole old record:

    REPLACE overlapping entry 149: old 0x7193310000..0x7193318000 -> new 0x7193314000+0x20000

and 0x7193310000..0x7193314000, still mapped on the old pool slot, had no alias. The next stub .NET patched
there was not routed to the emulator, and one thread called its old prestub forever. Both logs of the hang
show a write to such a lost piece seconds before it.

Compiles the production function on the host and checks: the sequence of the log; a new range below,
above, inside, equal to and across old ones; every page's RW and RX alias against a page-by-page model
over random ranges; the Mono bridge's records kept in step; the live count; a full table.
Needs python3 and a C compiler (AddressSanitizer/UBSan).
"""
from pathlib import Path
import os
import subprocess
import tempfile

source = (Path(__file__).resolve().parents[2] / 'build/ntdll-unix/virtual_ios.c').read_text()


def function(signature):
    start = source.index(signature)
    return source[start:source.index('\n}\n', start) + 3]


table = source[source.index('struct ios_jit_anon_alias {'):source.index('/* iOS-Madeira ml635: per-alias write telemetry.')]
code = '''#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define IOS_JIT_MAX_ANON_ALIASES 64
#define ERR(...) do {} while (0)
#define dprintf(fd, ...) ((void)snprintf( sink, sizeof(sink), __VA_ARGS__ ))
#define CHECK(c, w) do { if (!(c)) { printf( "FAIL: %s (line %d)\\n", w, __LINE__ ); exit( 1 ); } } while (0)
static char sink[512];
static pthread_mutex_t ios_pool_lock = PTHREAD_MUTEX_INITIALIZER;
static struct { uint64_t rx, rw, size; } mono[4096];
static int mono_count;
static void ios_mono_alias_publish( uint64_t rx, uint64_t rw, uint64_t size )
{
    int i;
    for (i = 0; i < mono_count && mono[i].rx != rx; i++) {}
    CHECK( i < 4096, "bridge room" );
    if (i == mono_count) mono_count++;
    mono[i].rx = rx; mono[i].rw = rw; mono[i].size = size;
}
static void ios_mono_alias_retire( uint64_t rx )
{
    int i;
    for (i = 0; i < mono_count; i++) if (mono[i].rx == rx) mono[i].size = 0;
}
''' + table + function('int ios_jit_anon_alias_add(void *user_va, size_t size, void *jit_rw_alias)\n{') \
    + function('void ios_jit_anon_alias_set_rx(void *user_va, void *jit_rx_alias)\n{') \
    + function('uintptr_t ios_jit_anon_alias_lookup(uintptr_t fault_addr)\n{') \
    + function('uintptr_t ios_jit_anon_alias_lookup_rx(uintptr_t fault_addr)\n{') + '''
#define PG 0x4000ull
#define BASE 0x7193000000ull
#define RW 0x7010000000ull
#define RX 0x130000000ull
#define PAGES 256
static uintptr_t model[PAGES];     /* the pool offset + 1 behind each page */
static uintptr_t next_off;
static void reset( void )
{
    memset( ios_jit_anon_aliases, 0, sizeof(ios_jit_anon_aliases) );
    ios_jit_anon_alias_count = ios_jit_anon_alias_live = mono_count = 0;
    memset( model, 0, sizeof(model) );
    next_off = 0;
}
static int add( unsigned page, unsigned count )
{
    uintptr_t va = BASE + page * PG, off = next_off;
    unsigned i;
    if (!ios_jit_anon_alias_add( (void *)va, count * PG, (void *)(uintptr_t)(RW + off) )) return 0;
    ios_jit_anon_alias_set_rx( (void *)va, (void *)(uintptr_t)(RX + off) );
    for (i = 0; i < count; i++) model[page + i] = off + i * PG + 1;
    next_off += count * PG;
    return 1;
}
static void verify( const char *what )
{
    int i, live = 0;
    unsigned p;
    for (p = 0; p < PAGES; p++)
    {
        uintptr_t a = BASE + p * PG + 0x7f0, want = model[p];
        uint64_t bridge = 0;
        CHECK( ios_jit_anon_alias_lookup( a ) == (want ? RW + want - 1 + 0x7f0 : 0), what );
        CHECK( ios_jit_anon_alias_lookup_rx( a ) == (want ? RX + want - 1 + 0x7f0 : 0), what );
        for (i = 0; i < mono_count; i++)
            if (a >= mono[i].rx && a < mono[i].rx + mono[i].size)
            {
                CHECK( !bridge, "one bridge record per page" );
                bridge = mono[i].rw + (a - mono[i].rx);
            }
        CHECK( bridge == (want ? RW + want - 1 + 0x7f0 : 0), "the Mono bridge agrees" );
    }
    for (i = 0; i < ios_jit_anon_alias_count; i++) if (ios_jit_anon_aliases[i].user_va) live++;
    CHECK( live == ios_jit_anon_alias_live, "the live count" );
}
int main( void )
{
    static const unsigned shapes[][4] = { {10,4,12,8}, {10,4,8,4}, {10,8,12,2}, {10,4,10,4}, {10,4,8,8},
                                          {10,4,10,2}, {10,4,12,2}, {10,4,14,4}, {10,4,6,4} };
    unsigned i, round;

    /* the log: 0x7193310000 +0x4000, +0x8000, then 0x7193314000 +0x20000 */
    reset();
    add( 196, 1 ); add( 196, 2 ); add( 197, 8 );
    CHECK( ios_jit_anon_alias_lookup( 0x7193310000ull ), "the page the log lost still has its alias" );
    verify( "the log's sequence" );
    for (i = 0; i < sizeof(shapes) / sizeof(shapes[0]); i++)
    {
        reset();
        add( shapes[i][0], shapes[i][1] ); add( shapes[i][2], shapes[i][3] );
        verify( "one old range" );
    }
    reset();
    add( 10, 4 ); add( 14, 4 ); add( 18, 4 ); add( 12, 8 );
    verify( "a new range across three old ones" );
    srand( 1 );
    for (round = 0; round < 400; round++)
    {
        reset();
        for (i = 0; i < 24; i++)
        {
            unsigned page = rand() % (PAGES - 24), count = 1 + rand() % 24;
            CHECK( add( page, count ), "room" );
            verify( "random ranges" );
        }
    }
    reset();
    for (i = 0; i < IOS_JIT_MAX_ANON_ALIASES; i++) CHECK( add( i * 3, 1 ), "fills the table" );
    CHECK( !add( 200, 1 ), "a full table is refused" );
    verify( "a full table is unchanged" );
    CHECK( add( 0, 6 ), "a full table still takes a range that replaces others" );
    verify( "after that" );
    puts( "PASS: replaced aliases keep the pages outside the new range" );
    return 0;
}
'''
with tempfile.TemporaryDirectory(prefix='madeira-alias-replace-') as tmp:
    c = Path(tmp, 'check.c')
    c.write_text(code)
    subprocess.run([os.environ.get('CC', 'cc'), '-std=gnu11', '-Wall', '-Wextra', '-Wno-unused-variable',
                    '-Wno-unused-but-set-variable', '-Werror', '-fsanitize=address,undefined',
                    '-fno-sanitize-recover=all', str(c), '-o', str(Path(tmp, 'check'))], check=True)
    subprocess.run([str(Path(tmp, 'check'))], check=True)
