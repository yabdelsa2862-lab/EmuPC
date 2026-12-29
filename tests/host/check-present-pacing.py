#!/usr/bin/env python3
"""Desktop window drawable pool and producer-side present pacing.

On a 120 Hz ProMotion panel, ProMotionIntent parks the display at 60 Hz for the
60 FPS cap (mode 1) unless MADEIRA_PROMOTE=1 is set. A two-drawable desktop
CAMetalLayer (MadeiraWindowMetalLayer) halves CoreAnimation's throughput to
active_hz / 2 (30 FPS at 60 Hz, 60 FPS at 120 Hz), while capping only via
presentDrawable:afterMinimumDuration:(1.0 / 60.0) fills a three-drawable queue
with two frames of input lag and snaps to vblank k+2 (30 FPS) on sub-ms jitter.

Checks:
  1. Winios.m defaults desktop window layers to 3 drawables on all panels and
     still honours MADEIRA_WINDOW_DRAWABLES=2|3.
  2. winemetal_unix.c and WiniosGL.m enable producer-side mach_wait_until
     pacing by default (MADEIRA_PRESENT_LIMITER=0 reverts to
     afterMinimumDuration), pace before stamping madeira_frame_mark, and keep
     per-thread deadline state alongside build/gl4es-ios/winios_gl.m so
     multiple swapchains in one Dock process do not perturb each other.
  3. C harness driving winemetal_unix.c's madeira_present_limit_to against a
     deterministic Mach clock: exact 60 FPS cadence, zero sleep/debt on a late
     frame, cap-switch and stall re-basing, and two-thread isolation.
"""
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
failures = 0


def check(cond, what):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + what)
    if not cond:
        failures += 1


def read(rel):
    return (ROOT / rel).read_text(encoding='utf-8', errors='replace')


winios = read('app/Madeira/Winios/Winios.m')
winios_gl = read('app/Madeira/Winios/WiniosGL.m')
gl4es_gl = read('build/gl4es-ios/winios_gl.m')

# --- 1. Desktop window drawable pool (Winios.m) ----------------------------------------
layer_fn = winios[winios.index('CAMetalLayer *winios_metal_layer_for_hwnd(void *hwnd) {'):]
layer_fn = layer_fn[:layer_fn.index('\n}\n') + 3]
check('NSUInteger count = 3;' in layer_fn and 'panelHz >= 100 ? 2 : 3' not in layer_fn,
      'Winios.m defaults desktop window Metal layers to 3 drawables on all panels')
check("if (n && *n == '3') count = 3;" in layer_fn and "else if (n && *n == '2') count = 2;" in layer_fn,
      'MADEIRA_WINDOW_DRAWABLES=2|3 explicit overrides remain intact')

# --- 2. OpenGL presenters (WiniosGL.m and build/gl4es-ios/winios_gl.m) -----------------
check('getenv("MADEIRA_PRESENT_LIMITER")' in winios_gl and "on = !(e && e[0] == '0');" in winios_gl,
      'WiniosGL.m enables producer pacing by default; MADEIRA_PRESENT_LIMITER=0 reverts')
check('static _Thread_local uint64_t deadline_abs;' in winios_gl
      and 'static _Thread_local uint64_t last_period_abs;' in winios_gl,
      'WiniosGL.m keeps per-thread pacing deadline state')
slot_fn = winios_gl[winios_gl.index('static BOOL present_slot('):]
slot_fn = slot_fn[:slot_fn.index('\n}\n') + 3]
check(slot_fn.index('gl_pace_to(minimum);') < slot_fn.index('madeira_frame_mark('),
      'WiniosGL.m stamps madeira_frame_mark after producer pacing')

pace_fn = gl4es_gl[gl4es_gl.index('static void pace(void)'):]
pace_fn = pace_fn[:pace_fn.index('\n}\n') + 3]
check('static __thread uint64_t next;' in pace_fn
      and 'static __thread uint64_t last_interval;' in pace_fn
      and 'interval != last_interval' in pace_fn,
      'gl4es winios_gl.m keeps per-thread pacing state and re-bases on cap changes')

