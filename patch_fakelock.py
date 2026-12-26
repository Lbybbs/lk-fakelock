#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MTK LK 伪回锁修补（绿厂系 OPPO / OnePlus / Realme，AArch64 语义定位）

作者: Lbybbs（酷安 @Awa昴）
仓库: https://github.com/Lbybbs/lk-fakelock
许可: 脚本 MIT / 文档 CC BY-NC-SA 4.0
声明: 本项目完全免费公开，禁止倒卖；如果你为它付过钱，说明你被骗了

思路参考开源实现 `lk-universal-patch`（绿厂系修补 / 通用修补工具.cpp）：
不写死文件偏移，按 AArch64 指令语义定位补丁点，因此同一份脚本能适配多套 LK 构建。

补丁类别（默认全做）：

  [lock]  伪装回锁
    1. 全局状态读取      adrp; ldr wN,[xN,#imm]; cmp wN,#3; b.hi  ->  ldr 改 mov wN,#0
    2. 锁定状态查询      bl; cmp w0,#3; b.hi（函数头 8 条内）       ->  bl 改 mov w0,#0
    3. 状态 getter 打桩   同一全局变量的 paciasp getter             ->  mov w0,#0; ret
    4. rpmb / 状态读取    mov w1,#1; add x0,sp,#X; str; bl; …cset   ->  打桩 bl 目标返回 0
    5. csel 参数强制      cmp wN,#0; csel wD,wA,wB,eq; mov x0; bl   ->  csel 改 mov wD,wA
    6. 状态写回校验       cmp wN,#3; cset wM; str wM,[xK]           ->  函数头改
                          mov w8,#1; str w8,[x0]; mov w0,#0; ret
  [orange] 去黄字
    7. orange 分发        cmp wN,#2; b.cond（状态来自全局变量）      ->  b.cond 改同目标 b
  [wp]    去写保护
    8. 写保护闸门         and;cmp#4;b.eq;cmp#1;b.ne;adrp                 ->  b.ne 改 nop
                          （带 CCCI 反证 + 命中多处中止；Ace6 实机确认这条是必要的）
    9. UFS 门控读         ioctl 函数内 ldr wN,[sp,#X]; cbz wN        ->  mov wN,#1
    9. ioctl 参数         mov w0,#0x120 … movk #0xc200; ldr w2      ->  mov w2,#0
  [deep]  免授权深刷
   10. 槽位表边界         bti c; mov w3,w0; cmp w0,#2; b.lo        ->  b.lo 改同目标 b
   11. bl2 安全校验       bl2_ext 内 stp;mov x29,sp;bl;bl;and w0,#1  ->  打桩第 2 个 bl 目标

每一种都同时识别「待补」和「已补」两种形态：已打过的镜像会被如实报告为
「已存在」，重复运行不会误改，也不会因为补丁点消失而去找别的函数乱打。

用法:
    python3 patch_fakelock.py lk.img                   # 输出 lk_fakelock.img
    python3 patch_fakelock.py lk.img --check           # 只体检，不写文件
    python3 patch_fakelock.py lk.img --only lock,wp    # 只做部分类别
    python3 patch_fakelock.py lk.img --verify ref.img  # 与参照镜像逐字节比对
    python3 patch_fakelock.py lk.img -o out.img

依赖：Python 3.6+；不需要 capstone。
"""
import argparse
import hashlib
import os
import struct
import sys

MTK_MAGIC = 0x58881688
MTK_MAGIC2 = 0x58891689

PACIA = 0xD503233F
AUTIA = 0xD50323BF
RET = 0xD65F03C0
BTI_C = 0xD503245F
NOP = 0xD503201F
MOV_W0_0 = 0x52800000
STUB_RET0 = (MOV_W0_0, RET)
STUB4 = (0x52800028, 0xB9000008, 0x52800000, 0xD65F03C0)

# 默认只做「安全项」；deep（bl2 打桩）规则最虚，必须显式 --only 才做
CATS_DEFAULT = ('lock', 'orange', 'wp')
CATS = ('lock', 'orange', 'wp', 'deep')


# ============================ 基础 ============================
def u32(d, o):
    return struct.unpack_from('<I', d, o)[0]


def put(d, o, words):
    d[o:o + len(words) * 4] = b''.join(struct.pack('<I', w) for w in words)


def sext(v, bits):
    return v - (1 << bits) if v & (1 << (bits - 1)) else v


def bl_target(d, off):
    return off + sext(u32(d, off) & 0x3FFFFFF, 26) * 4


def bcond_target(d, off):
    return off + sext((u32(d, off) >> 5) & 0x7FFFF, 19) * 4


def enc_b(from_off, to_off):
    return 0x14000000 | (((to_off - from_off) >> 2) & 0x3FFFFFF)


# ============================ 指令判定 ============================
def is_pacia(w):
    return w == PACIA


def is_bl(w):
    return (w & 0xFC000000) == 0x94000000


def is_b(w):
    return (w & 0xFC000000) == 0x14000000


def is_bcond(w):
    return (w & 0xFF000010) == 0x54000000


def bcond_cond(w):
    return w & 0xF


def is_adrp(w):
    return (w & 0x9F000000) == 0x90000000


def adrp_rd(w):
    return w & 0x1F


def adrp_imm(w):
    return sext((((w >> 5) & 0x7FFFF) << 2) | ((w >> 29) & 0x3), 21)


def adrp_page(ins_off, w):
    """adrp 计算的页地址（以文件偏移为基准的相对值，只用于互相比较）"""
    return (ins_off & ~0xFFF) + (adrp_imm(w) << 12)


def is_stp_x29x30_pre(w):
    return ((w & 0xFFC00000) == 0xA9800000
            and (w & 0x1F) == 29 and ((w >> 10) & 0x1F) == 30)


def is_cmp_w_imm(w):
    return (w & 0xFF80001F) == 0x7100001F


def cmp_rn(w):
    return (w >> 5) & 0x1F


def cmp_imm(w):
    return ((w >> 10) & 0xFFF) << (((w >> 22) & 3) * 12)


def is_ldr_w(w):
    return (w & 0xFFC00000) == 0xB9400000


def is_ldrsw_x(w):
    return (w & 0xFFC00000) == 0xB9800000


def is_str_w(w):
    return (w & 0xFFC00000) == 0xB9000000


def rt_of(w):
    return w & 0x1F


def rn_of(w):
    return (w >> 5) & 0x1F


def off_of(w):
    return ((w >> 10) & 0xFFF) * 4


def is_movz(w):
    return (w & 0xFF800000) == 0x52800000


def movz_imm(w):
    return ((w >> 5) & 0xFFFF) << (((w >> 21) & 3) * 16)


def is_movk(w):
    return (w & 0xFF800000) == 0x72800000


def movk_imm(w):
    return ((w >> 5) & 0xFFFF) << (((w >> 21) & 3) * 16)


def is_mov_w_reg(w):
    """mov wD, wA"""
    return (w & 0xFFE0FFE0) == 0x2A0003E0


def is_mov_x0(w):
    """mov x0, xR"""
    return (w & 0xFFE0FFE0) == 0xAA0003E0


def is_add_x_sp(w):
    """add xD, sp, #imm"""
    return (w & 0xFFC003E0) == 0x910003E0


def add_imm(w):
    return (w >> 10) & 0xFFF


def is_cbz_w(w):
    return (w & 0x7F000000) == 0x34000000


def is_cset_w(w):
    """cset wD, cond（CSINC wD, wzr, wzr, !cond）"""
    return (w & 0x7FE00FE0) == 0x1A8007E0


def is_csel_w_eq(w):
    return (w & 0xFFE00C00) == 0x1A800000 and ((w >> 12) & 0xF) == 0


def field(w, hi, lo):
    return (w >> lo) & ((1 << (hi - lo + 1)) - 1)


def is_and_w0_imm(w):
    return (w & 0x7F800000) == 0x12000000 and (w & 0x1F) == 0


def state_read_kind(w):
    """状态读取指令：'ldr' 待补 / 'mov0' 已补 / None"""
    if is_ldr_w(w) or is_ldrsw_x(w):
        return 'ldr'
    if is_movz(w) and movz_imm(w) == 0:
        return 'mov0'
    return None


def is_stub_ret0(d, off):
    return u32(d, off) == STUB_RET0[0] and u32(d, off + 4) == STUB_RET0[1]


def is_stub4(d, off):
    return all(u32(d, off + i * 4) == STUB4[i] for i in range(4))


def find_all(d, needle):
    """字符串在镜像里的所有偏移"""
    out, i = [], 0
    while True:
        i = d.find(needle, i)
        if i < 0:
            return out
        out.append(i)
        i += 1


def is_add_x_imm(w):
    """add xD, xN, #imm"""
    return (w & 0xFF800000) == 0x91000000


def adrp_target(d, off):
    """adrp 计算的页地址（不含镜像基址）"""
    return (off & ~0xFFF) + (adrp_imm(u32(d, off)) << 12)


def has_incoming_ref(d, off, lo, hi):
    """off 这个地址有没有人引用：bl 目标或 4/8 字节指针都算。"""
    for a in range(lo, hi - 4, 4):
        if is_bl(u32(d, a)) and bl_target(d, a) == off:
            return True
    return struct.pack('<I', off) in d or struct.pack('<Q', off) in d


def find_head(d, off, back=0x1000):
    """往前找函数头。返回 (addr, kind)，kind ∈ pacia/stp/stub/None。"""
    lo = max(0, off - back)
    for a in range(off - 4, lo - 1, -4):
        w = u32(d, a)
        if is_pacia(w):
            return a, 'pacia'
        if is_stp_x29x30_pre(w):
            return a, 'stp'
        if a + 16 <= len(d) and is_stub4(d, a):
            return a, 'stub'
    return None, None


# ============================ MTK 容器 ============================
class LKImage:
    def __init__(self, data):
        self.data = bytearray(data)
        self.parts = []
        self._parse()

    def _parse(self):
        d = self.data
        off = 0
        while off + 0x40 <= len(d):
            if u32(d, off) != MTK_MAGIC:
                break
            size = u32(d, off + 4)
            name = bytes(d[off + 8:off + 16]).split(b'\x00')[0].decode('latin1', 'replace')
            if u32(d, off + 0x30) != MTK_MAGIC2:
                break
            hdr = u32(d, off + 0x34)
            if hdr == 0 or hdr > 0x1000:
                hdr = 0x200
            data_off = off + hdr
            if size == 0 or data_off + size > len(d):
                break
            self.parts.append((name, data_off, size))
            off = (data_off + size + 0xF) & ~0xF
        if not self.parts:
            self.parts = [('lk', 0x200, len(d) - 0x200)]

    def part(self, name):
        for n, o, s in self.parts:
            if n == name:
                return o, s
        return None, None


# ============================ 修补器 ============================
class Patcher:
    def __init__(self, img):
        self.img = img
        self.d = img.data
        self.plan = []       # (abs_off, words, name, desc)
        self.done = []       # (name, desc) 已存在
        self.miss = []       # (name, desc) 未找到/跳过
        self._seen = set()

    def add(self, off, words, name, desc):
        if off in self._seen:
            return
        self._seen.add(off)
        self.plan.append((off, tuple(words), name, desc))

    def ok(self, name, desc):
        self.done.append((name, desc))

    def no(self, name, desc):
        self.miss.append((name, desc))

    # ---------- 1. 全局状态读取 ----------
    def r_global_state(self, lo, hi):
        d = self.d
        pend, done, site = [], [], None
        for off in range(lo + 4, min(hi, len(d)) - 12, 4):
            w = u32(d, off)
            kind = state_read_kind(w)
            if not kind:
                continue
            rt = rt_of(w)
            a = u32(d, off - 4)
            base = rn_of(w) if kind == 'ldr' else rt
            if not (is_adrp(a) and adrp_rd(a) == base):
                continue
            c, b = u32(d, off + 4), u32(d, off + 8)
            if not (is_cmp_w_imm(c) and cmp_imm(c) == 3 and cmp_rn(c) == rt):
                continue
            if not (is_bcond(b) and bcond_cond(b) == 8):
                continue
            s = (adrp_page(off - 4, a) + off_of(w)) if kind == 'ldr' else None
            (pend if kind == 'ldr' else done).append((off, rt, s))
        if pend:
            off, rt, site = pend[0]
            self.add(off, [MOV_W0_0 | rt], '全局状态读取',
                     f'{off:#x}: ldr w{rt} -> mov w{rt},#0')
        elif done:
            off, rt, _ = done[0]
            site = None                      # 已打过桩，原始全局偏移已不可还原
            self.ok('全局状态读取', f'{off:#x}: 已是 mov w{rt},#0')
        else:
            self.no('全局状态读取', '未找到 adrp;ldr;cmp wN,#3;b.hi')
        return site

    # ---------- 2. 锁定状态查询 ----------
    def r_lock_state(self, lo, hi):
        d = self.d
        pend, done = [], []
        for off in range(lo, min(hi, len(d)) - 12, 4):
            w = u32(d, off)
            if not (is_bl(w) or w == MOV_W0_0):
                continue
            c, b = u32(d, off + 4), u32(d, off + 8)
            if not (is_cmp_w_imm(c) and cmp_imm(c) == 3 and cmp_rn(c) == 0):
                continue
            if not (is_bcond(b) and bcond_cond(b) == 8):
                continue
            head, kind = find_head(d, off)
            if head is None or off - head > 8 * 4:
                continue
            (pend if is_bl(w) else done).append(off)
        for off in pend[:2]:
            self.add(off, [MOV_W0_0], '锁定状态查询', f'{off:#x}: bl -> mov w0,#0')
        for off in done[:2]:
            self.ok('锁定状态查询', f'{off:#x}: 已是 mov w0,#0')
        if not pend and not done:
            self.no('锁定状态查询', '未找到 bl;cmp w0,#3;b.hi')

    # ---------- 3. 状态 getter ----------
    def r_state_getter(self, lo, hi, site):
        d = self.d
        pend, done = [], []
        for off in range(lo, min(hi, len(d)) - 20, 4):
            w = u32(d, off)
            # 待补：paciasp; adrp; ldr w0; autia; ret
            if site is not None and is_pacia(w):
                a, l = u32(d, off + 4), u32(d, off + 8)
                if not (is_adrp(a) and is_ldr_w(l)):
                    continue
                if rt_of(l) != 0 or rn_of(l) != adrp_rd(a):
                    continue
                if adrp_page(off + 4, a) + off_of(l) != site:
                    continue
                tail = u32(d, off + 12)
                if tail in (AUTIA, RET) and (tail == RET or u32(d, off + 16) == RET):
                    pend.append(off)
            # 已补：mov w0,#0; ret; ldr w0,[xN,#imm]（原 getter 残骸）; …ret
            elif w == MOV_W0_0 and u32(d, off + 4) == RET:
                l, tail = u32(d, off + 8), u32(d, off + 12)
                if not is_ldr_w(l) or rt_of(l) != 0:
                    continue
                if tail in (AUTIA, RET):
                    done.append(off)
        if pend:
            self.add(pend[0], list(STUB_RET0), '状态 getter',
                     f'{pend[0]:#x}: -> mov w0,#0; ret')
        elif done:
            self.ok('状态 getter', f'{done[0]:#x}: 已是 mov w0,#0; ret')
        else:
            self.no('状态 getter', '未找到同一全局变量的 getter')

    # ---------- 4. rpmb / 状态读取 ----------
    def r_rpmb(self, lo, hi):
        d = self.d
        for off in range(lo, min(hi, len(d)) - 40, 4):
            m, a, s, bl = (u32(d, off), u32(d, off + 4), u32(d, off + 8), u32(d, off + 12))
            if not (is_movz(m) and movz_imm(m) == 1):
                continue
            if not is_add_x_sp(a) or not is_str_w(s):
                continue
            if not is_bl(bl):
                continue
            imm = add_imm(a)
            if rt_of(s) != rt_of(m):
                continue
            if not (rn_of(s) in (31, rt_of(a)) and off_of(s) == imm):
                continue
            okseq = False
            for j in range(1, 7):
                p = off + 12 + j * 4
                lv, cv, sv = u32(d, p), u32(d, p + 4), u32(d, p + 8)
                if not is_ldr_w(lv) or off_of(lv) != imm or rn_of(lv) not in (31, rt_of(a)):
                    continue
                if is_cmp_w_imm(cv) and cmp_imm(cv) == 0 and is_cset_w(sv) and rt_of(sv) == 0:
                    okseq = True
                    break
            if not okseq:
                continue
            tgt = bl_target(d, off + 12)
            if is_stub_ret0(d, tgt):
                self.ok('rpmb 状态读取', f'{tgt:#x}: 已是 mov w0,#0; ret')
            else:
                self.add(tgt, list(STUB_RET0), 'rpmb 状态读取',
                         f'{tgt:#x}: 函数 -> mov w0,#0; ret')
            return
        self.no('rpmb 状态读取', '此固件无该结构（跳过）')

    # ---------- 5. csel 参数强制 ----------
    def r_csel(self, lo, hi):
        d = self.d
        for off in range(lo + 4, min(hi, len(d)) - 16, 4):
            c = u32(d, off)
            if not (is_cmp_w_imm(c) and cmp_imm(c) == 0):
                continue
            cs = u32(d, off + 4)
            if not is_csel_w_eq(cs):
                continue
            mv, bl = u32(d, off + 8), u32(d, off + 12)
            if not (is_mov_x0(mv) and rt_of(mv) == 0 and is_bl(bl)):
                continue
            rd, rn = field(cs, 4, 0), field(cs, 9, 5)
            self.add(off + 4, [0x2A0003E0 | (rn << 16) | rd], '条件选择',
                     f'{off + 4:#x}: csel w{rd},w{rn},… -> mov w{rd},w{rn}')
            return
        # 已补形态
        for off in range(lo + 4, min(hi, len(d)) - 16, 4):
            c = u32(d, off)
            if not (is_cmp_w_imm(c) and cmp_imm(c) == 0):
                continue
            mv = u32(d, off + 4)
            if is_mov_w_reg(mv) and is_mov_x0(u32(d, off + 8)) and is_bl(u32(d, off + 12)):
                self.ok('条件选择', f'{off + 4:#x}: 已是 mov w{field(mv, 4, 0)},w{field(mv, 20, 16)}')
                return
        self.no('条件选择', '此固件无该结构（跳过）')

    # ---------- 6. 状态写回校验 ----------
    def r_state_write(self, lo, hi):
        d = self.d
        for off in range(lo + 4, min(hi, len(d)) - 12, 4):
            c = u32(d, off)
            if not (is_cmp_w_imm(c) and cmp_imm(c) == 3):
                continue
            cs, st = u32(d, off + 4), u32(d, off + 8)
            if not (is_cset_w(cs) and is_str_w(st)):
                continue
            if rt_of(st) != rt_of(cs) or rn_of(st) == 31:
                continue
            head, kind = find_head(d, off)
            if head is None:
                continue
            if kind == 'stub':
                self.ok('状态写回校验', f'{head:#x}: 已是写回打桩')
                return
            if kind in ('pacia', 'stp'):
                self.add(head, list(STUB4), '状态写回校验',
                         f'{head:#x}: 函数头 -> mov w8,#1; str w8,[x0]; mov w0,#0; ret')
                return
        self.no('状态写回校验', '此固件无该结构（跳过）')

    # ---------- 7. Orange 黄字门 ----------
    def _from_global(self, off, rn):
        d = self.d
        for k in range(1, 9):
            p = off - k * 4
            if p < 4:
                return False
            w = u32(d, p)
            if (is_ldr_w(w) or is_ldrsw_x(w)) and rt_of(w) == rn:
                a = u32(d, p - 4)
                return is_adrp(a) and adrp_rd(a) == rn_of(w)
        return False

    def r_orange(self, lo, hi):
        d = self.d
        pend, done = [], []
        for off in range(lo + 8, min(hi, len(d)) - 12, 4):
            c = u32(d, off)
            if not (is_cmp_w_imm(c) and cmp_imm(c) == 2):
                continue
            rn = cmp_rn(c)
            b = u32(d, off + 4)
            if not (is_bcond(b) and bcond_cond(b) != 0) and not is_b(b):
                continue
            if not self._from_global(off, rn):
                continue
            has1 = any(is_cmp_w_imm(u32(d, off - k * 4)) and cmp_imm(u32(d, off - k * 4)) == 1
                       and cmp_rn(u32(d, off - k * 4)) == rn for k in range(1, 7))
            has_b = any(is_b(u32(d, off - k * 4)) for k in range(1, 7))
            nxt = u32(d, off + 8)
            leaf = is_pacia(nxt) or is_stp_x29x30_pre(nxt)
            if not (has1 and (leaf or has_b)):
                continue
            (pend if is_bcond(b) else done).append(off + 4)
        for off in pend:
            tgt = bcond_target(d, off)
            self.add(off, [enc_b(off, tgt)], 'Orange 警告',
                     f'{off:#x}: b.cond -> b {tgt:#x}')
        for off in done:
            self.ok('Orange 警告', f'{off:#x}: 已是无条件 b')
        if not pend and not done:
            self.no('Orange 警告', '未找到 cmp wN,#2 的黄字门（跳过）')

    # ---------- 写保护闸门（sec_write_protect_flow） ----------
    def r_wp_gate(self, lo, hi):
        """指令形状 + 反证 + 唯一性。

        Ace6 实机反证：这条 nop 是写保护生效的必要补丁（删掉后用户态就写不了 boot）。
        但同形状也会撞上 CCCI 日志函数（OPPO Pad 3 实测），所以：
          - 候选函数紧邻字符串落在 CCCI 那带、或函数体里有 CCCI → 跳过；
          - 命中多处 → 中止，不猜。
        """
        d = self.d
        ccci = find_all(d, b'CCCI')
        cands = []
        for off in range(lo + 4, min(hi, len(d)) - 28, 4):
            w = u32(d, off)
            if (w & 0x7F800000) != 0x12000000:          # and wN, xM, #imm
                continue
            rt = w & 0x1F
            c4, be, c1, gate = (u32(d, off + 4), u32(d, off + 8),
                                u32(d, off + 12), u32(d, off + 16))
            a, add = u32(d, off + 20), u32(d, off + 24)
            if not (is_cmp_w_imm(c4) and cmp_imm(c4) == 4 and cmp_rn(c4) == rt):
                continue
            if not (is_bcond(be) and bcond_cond(be) == 0):
                continue
            if not (is_cmp_w_imm(c1) and cmp_imm(c1) == 1 and cmp_rn(c1) == rt):
                continue
            if not (is_adrp(a) and is_add_x_imm(add)):
                continue
            if gate != NOP and not (is_bcond(gate) and bcond_cond(gate) == 1):
                continue

            target = adrp_target(d, off + 20) + add_imm(add)
            if any((target - c) % 0x1000 == 0 for c in ccci):
                continue
            head, _ = find_head(d, off)
            body = d[(head if head is not None else off):off + 0x400]
            if b'CCCI' in body:
                continue

            cands.append((off + 16, gate))

        if len(cands) > 1:
            raise SystemExit(
                f'[-] 写保护闸门命中 {len(cands)} 处，为安全起见中止（不猜）。\n'
                '    请把 lk.img 发给作者，确认后再打。')

        if not cands:
            self.no('写保护闸门', '未找到可信的闸门（跳过，不猜）')
        elif cands[0][1] == NOP:
            self.ok('写保护闸门', f'{cands[0][0]:#x}: 已是 nop')
        else:
            g = cands[0][0]
            self.add(g, [NOP], '写保护闸门', f'{g:#x}: b.ne -> nop（放行写保护流程）')

    # ---------- 8/9. UFS 门控 ----------
    def r_ufs(self, lo, hi):
        d = self.d
        cands = []
        for off in range(lo, min(hi, len(d)) - 40, 4):
            w = u32(d, off)
            if not (is_movz(w) and movz_imm(w) == 0x120 and rt_of(w) == 0):
                continue
            for j in range(1, 9):
                k = u32(d, off + j * 4)
                if is_movk(k) and movk_imm(k) == 0xC2000000 and rt_of(k) == 0:
                    cands.append((off, j))
                    break
        if not cands:
            self.no('UFS 写保护门控', '未找到 0xc200120 ioctl（跳过）')
            return

        # ioctl 参数 w2
        hit = None
        for ioff, j in cands:
            for k in range(1, j):
                a = ioff + k * 4
                w = u32(d, a)
                if is_ldr_w(w) and rt_of(w) == 2:
                    hit = ('pend', a)
                    break
                if w == 0x52800002 and rt_of(w) == 2:
                    hit = ('done', a)
                    break
            if hit:
                break
        if hit and hit[0] == 'pend':
            self.add(hit[1], [0x52800002], 'ioctl 参数',
                     f'{hit[1]:#x}: ldr w2 -> mov w2,#0')
        elif hit:
            self.ok('ioctl 参数', f'{hit[1]:#x}: 已是 mov w2,#0')
        else:
            self.no('ioctl 参数', 'ioctl 里未找到 w2 参数')

        # 门控 ldr wN,[sp,#X]; cbz wN
        ioff = cands[0][0]
        head, _ = find_head(d, ioff)
        lo2 = head if head is not None else lo
        gate = None
        for a in range(max(lo2, lo), ioff, 4):
            w = u32(d, a)
            c = u32(d, a + 4)
            if not is_cbz_w(c):
                continue
            if is_ldr_w(w) and rn_of(w) == 31 and rt_of(w) == rt_of(c):
                gate = ('pend', a, rt_of(w))
            elif is_movz(w) and movz_imm(w) == 1 and rt_of(w) == rt_of(c):
                gate = ('done', a, rt_of(w))
        if gate and gate[0] == 'pend':
            self.add(gate[1], [0x52800020 | gate[2]], 'UFS 门控',
                     f'{gate[1]:#x}: ldr w{gate[2]},[sp] -> mov w{gate[2]},#1')
        elif gate:
            self.ok('UFS 门控', f'{gate[1]:#x}: 已是 mov w{gate[2]},#1')
        else:
            self.no('UFS 门控', '未找到 ldr[sp];cbz 门控')

    # ---------- 10. 槽位表边界 ----------
    def r_slot_bounds(self, lo, hi):
        d = self.d
        pend, done = [], []
        for off in range(lo, min(hi, len(d)) - 16, 4):
            if u32(d, off) != BTI_C:
                continue
            m, c, b = u32(d, off + 4), u32(d, off + 8), u32(d, off + 12)
            if not (is_mov_w_reg(m) and field(m, 4, 0) == 3 and field(m, 20, 16) == 0):
                continue
            if not (is_cmp_w_imm(c) and cmp_imm(c) == 2 and cmp_rn(c) == 0):
                continue
            if not ((is_bcond(b) and bcond_cond(b) == 3) or is_b(b)):
                continue
            (pend if is_bcond(b) else done).append(off + 12)
        for off in pend:
            tgt = bcond_target(d, off)
            self.add(off, [enc_b(off, tgt)], '槽位表边界',
                     f'{off:#x}: b.lo -> b {tgt:#x}')
        for off in done:
            self.ok('槽位表边界', f'{off:#x}: 已是无条件 b')
        if not pend and not done:
            self.no('槽位表边界', '未找到 bti c;mov w3,w0;cmp #2;b.lo（跳过）')

    # ---------- 11. bl2 安全校验 ----------
    def r_bl2(self, lo, hi):
        d = self.d
        for off in range(lo, min(hi, len(d)) - 20, 4):
            if not is_stp_x29x30_pre(u32(d, off)):
                continue
            a = u32(d, off + 4)
            if not (is_add_x_sp(a) and rt_of(a) == 29 and add_imm(a) == 0):
                continue
            if not is_bl(u32(d, off + 8)) or not is_bl(u32(d, off + 12)):
                continue
            if not is_and_w0_imm(u32(d, off + 16)):
                continue
            tgt = bl_target(d, off + 12)
            if is_stub_ret0(d, tgt):
                self.ok('bl2 安全校验', f'{tgt:#x}: 已是 mov w0,#0; ret')
            else:
                self.add(tgt, list(STUB_RET0), 'bl2 安全校验',
                         f'{tgt:#x}: 安全校验函数 -> mov w0,#0; ret')
            return
        self.no('bl2 安全校验', '此固件无该结构（跳过）')

    # ---------- 汇总 ----------
    def run(self, cats):
        lk_off, lk_size = self.img.part('lk')
        if lk_off is None:
            raise SystemExit('[-] 镜像里没有 lk 分区')
        bl2_off, bl2_size = self.img.part('bl2_ext')
        lk_hi = lk_off + lk_size

        site = None
        if 'lock' in cats:
            site = self.r_global_state(lk_off, lk_hi)
            self.r_lock_state(lk_off, lk_hi)
            self.r_state_getter(lk_off, lk_hi, site)
            self.r_rpmb(lk_off, lk_hi)
            self.r_csel(lk_off, lk_hi)
            self.r_state_write(lk_off, lk_hi)
        if 'orange' in cats:
            self.r_orange(lk_off, lk_hi)
        if 'wp' in cats:
            self.r_wp_gate(lk_off, lk_hi)
            self.r_ufs(lk_off, lk_hi)
        if 'deep' in cats:
            self.r_slot_bounds(lk_off, lk_hi)
            if bl2_off is not None:
                self.r_bl2(bl2_off, bl2_off + bl2_size)
        return self.plan


def main():
    ap = argparse.ArgumentParser(description='MTK LK 伪回锁修补（绿厂系 · 语义定位）')
    ap.add_argument('image')
    ap.add_argument('-o', '--output', default='lk_fakelock.img')
    ap.add_argument('--check', action='store_true', help='只检测，不写文件')
    ap.add_argument('--only', default=','.join(CATS_DEFAULT),
                    help='类别: lock,orange,wp,deep（逗号分隔，默认全部）')
    ap.add_argument('--verify', help='与参照镜像逐字节比对')
    args = ap.parse_args()

    cats = [c.strip() for c in args.only.split(',') if c.strip()]
    bad = [c for c in cats if c not in CATS]
    if bad:
        raise SystemExit(f'[-] 未知类别: {bad}（可选 {list(CATS)}）')
    if not os.path.isfile(args.image):
        raise SystemExit(f'[-] 文件不存在: {args.image}')

    raw = open(args.image, 'rb').read()
    img = LKImage(raw)

    print('=' * 68)
    print(' MTK LK 伪回锁修补（绿厂系 · 语义定位）')
    print(' 纯免费公开脚本 · 禁止倒卖；若你为它付过钱，说明你被骗了')
    print('=' * 68)
    print(f' 镜像: {args.image}  ({len(raw)} 字节)')
    for n, o, s in img.parts:
        print(f'   {n:<10} @{o:#08x}  {s:#08x}')

    p = Patcher(img)
    plan = p.run(cats)

    print('\n待修补:')
    if not plan:
        print('   （无）')
    for off, words, name, desc in plan:
        print(f'   [{name}] {desc}')

    if p.done:
        print('\n已存在（之前已打过）:')
        for name, desc in p.done:
            print(f'   [{name}] {desc}')

    if p.miss:
        print('\n跳过:')
        for name, desc in p.miss:
            print(f'   [{name}] {desc}')

    out = bytearray(raw)
    for off, words, name, desc in plan:
        put(out, off, words)

    changed = sum(1 for i in range(len(raw)) if raw[i] != out[i])
    print(f'\n共 {len(plan)} 处待补，改写 {changed} 字节')

    if args.verify:
        ref = open(args.verify, 'rb').read()
        n = min(len(ref), len(out))
        diff = [i for i in range(n) if ref[i] != out[i]]
        print(f'比对参照 {os.path.basename(args.verify)}: 差异 {len(diff)} 字节')
        if diff:
            for i in diff[:24]:
                print(f'   {i:#08x}: 参照 {ref[i]:02x}  本脚本 {out[i]:02x}')
        else:
            print('   ✔ 逐字节一致')
    print(f'sha256: {hashlib.sha256(bytes(out)).hexdigest()}')

    if args.check:
        print('\n[--check] 未写文件')
        return 0

    with open(args.output, 'wb') as f:
        f.write(out)
    print(f'已输出: {args.output}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
