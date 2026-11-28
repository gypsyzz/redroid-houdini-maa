"""Write a minimal position-independent ARM64 Android executable that prints one line with raw system calls.

It links against nothing, so it needs no NDK to build, but it has what Android's ARM64 linker insists on:
an interpreter entry, a dynamic section with (empty) hash, symbol and string tables, and the PIE flag.
"""
import struct
import sys

message = b"hello from arm64\n"
code = struct.pack(
    "<8I",
    0xD2800020,  # mov x0, #1            stdout
    0x100000E1,  # adr x1, message       28 bytes ahead
    0xD2800002 | (len(message) << 5),  # mov x2, #length
    0xD2800808,  # mov x8, #64           write
    0xD4000001,  # svc #0
    0xD2800000,  # mov x0, #0
    0xD2800BA8,  # mov x8, #93           exit
    0xD4000001,  # svc #0
) + message

interpreter = b"/system/bin/linker64\0"
program_headers = 4
offset_interp = 64 + 56 * program_headers
offset_hash = (offset_interp + len(interpreter) + 7) & ~7
offset_symtab = offset_hash + 16
offset_strtab = offset_symtab + 24
offset_dynamic = offset_strtab + 8
dynamic = [(4, offset_hash), (6, offset_symtab), (5, offset_strtab), (10, 1), (11, 24), (0x6FFFFFFB, 0x08000000), (0, 0)]
offset_code = offset_dynamic + 16 * len(dynamic)
total = offset_code + len(code)

# Android's linker also reads section headers: it wants a .dynamic section that matches the program header and
# links to a string table, and a section-name table.
names = b"\0.dynamic\0.dynstr\0.shstrtab\0"
offset_names = total
offset_sections = (offset_names + len(names) + 7) & ~7
shdr = lambda name, kind, flags, offset, size, link, align, entsize: struct.pack("<IIQQQQIIQQ", name, kind, flags, offset if kind else 0, offset, size, link, 0, align, entsize)
sections = [
    shdr(0, 0, 0, 0, 0, 0, 0, 0),
    shdr(1, 6, 2, offset_dynamic, 16 * len(dynamic), 2, 8, 16),  # .dynamic, links to .dynstr
    shdr(10, 3, 2, offset_strtab, 1, 0, 1, 0),                   # .dynstr
    shdr(18, 3, 0, offset_names, len(names), 0, 1, 0),           # .shstrtab
]

elf = b"\x7fELF\x02\x01\x01\x00" + b"\0" * 8
elf += struct.pack("<HHIQQQIHHHHHH", 3, 0xB7, 1, offset_code, 64, offset_sections, 0, 64, 56, program_headers, 64, len(sections), 3)
phdr = lambda kind, flags, offset, size, align: struct.pack("<IIQQQQQQ", kind, flags, offset, offset, offset, size, size, align)
elf += phdr(6, 4, 64, 56 * program_headers, 8)          # PT_PHDR
elf += phdr(3, 4, offset_interp, len(interpreter), 1)   # PT_INTERP
elf += phdr(1, 5, 0, total, 0x1000)                     # PT_LOAD, read + execute
elf += phdr(2, 4, offset_dynamic, 16 * len(dynamic), 8) # PT_DYNAMIC
elf += interpreter
elf += b"\0" * (offset_hash - len(elf))
elf += struct.pack("<4I", 1, 1, 0, 0)                   # DT_HASH: one bucket, one chain, both empty
elf += b"\0" * 24                                       # symbol table: the null symbol
elf += b"\0" * 8                                        # string table: the empty string
elf += b"".join(struct.pack("<QQ", tag, value) for tag, value in dynamic)
assert len(elf) == offset_code
elf += code + names
elf += b"\0" * (offset_sections - len(elf))
elf += b"".join(sections)
open(sys.argv[1], "wb").write(elf)
