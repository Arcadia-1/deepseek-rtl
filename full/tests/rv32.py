"""RV32 memory instructions for the small CPU programs driven at AXI pins."""


def store(src, base, offset=0, width=2):
    imm = offset & 4095
    return ((imm >> 5) << 25 | src << 20 | base << 15 |
            width << 12 | (imm & 31) << 7 | 0x23)


def load_word(dst, base, offset=0):
    return ((offset & 4095) << 20 | base << 15 | 2 << 12 | dst << 7 | 0x03)
