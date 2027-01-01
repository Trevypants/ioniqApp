from __future__ import annotations

import runpy
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parents[1] / "check_cpu.py"
sys.path.insert(0, str(SCRIPT.parent))
import check_cpu  # noqa: E402


def listing(function: str, *instructions: str) -> list[str]:
    return [f"0000000000401000 <{function}>:", *[f"  40100{n}:\t{text}" for n, text in enumerate(instructions)], ""]


def test_instructions_the_car_has() -> None:
    lines = listing("mine", "movaps %xmm0,%xmm1", "pshufb %xmm2,%xmm1", "crc32b %al,%ecx", "verw   %ax", "ret")
    assert check_cpu.problems(lines) == []


@pytest.mark.parametrize(
    "instruction",
    ["lea    0xa7b4(%rip),%rcx        # 25c828 <vtable for Cursor<Space, Registers>+0x10>", "call   401000 <mulx for both>"],
)
def test_names_of_functions_are_not_instructions(instruction: str) -> None:
    assert check_cpu.problems(listing("mine", instruction)) == []


def test_tzcnt_is_allowed_because_older_processors_read_it_as_bsf() -> None:
    assert check_cpu.problems(listing("mine", "tzcnt  %eax,%ecx")) == []


@pytest.mark.parametrize(
    "instruction",
    [
        "vpbroadcastb %xmm0,%ymm0",
        "vaddps %xmm0,%xmm1,%xmm2",
        "{evex} vmovups %zmm0,(%rax)",
        "lzcnt  %eax,%ecx",
        "mulx   %rax,%rbx,%rcx",
        "blsrq  %rax,%rcx",
        "adcx   %rax,%rcx",
        "cs pdep %rax,%rbx,%rcx",
    ],
)
def test_instructions_the_car_lacks(instruction: str) -> None:
    lines = listing("fine", "mov    %eax,%ecx") + listing("wrong", instruction)
    assert check_cpu.problems(lines) == [f"wrong: {instruction}"]


@pytest.mark.parametrize("function", ["ring_core_0_17_14__aesni_gcm_encrypt", "memchr::arch::x86_64::avx2::memchr::One::find_raw", "crc32fast::specialized::pclmulqdq::calculate_avx2", "memchr::arch::x86_64::memchr::memrchr_raw::find_avx2", "__ecp_nistz256_mul_montx"])
def test_libraries_that_ask_the_processor_first(function: str) -> None:
    assert check_cpu.problems(listing(function, "vpbroadcastb %xmm0,%ymm0")) == []


def test_an_empty_listing_proves_nothing() -> None:
    assert check_cpu.problems([]) == ["nothing to check"]


@pytest.mark.parametrize(("instruction", "code"), [("ret", 0), ("mulx %rax,%rbx,%rcx", 1)])
def test_command(
    instruction: str, code: int, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    stand_in = tmp_path / "objdump"
    stand_in.write_text("#!/bin/sh\nprintf '0000000000401000 <mine>:\\n  401000:\\t%s\\n' '" + instruction + "'\n")
    stand_in.chmod(0o755)
    monkeypatch.setenv("PATH", f"{tmp_path}:/usr/bin:/bin")
    monkeypatch.setattr(sys, "argv", ["check_cpu.py", "program"])
    with pytest.raises(SystemExit) as stopped:
        runpy.run_path(str(SCRIPT), run_name="__main__")
    assert stopped.value.code == code
    assert ("mine: mulx" in capsys.readouterr().out) == bool(code)
