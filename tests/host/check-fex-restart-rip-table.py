#!/usr/bin/env python3
"""FEX: a restarted block compile drops the first attempt's host-PC -> guest-RIP table (EmuPC #28).

CompileCode jumps back to SetJump when a branch does not reach or the buffer is too small. Entries left from the
attempt before sit in front of the new ones, and a fault is then reported at the instruction after the real one.
"""
from pathlib import Path

root = Path(__file__).resolve().parents[2]
src = (root / 'FEX/FEXCore/Source/Interface/Core/JIT/JIT.cpp').read_text()
restart = src.index('SetJump(ThreadState->RestartJump)')
emit = src.index('GuestOpcodes.push_back', restart)
for table in ('GuestOpcodes', 'Subblocks'):
    assert restart < src.find('DebugData->%s.clear();' % table, restart) < emit, table + ' is not cleared after a restart'
print('ok')
