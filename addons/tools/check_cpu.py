"""check_cpu.py <program>: fails if it holds instructions that the car's processor (Silvermont) does not have.

The program must still have its symbols.
"""

from __future__ import annotations

import re
import subprocess
import sys
from collections.abc import Iterable

FUNCTION = re.compile(r"^[0-9a-f]+ <(.*)>:$")
INSTRUCTION = re.compile(r"^ *[0-9a-f]+:\t(.*?) *$")
# These libraries ask the processor what it can do before they use such a function.
ASKS_FIRST = re.compile(
    r"^_?ring_core_|memchr::arch::x86_64::(?:avx2|memchr::\w+::find_avx2)|crc32fast::specialized::pclmulqdq::calculate_avx"
    # Steps inside functions of ring, in assembly and without its name in front
    r"|^(?:_aesni_ctr32_(?:ghash_)?6x|mulx4x_internal|__bn_sqrx8x_reduction|__bn_postx4x_internal"
    r"|__ecp_nistz256_(?:mul|sqr)_montx)$"
)
# tzcnt is not here: older processors read it as bsf, and the compiler only uses it where both give the same.
MISSING = re.compile(
    r"^(?:(?:\{\w+\}|[cdefgs]s|lock|rep\w*|data16|notrack|bnd) +)*"
    r"(?:v(?!err\b|erw\b|mcall\b)[a-z0-9]+|(?:andn|bextr|blsi|blsmsk|blsr|lzcnt|bzhi|mulx|pdep|pext|rorx|sarx|shlx|shrx|adcx|adox)[lq]?)\b"
)


def problems(listing: Iterable[str]) -> list[str]:
    found, name, seen = [], "", False
    for line in listing:
        if function := FUNCTION.match(line):
            name = function[1]
        elif instruction := INSTRUCTION.match(line):
            seen = True
            if MISSING.search(instruction[1]) and not ASKS_FIRST.search(name):
                found.append(f"{name}: {instruction[1]}")
    return found if seen else ["nothing to check"]


if __name__ == "__main__":
    command = ["objdump", "-d", "-C", "--no-show-raw-insn", sys.argv[1]]
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as listing:
        found = problems(line.rstrip("\n") for line in listing.stdout or [])
    print("\n".join(found[:20]) or "only instructions that the car has")
    sys.exit(1 if found or listing.returncode else 0)
