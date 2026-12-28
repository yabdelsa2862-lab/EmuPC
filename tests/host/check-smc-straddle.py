#!/usr/bin/env python3
"""FEX's HandleStraddlingWrite: a store that crosses a page must untrap both pages.

Runs the production function against the longest A64 store, 32 bytes (stp q0, q1), at every
offset near a page end, including Project Zomboid's (EmuPC #28: 24 bytes before the end of a
16 KB page, retried 6.8 million times). Also checks the patch file and the tree agree.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'FEX/Source/Windows/Common/InvalidationTracker.cpp').read_text()
start = source.index('void InvalidationTracker::HandleStraddlingWrite(')
function = source[start:source.index('\n}', start) + 3]
patch = (root / 'build/fex-patches/0002-windows-ios-smc-straddling-writes.patch').read_text()
assert ''.join('+' + line + '\n' for line in function.splitlines()) in patch, 'patch and FEX tree differ'

code = r'''
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <set>
namespace FEXCore { namespace Core { struct InternalThreadState; } namespace Utils { constexpr uint64_t FEX_PAGE_MASK = ~0xfffull; } }
namespace LogMan { namespace Msg { template<class... A> void EFmt(A&&...) {} } }
struct InvalidationTracker {
  std::set<uint64_t> Untrapped;
  bool HandleRWXAccessViolation(FEXCore::Core::InternalThreadState* T, uint64_t Pc, uint64_t Address, bool* Hot = nullptr) {
    Untrapped.insert(Address >> 14);
    HandleStraddlingWrite(T, Pc, Address, Hot);
    return true;
  }
  void HandleStraddlingWrite(FEXCore::Core::InternalThreadState*, uint64_t, uint64_t, bool*);
};
''' + function + r'''
int main() {
  const uint64_t End = 0x706B140000;
  for (uint64_t Start = End - 64; Start < End; ++Start) {
    InvalidationTracker Tracker;
    Tracker.HandleRWXAccessViolation(nullptr, 0, Start);
    const bool Crosses = Start + 32 > End;
    if (Tracker.Untrapped.count(End >> 14) != Crosses) { printf("wrong pages for a store at %llx\n", (unsigned long long)Start); return 1; }
    if (Tracker.Untrapped.size() > 2) return 2;
  }
  return 0;
}
'''
with tempfile.TemporaryDirectory() as tmp:
    cpp, exe = Path(tmp) / 't.cpp', Path(tmp) / 't'
    cpp.write_text(code)
    subprocess.run(['clang++', '-std=c++20', '-fsanitize=address,undefined', str(cpp), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
print('PASS a 32-byte store across a page end untraps both pages, and no other page')