# --- 3. DXMT winemetal_unix.c + compiled C pacing harness ------------------------------
wm_path = ROOT / 'dxmt/src/winemetal/unix/winemetal_unix.c'
if wm_path.exists():
    wm = wm_path.read_text(encoding='utf-8', errors='replace')
    lim_en = wm[wm.index('static int madeira_present_limiter_enabled(void) {'):
                wm.index('static unsigned long long madeira_present_limit_to(')]
    check('getenv("MADEIRA_PRESENT_LIMITER")' in lim_en and "on = !(e && e[0] == '0');" in lim_en,
          'winemetal_unix.c enables MADEIRA_PRESENT_LIMITER by default (0 disables)')

    lim_fn = wm[wm.index('static unsigned long long madeira_present_limit_to(double period_s) {'):]
    lim_fn = lim_fn[:lim_fn.index('\n}\n') + 3]
    check('static _Thread_local uint64_t deadline_abs;' in lim_fn
          and 'static _Thread_local uint64_t last_period_abs;' in lim_fn,
          'winemetal_unix.c keeps per-thread deadline and period state')

    pd = wm[wm.index('_MTLCommandBuffer_presentDrawable(void *obj) {'):
            wm.index('_MTLCommandBuffer_presentDrawableAfterMinimumDuration(void *obj) {')]
    check(pd.index('madeira_present_limit_to(') < pd.index('madeira_frame_mark_drawable((id)params->arg);'),
          'winemetal_unix.c runs producer pacing before stamping madeira_frame_mark_drawable')

    cc = shutil.which('cc') or shutil.which('clang')
    if cc:
        harness = r'''
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>

typedef struct { uint32_t numer; uint32_t denom; } fake_tb_t;
static int fake_timebase_info(fake_tb_t *tb) { tb->numer = 1; tb->denom = 1; return 0; }
static _Thread_local uint64_t fake_now_ns;
static uint64_t fake_abs_time(void) { return fake_now_ns; }
static int fake_wait_until(uint64_t deadline) {
  if (deadline > fake_now_ns) fake_now_ns = deadline;
  return 0;
}

#define mach_timebase_info_data_t fake_tb_t
#define mach_timebase_info fake_timebase_info
#define mach_absolute_time fake_abs_time
#define mach_wait_until fake_wait_until
''' + lim_fn + r'''

static void *bg_presenter(void *arg) {
  uint64_t *done_clock = (uint64_t *)arg;
  fake_now_ns = 500000000ULL;
  madeira_present_limit_to(1.0 / 30.0);
  fake_now_ns += 5000000ULL;
  madeira_present_limit_to(1.0 / 30.0);
  *done_clock = fake_now_ns;
  return NULL;
}

int main(void) {
  const double p60 = 1.0 / 60.0;
  const uint64_t p60_ns = (uint64_t)(p60 * 1e9);

  /* Frame 1 at t = 100 ms: first frame returns immediately and arms t + 16.67 ms. */
  fake_now_ns = 100000000ULL;
  unsigned long long s1 = madeira_present_limit_to(p60);
  if (s1 != 0 || fake_now_ns != 100000000ULL) { fprintf(stderr, "f1: %llu\n", s1); return 1; }

  /* Frame 2 finishes 3 ms later: sleeps ~13.67 ms to exact 116.67 ms deadline. */
  fake_now_ns += 3000000ULL;
  unsigned long long s2 = madeira_present_limit_to(p60);
  if (fake_now_ns != 100000000ULL + p60_ns || s2 != p60_ns - 3000000ULL) {
    fprintf(stderr, "f2: now=%llu s2=%llu\n", (unsigned long long)fake_now_ns, s2);
    return 2;
  }

  /* Background thread presenting at 30 FPS must not touch this thread's schedule. */
  pthread_t th;
  uint64_t bg_clock = 0;
  pthread_create(&th, NULL, bg_presenter, &bg_clock);
  pthread_join(th, NULL);
  if (bg_clock != 500000000ULL + (uint64_t)((1.0 / 30.0) * 1e9)) {
    fprintf(stderr, "bg: %llu\n", (unsigned long long)bg_clock);
    return 3;
  }

  /* Frame 3 runs slightly late (18.5 ms > 16.67 ms): must NOT sleep or bank debt. */
  fake_now_ns += 18500000ULL;
  uint64_t late_t = fake_now_ns;
  unsigned long long s3 = madeira_present_limit_to(p60);
  if (s3 != 0 || fake_now_ns != late_t) {
    fprintf(stderr, "f3 late slept: %llu\n", s3);
    return 4;
  }

  /* Frame 4 takes 3 ms: lands cleanly on the 3rd slot (100 ms + 3 * 16.67 ms). */
  fake_now_ns += 3000000ULL;
  unsigned long long s4 = madeira_present_limit_to(p60);
  if (fake_now_ns != 100000000ULL + 3 * p60_ns || s4 == 0) {
    fprintf(stderr, "f4 recovery: now=%llu expected=%llu\n",
            (unsigned long long)fake_now_ns, (unsigned long long)(100000000ULL + 3 * p60_ns));
    return 5;
  }

  /* Live switch from 30 FPS cap back to 60 FPS cap re-bases immediately. */
  madeira_present_limit_to(1.0 / 30.0);
  fake_now_ns += 2000000ULL;
  unsigned long long s_switch = madeira_present_limit_to(p60);
  if (s_switch != 0) {
    fprintf(stderr, "cap switch did not rebase: %llu\n", s_switch);
    return 6;
  }
  fake_now_ns += 4000000ULL;
  unsigned long long s_after = madeira_present_limit_to(p60);
  if (s_after != p60_ns - 4000000ULL) {
    fprintf(stderr, "post-switch sleep: %llu\n", s_after);
    return 7;
  }
  return 0;
}
'''
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / 'harness.c'
            exe = Path(tmp) / 'harness'
            src.write_text(harness, encoding='utf-8')
            res = subprocess.run([cc, '-std=c11', '-O2', str(src), '-lpthread', '-o', str(exe)],
                                 capture_output=True, text=True)
            if res.returncode != 0:
                check(False, 'madeira_present_limit_to C harness compiles: ' + res.stderr.strip())
            else:
                run = subprocess.run([str(exe)], capture_output=True, text=True)
                check(run.returncode == 0,
                      'madeira_present_limit_to C harness: 60 FPS cadence, late-frame zero sleep, cap-switch rebase & thread isolation'
                      + ('' if run.returncode == 0 else f' ({run.stderr.strip()})'))
else:
    print('SKIP: dxmt sources not checked out here')

print('check-present-pacing: ' + ('OK' if not failures else '%d FAILED' % failures))
sys.exit(1 if failures else 0)
