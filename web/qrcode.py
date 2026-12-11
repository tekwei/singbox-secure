#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""极简 QR 码生成器：仅用 Python 标准库，输出 PNG。

支持：字节模式、纠错级别 M、版本 1-15、自动选版与遮罩评分。
用途：Web 面板把客户端分享链接渲染成可扫描图片，不引入任何第三方依赖，
也不调用外部 API（面板仅本机监听，不能把链接发到公网服务）。

算法参考 QR ISO/IEC 18004 的通用实现思路，未复制任何外部库代码。
"""
import struct
import zlib

# 纠错级别 M：每版本 (每块纠错码字数, 分块数)
ECC_PER_BLOCK = (10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24)
NUM_BLOCKS = (1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10)
MAX_VERSION = len(ECC_PER_BLOCK)


def _total_codewords(ver):
    """该版本的总码字数（含数据码字与纠错码字）。"""
    result = (16 * ver + 128) * ver + 64
    if ver >= 2:
        na = ver // 7 + 2
        result -= (25 * na - 10) * na - 55
        if ver >= 7:
            result -= 36
    return result // 8


def _gf_mul(x, y):
    z = 0
    for i in range(7, -1, -1):
        z = (z << 1) ^ ((z >> 7) * 0x11D)
        z ^= ((y >> i) & 1) * x
    return z


def _rs_divisor(degree):
    result = [0] * (degree - 1) + [1]
    root = 1
    for _ in range(degree):
        for i in range(degree):
            result[i] = _gf_mul(result[i], root)
            if i + 1 < degree:
                result[i] ^= result[i + 1]
        root = _gf_mul(root, 0x02)
    return result


def _rs_remainder(data, divisor):
    result = [0] * len(divisor)
    for b in data:
        factor = b ^ result[0]
        result.pop(0)
        result.append(0)
        for i in range(len(divisor)):
            result[i] ^= _gf_mul(divisor[i], factor)
    return result


def _alignment_positions(ver):
    if ver == 1:
        return []
    size = 4 * ver + 17
    na = ver // 7 + 2
    step = 26 if ver == 32 else ((ver * 4 + na * 2 + 1) // (na * 2 - 2)) * 2
    return [6] + [size - 7 - step * (na - 1 - i) for i in range(1, na)]


class _Matrix:
    def __init__(self, ver):
        self.ver = ver
        self.size = 4 * ver + 17
        self.mods = [[False] * self.size for _ in range(self.size)]
        self.func = [[False] * self.size for _ in range(self.size)]

    def set_func(self, x, y, dark):
        self.mods[y][x] = dark
        self.func[y][x] = True

    def set_data(self, x, y, dark):
        self.mods[y][x] = dark

    def draw_function_patterns(self):
        n = self.size
        # 定时图形
        for i in range(n):
            self.set_func(6, i, i % 2 == 0)
            self.set_func(i, 6, i % 2 == 0)
        # 定位图形（含分隔符）
        for cx, cy in ((3, 3), (n - 4, 3), (3, n - 4)):
            for dy in range(-4, 5):
                for dx in range(-4, 5):
                    x, y = cx + dx, cy + dy
                    if 0 <= x < n and 0 <= y < n:
                        dist = max(abs(dx), abs(dy))
                        self.set_func(x, y, dist != 2 and dist != 4)
        # 校正图形
        pos = _alignment_positions(self.ver)
        for i, y in enumerate(pos):
            for j, x in enumerate(pos):
                if (i == 0 and j == 0) or (i == 0 and j == len(pos) - 1) or \
                   (i == len(pos) - 1 and j == 0):
                    continue
                for dy in range(-2, 3):
                    for dx in range(-2, 3):
                        self.set_func(x + dx, y + dy, max(abs(dx), abs(dy)) != 1)
        # 版本信息（v>=7）
        if self.ver >= 7:
            rem = self.ver
            for _ in range(12):
                rem = (rem << 1) ^ ((rem >> 11) * 0x1F25)
            bits = self.ver << 12 | rem
            for i in range(18):
                bit = ((bits >> i) & 1) != 0
                # 版本信息块是 6 行 x 3 列：列偏移走 i%3，行偏移走 i//3
                aa = n - 11 + i % 3
                bb = i // 3
                self.set_func(aa, bb, bit)
                self.set_func(bb, aa, bit)
        self.draw_format(0)

    def draw_format(self, mask):
        # 纠错级别 M 的格式位为 00
        data = (0 << 3) | mask
        rem = data
        for _ in range(10):
            rem = (rem << 1) ^ ((rem >> 9) * 0x537)
        bits = ((data << 10) | rem) ^ 0x5412
        n = self.size

        def bit(i):
            return ((bits >> i) & 1) != 0

        for i in range(0, 6):
            self.set_func(8, i, bit(i))
        self.set_func(8, 7, bit(6))
        self.set_func(8, 8, bit(7))
        self.set_func(7, 8, bit(8))
        for i in range(9, 15):
            self.set_func(14 - i, 8, bit(i))

        for i in range(0, 8):
            self.set_func(n - 1 - i, 8, bit(i))
        for i in range(8, 15):
            self.set_func(8, n - 15 + i, bit(i))
        self.set_func(8, n - 8, True)  # 固定黑点

    def place_data(self, codewords):
        n = self.size
        i = 0
        # 必须用 while：right==6 时要改成 5，下一次减 2 得到 3；
        # 用 for range 固定序列会错误地重复第 4 列并漏掉第 1 列。
        right = n - 1
        while right >= 1:
            if right == 6:
                right = 5
            for vert in range(n):
                for j in range(2):
                    x = right - j
                    upward = ((right + 1) & 2) == 0
                    y = (n - 1 - vert) if upward else vert
                    if not self.func[y][x] and i < len(codewords) * 8:
                        self.set_data(x, y, ((codewords[i >> 3] >> (7 - (i & 7))) & 1) != 0)
                        i += 1
            right -= 2

    def apply_mask(self, mask):
        for y in range(self.size):
            for x in range(self.size):
                if self.func[y][x]:
                    continue
                if mask == 0:
                    inv = (x + y) % 2 == 0
                elif mask == 1:
                    inv = y % 2 == 0
                elif mask == 2:
                    inv = x % 3 == 0
                elif mask == 3:
                    inv = (x + y) % 3 == 0
                elif mask == 4:
                    inv = (y // 2 + x // 3) % 2 == 0
                elif mask == 5:
                    inv = (x * y) % 2 + (x * y) % 3 == 0
                elif mask == 6:
                    inv = ((x * y) % 2 + (x * y) % 3) % 2 == 0
                else:
                    inv = ((x + y) % 2 + (x * y) % 3) % 2 == 0
                if inv:
                    self.mods[y][x] = not self.mods[y][x]
        self.draw_format(mask)

    def copy(self):
        m = _Matrix(self.ver)
        m.mods = [row[:] for row in self.mods]
        m.func = [row[:] for row in self.func]
        return m

    def penalty(self):
        n = self.size
        result = 0
        for i in range(n):
            for arr in (self.mods[i], [self.mods[j][i] for j in range(n)]):
                color = False
                run = 0
                for v in arr:
                    if v == color:
                        run += 1
                    else:
                        if run >= 5:
                            result += 3 + (run - 5)
                        color = not color
                        run = 1
                if run >= 5:
                    result += 3 + (run - 5)
        for i in range(n - 1):
            for j in range(n - 1):
                c = self.mods[i][j]
                if self.mods[i][j + 1] == c and self.mods[i + 1][j] == c and \
                   self.mods[i + 1][j + 1] == c:
                    result += 3
        dark = sum(sum(row) for row in self.mods)
        total = n * n
        k = (abs(dark * 20 - total * 10) + total - 1) // total - 1
        return result + k * 10


def _make_codewords(payload, ver):
    data_cap = _total_codewords(ver) - ECC_PER_BLOCK[ver - 1] * NUM_BLOCKS[ver - 1]
    cc_bits = 8 if ver <= 9 else 16
    bits = []

    def append(value, length):
        for i in range(length - 1, -1, -1):
            bits.append((value >> i) & 1)

    append(0b0100, 4)          # 字节模式
    append(len(payload), cc_bits)
    for b in payload:
        append(b, 8)
    append(0, min(4, data_cap * 8 - len(bits)))
    append(0, (-len(bits)) % 8)
    data = [0] * (len(bits) // 8)
    for i, b in enumerate(bits):
        data[i >> 3] |= b << (7 - (i & 7))
    pad = 0
    while len(data) < data_cap:
        data.append(0xEC if pad % 2 == 0 else 0x11)
        pad += 1

    # 分块 + RS 纠错 + 交错
    blocks = NUM_BLOCKS[ver - 1]
    ecc_len = ECC_PER_BLOCK[ver - 1]
    short_len = data_cap // blocks
    num_short = blocks - data_cap % blocks
    divisor = _rs_divisor(ecc_len)
    dat_blocks, ecc_blocks = [], []
    pos = 0
    for i in range(blocks):
        length = short_len if i < num_short else short_len + 1
        chunk = data[pos:pos + length]
        pos += length
        dat_blocks.append(chunk)
        ecc_blocks.append(_rs_remainder(chunk, divisor))

    out = []
    for i in range(short_len + 1):
        for b in dat_blocks:
            if i < len(b):
                out.append(b[i])
    for i in range(ecc_len):
        for b in ecc_blocks:
            out.append(b[i])
    return out


def make_matrix(text):
    payload = text.encode("utf-8") if isinstance(text, str) else bytes(text)
    if not payload:
        raise ValueError("空内容无法生成二维码")
    ver = None
    for v in range(1, MAX_VERSION + 1):
        cap = _total_codewords(v) - ECC_PER_BLOCK[v - 1] * NUM_BLOCKS[v - 1]
        need = 4 + (8 if v <= 9 else 16) + 8 * len(payload)
        if need <= cap * 8:
            ver = v
            break
    if ver is None:
        raise ValueError("内容过长，超出二维码容量（版本 15 / 纠错 M）")

    matrix = _Matrix(ver)
    matrix.draw_function_patterns()
    matrix.place_data(_make_codewords(payload, ver))

    best, best_score = None, None
    for mask in range(8):
        cand = matrix.copy()
        cand.apply_mask(mask)
        score = cand.penalty()
        if best_score is None or score < best_score:
            best, best_score = cand, score
    return best.mods


def make_png(text, scale=6, border=4):
    matrix = make_matrix(text)
    n = len(matrix)
    dim = (n + 2 * border) * scale
    rows = []
    for py in range(dim):
        my = py // scale - border
        row = bytearray((dim + 7) // 8)
        for px in range(dim):
            mx = px // scale - border
            dark = 0 <= my < n and 0 <= mx < n and matrix[my][mx]
            if not dark:  # PNG 1-bit 灰度：1=白，0=黑
                row[px >> 3] |= 0x80 >> (px & 7)
        rows.append(b"\x00" + bytes(row))
    raw = zlib.compress(b"".join(rows), 9)

    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data +
                struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF))

    return (b"\x89PNG\r\n\x1a\n" +
            chunk(b"IHDR", struct.pack(">IIBBBBB", dim, dim, 1, 0, 0, 0, 0)) +
            chunk(b"IDAT", raw) +
            chunk(b"IEND", b""))
