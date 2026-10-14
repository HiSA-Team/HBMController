#!/usr/bin/env python3
"""Generate stimulus and reference for nmp_head_engine_tb (decode step, one KV head).

One KV head (K_h, V_h) is shared by G query heads q_0 .. q_{G-1} (--g, default 1:
MHA). Two element formats (--dtype):
  fp16   : q, K, V in fp16 (the v1 datapath)
  mxint8 : q, K, V in MXINT8 of the OCP Microscaling standard v1.0: blocks of 32
           consecutive elements share one E8M0 scale X = 2^E, every element is
           an int8 P read as P/64, so value = P * 2^(E - 6). At int8 a block is
           exactly one 32 B beat of a pseudo-channel.

Writes, in --out-dir (default: current directory). B = d / (elements per beat)
blocks per token: 8 at fp16, 4 at mxint8 (d = 128).
  nmp_seq_len.hex : one line, S in hex
  nmp_g.hex       : one line, G in hex
  nmp_q.hex       : G*B lines, q_g as B beats, head after head (line B*g + j = block j of q_g)
  nmp_k.hex       : B*S lines, K_h block by block (token-major: line B*t + j = block j of k_t)
  nmp_v.hex       : B*S lines, V_h in the same layout
  nmp_scores.hex  : G*S lines, s'_t of head g at line S*g + t, 32-bit two's complement
                    words in Q15.16 (what the engine writes into its score buffer
                    during pass K, before the softmax)
  nmp_otilde.hex  : G*d lines, o~_i of head g at line d*g + i, o~_i = sum_t p_t * v_t[i]
                    as fp32 bit patterns (what the engine streams out on o_o: the
                    UNNORMALISED head output)
  nmp_lm.hex      : 2*G lines, for head g: l as an fp32 bit pattern (line 2g) and m as
                    a 32-bit Q15.16 word (line 2g + 1)
  nmp_ref.hex     : G*d lines, o_h = o~ / l = softmax(q.K^T / sqrt(d)) . V as fp32 bit
                    patterns - the end to end reference, reconstructed by the consumer
mxint8 only, the block scales as E8M0 codes (E + 127, one byte each):
  nmp_q_scale.hex : G lines, line g = the B scales of q_g (block j at byte j)
  nmp_k_scale.hex : the scale beats of K_h, 32 scales per line, grouped per pseudo-channel:
                    block b = B*t + j of the pass is on PS p = b % 2, as block n = b // 2
                    of that PS; its scale is byte n % 32 of line 2 * (n // 32) + p.
                    2 * ceil(B*S / 64) lines (a window that is not full is padded with 0)
  nmp_v_scale.hex : same layout for V_h
With G = 1 and --dtype fp16 the files of the v1 testbench are unchanged.

Beat format: element i occupies bits [w*i + w-1 : w*i] of the 256-bit word (w = 16
at fp16, 8 at mxint8), so the first hex digits of a line are the last element (the
same convention as the DUT). Scale lines: byte k at bits [8k+7 : 8k].

The reference is the arithmetic of the datapath, bit for bit:
  * fp16: fp16 x fp16 products are exact integers (11 x 11 bit significands);
    every product is aligned to a fixed-point grid with ACC_FRAC fractional bits
    (shift left, or shift right with truncation toward zero) and summed as a
    plain integer: exact and order independent;
  * mxint8, pass K: the 32 int8 x int8 products of a block are summed as an
    exact integer; the block sum is aligned to the grid ONCE, by the two block
    scales (shift left, or right with truncation toward zero), and the aligned
    block sums of a token are added as plain integers;
  * mxint8, pass V: p_t (Q1.31) times the int8 element is exact; each product
    is aligned to the grid by the block scale of v (truncation toward zero) and
    accumulated as above;
  * a score is the accumulator multiplied by the exact constant
    C = log2(e)/sqrt(d) in Q0.32 and shifted back to Q15.16 (floor), saturating;
  * the softmax is in base 2 and entirely integer: m' = max s'_t,
    p_t = 2^(s'_t - m') in unsigned Q1.31 from the same 256-entry interpolated
    table the RTL uses, l = sum_t p_t as a plain integer (no rounding at all);
  * in the fp16 V pass p_t (already Q1.31) is multiplied exactly by v (11-bit
    significand), aligned and accumulated as above;
  * an output is the accumulator converted to fp32 and nothing else: the engine
    emits (o~, l, m) and whoever consumes the head does o = o~ / l. That last
    division is the only floating point operation in the whole chain and it
    happens outside the accelerator.

Accuracy: the script also computes softmax(q.K^T / sqrt(d)) . V in float64 from the
drawn values (before any quantization to the element format) and prints the error
of the engine reference against it.
"""
import argparse
import math
import os
import struct
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from nmp_gen_exp2_lut import build as exp2_build, IDX_W, REM_W, OUT_FRAC   # noqa: E402

DTYPE = "fp16"                    # overridden by --dtype; see set_format()
D_HEAD = 128                      # overridden by --d-head; see set_d_head()
ELEM_PER_BEAT = 16                # 16 at fp16, 32 at mxint8
BLK_PER_ROW = D_HEAD // ELEM_PER_BEAT
ACC_FRAC = 32                     # P_NMP_ACC_FRAC
ACC_W = 64                        # P_NMP_ACC_W
P_EXP = -21                       # p_fixed * 2^-31 = sig * 2^(exp - 10)

# MXINT8 (OCP MX v1.0): blocks of 32 elements, E8M0 scale, int8 element read as P/64
MX_BLOCK = 32
MX_ELEM_FRAC = 6                  # element value = P * 2^-6
MX_E_MIN = -127                   # E8M0 range; code = E + 127
MX_E_MAX = 127
MX_PSH_GUARD = 8                  # P_NMP_MX_PSH_GUARD (pass V, unless --mx-v-postshift)

# Step 2: the scale and the change of base folded into one Q0.32 constant,
# the same literal the RTL carries as LP_SCALE
SCALE_Q32 = 0x20A4FB7B            # log2(e)/sqrt(d); recomputed by set_d_head()
SCALE_FRAC = 32
SCORE_FRAC = 16                   # s' is Q15.16
SCORE_W = 32
SCORE_SHIFT = ACC_FRAC + SCALE_FRAC - SCORE_FRAC          # 48

EXP2_VAL, EXP2_DLT = exp2_build()


def f32(x):
    return np.float32(x)


def fp16_bits(v):
    return int(np.array(v, dtype=np.float16).view(np.uint16))


def fp32_bits(x):
    return struct.unpack("<I", struct.pack("<f", float(x)))[0]


def bits_fp32(b):
    return struct.unpack("<f", struct.pack("<I", b & 0xFFFFFFFF))[0]


def fp16_decode(h):
    """fp16 bit pattern -> (sign, significand 11 bit, exponent) with value = sig * 2^(exp-10)."""
    s = (h >> 15) & 1
    e = (h >> 10) & 0x1F
    m = h & 0x3FF
    if e == 0:
        return s, m, -14
    return s, m | 0x400, e - 15


def aligned(sig_a, exp_a, sig_b, exp_b):
    """|product| placed on the accumulator grid, as a Python int (exact or truncated)."""
    prod = sig_a * sig_b
    sh = exp_a + exp_b - 20 + ACC_FRAC
    if sh >= 0:
        val = prod << sh
        assert val < (1 << (ACC_W - 1)), "aligned product does not fit in the accumulator"
        return val
    return prod >> (-sh)


def acc_to_fp32_bits(acc):
    """Fixed-point accumulator (value acc / 2^ACC_FRAC) -> fp32 bits, round to nearest even."""
    if acc == 0:
        return 0
    s = 1 if acc < 0 else 0
    mag = -acc if acc < 0 else acc
    msb = mag.bit_length() - 1
    if msb > 23:
        drop = msb - 23
        m24 = mag >> drop
        rest = mag & ((1 << drop) - 1)
        half = 1 << (drop - 1)
        if rest > half or (rest == half and (m24 & 1)):
            m24 += 1
            if m24 == (1 << 24):
                m24 = 1 << 23
                msb += 1
    elif msb == 23:
        m24 = mag
    else:
        m24 = mag << (23 - msb)
    e32 = msb - ACC_FRAC + 127
    if e32 >= 255:
        return (s << 31) | (0xFF << 23)
    if e32 <= 0:
        return s << 31
    return (s << 31) | (e32 << 23) | (m24 & 0x7FFFFF)


def scale_score(acc):
    """Accumulator (Q31.32) -> s' (Q15.16 signed), exactly as the RTL scaling block.

    Python's >> on a negative int already floors, which is what >>> does on a
    two's complement word, so the two cannot disagree.
    """
    shifted = (acc * SCALE_Q32) >> SCORE_SHIFT
    hi = (1 << (SCORE_W - 1)) - 1
    lo = -(1 << (SCORE_W - 1))
    if shifted > hi:
        return hi, True
    if shifted < lo:
        return lo, True
    return shifted, False


def exp2_q31(x):
    """x = s' - m' in Q15.16, x <= 0  ->  2^x in unsigned Q1.31, exactly as nmp_exp2."""
    if x > 0:                      # cannot happen, m' is the maximum
        x = 0
    n = x >> SCORE_FRAC            # floor toward -infinity, like slicing the top bits
    f = x - (n << SCORE_FRAC)      # 0 .. 2^SCORE_FRAC - 1
    nsh = -n
    if nsh >= OUT_FRAC + 1:        # below the resolution of Q1.31
        return 0
    i = f >> REM_W
    r = f & ((1 << REM_W) - 1)
    y = EXP2_VAL[i] + ((EXP2_DLT[i] * r) >> REM_W)
    return y >> nsh


def beat_hex(vals16):
    """16 fp16 values -> 64 hex digits, element 15 first."""
    assert len(vals16) == ELEM_PER_BEAT
    word = 0
    for i, v in enumerate(vals16):
        word |= fp16_bits(v) << (16 * i)
    return f"{word:064x}"


# ---------------------------------------------------------------------------
# MXINT8
# ---------------------------------------------------------------------------

def mx_quantize(x):
    """Rows of x (..., d) -> MXINT8: (P int8 values as int64, E per block).

    OCP MX v1.0 conversion with INT8 elements: per block of 32 elements
    E = floor(log2(max |v|)) (emax of INT8 is 0), clamped to the E8M0 range;
    P = v / 2^E * 64 rounded to nearest even and saturated to [-128, 127].
    A block of zeros gets the smallest scale (E8M0 code 0).
    """
    x = np.asarray(x, dtype=np.float64)
    shape = x.shape
    blocks = x.reshape(-1, MX_BLOCK)
    amax = np.max(np.abs(blocks), axis=1)
    E = np.full(blocks.shape[0], MX_E_MIN, dtype=np.int64)
    nz = amax > 0
    E[nz] = np.frexp(amax[nz])[1] - 1          # amax = m * 2^e, m in [0.5, 1): floor(log2) = e - 1
    E = np.clip(E, MX_E_MIN, MX_E_MAX)
    P = np.rint(blocks * np.exp2(MX_ELEM_FRAC - E)[:, None])
    P = np.clip(P, -128, 127).astype(np.int64)
    nblk = shape[-1] // MX_BLOCK
    return P.reshape(shape), E.reshape(shape[:-1] + (nblk,))


def mx_dequantize(P, E):
    """MXINT8 back to float64: value = P * 2^(E - 6)."""
    Eel = np.repeat(E, MX_BLOCK, axis=-1)
    return P.astype(np.float64) * np.exp2(Eel - MX_ELEM_FRAC)


def shift_tz(x, sh):
    """x * 2^sh on Python ints: shift left, or right with truncation toward zero."""
    if sh >= 0:
        return x << sh
    return -((-x) >> (-sh)) if x < 0 else x >> (-sh)


def shift_tz_np(x, sh):
    """Element-wise shift_tz on int64 arrays (right shifts of 63 or more give 0)."""
    mag = np.abs(x)
    left = mag << np.clip(sh, 0, 62)
    right = np.where(-sh >= 63, 0, mag >> np.clip(-sh, 0, 62))
    out = np.where(sh >= 0, left, right)
    return np.where(x < 0, -out, out)


def beat_hex_i8(vals32):
    """32 int8 values -> 64 hex digits, element 31 first."""
    assert len(vals32) == ELEM_PER_BEAT
    word = 0
    for i, v in enumerate(vals32):
        word |= (int(v) & 0xFF) << (8 * i)
    return f"{word:064x}"


def scale_lines(E):
    """Block exponents in block order -> lines of 32 E8M0 codes, block b at byte b % 32."""
    codes = [int(e) + 127 for e in np.ravel(E)]
    lines = []
    for base in range(0, len(codes), 32):
        word = 0
        for k, c in enumerate(codes[base:base + 32]):
            word |= c << (8 * k)
        lines.append(f"{word:064x}")
    return lines


def scale_lines_pc(E):
    """Block exponents of a K or V region, in block order -> scale beats grouped per PS.

    Block b is on PS b % 2 as its block n = b // 2; window w = n // 32 of PS p is
    line 2w + p, and the scale of block n is its byte n % 32.
    """
    codes = [int(e) + 127 for e in np.ravel(E)]
    n_ps = (len(codes) + 1) // 2
    n_win = (n_ps + MX_BLOCK - 1) // MX_BLOCK
    words = [0] * (2 * n_win)
    for b, c in enumerate(codes):
        p, n = b % 2, b // 2
        words[2 * (n // MX_BLOCK) + p] |= c << (8 * (n % MX_BLOCK))
    return [f"{w:064x}" for w in words]


def reference_mxint8(qP, qE, KP, KE, VP, VE, v_preshift=True):
    """MXINT8 q, K, V -> (scores, o~, l, m, o) with the same outputs as reference().

    Pass K: the block sum of the 32 int8 products is exact; it is aligned to
    the grid once by 2^(Eq + Ek - 12) (both elements are read as P/64), i.e. a
    shift of Eq + Ek - 12 + ACC_FRAC. Pass V: p_t (Q1.31) times the int8
    element is exact; it is aligned by 2^(Ev - 6 - 31), i.e. a shift of
    Ev - 37 + ACC_FRAC.
    With v_preshift (the RTL default; v_preshift=False is the define
    NMP_MX_V_POSTSHIFT) the shift is applied to p_t first, with MX_PSH_GUARD
    guard bits, and the guard bits are dropped after the product: identical
    for shifts >= -MX_PSH_GUARD, otherwise the bits of p_t below the guard
    bits are lost before the product.
    """
    S = KP.shape[0]
    B = BLK_PER_ROW
    acc_lo, acc_hi = -(1 << (ACC_W - 1)), (1 << (ACC_W - 1)) - 1

    # pass K: exact block sums, one alignment per block, exact integer sum per token
    part = (KP * qP[None, :]).reshape(S, B, MX_BLOCK).sum(axis=2)          # |.| <= 2^19
    sh_k = qE[None, :] + KE - 2 * MX_ELEM_FRAC + ACC_FRAC
    s_bits = []
    s_val = []
    n_sat = 0
    for t in range(S):
        acc = 0
        for j in range(B):
            term = shift_tz(int(part[t, j]), int(sh_k[t, j]))
            assert acc_lo <= term <= acc_hi, "aligned block sum does not fit in the accumulator"
            acc += term
        assert acc_lo <= acc <= acc_hi, "score accumulator overflow"
        sv, sat = scale_score(acc)
        n_sat += sat
        s_bits.append(sv & 0xFFFFFFFF)
        s_val.append(sv)

    # softmax in base 2, all integer: m' = max s', p = 2^(s' - m'), l = sum p
    m = max(s_val)
    p_q31 = [exp2_q31(s - m) for s in s_val]
    l = sum(p_q31)

    # pass V: p_t times the int8 element, exact; one shift per product by the block scale of v
    pq = np.array(p_q31, dtype=np.int64)
    sh_v = np.repeat(VE - MX_ELEM_FRAC - 31 + ACC_FRAC, MX_BLOCK, axis=1)   # (S, d)
    assert sh_v.max() <= 24, "aligned product does not fit in the accumulator"   # |p * P| < 2^38
    terms = shift_tz_np(VP * pq[:, None], sh_v)
    if v_preshift:
        # p_sh = p * 2^(sh + G), floor (p >= 0); value = sign(P) * floor(p_sh * |P| / 2^G)
        rsh = np.clip(-(sh_v + MX_PSH_GUARD), 0, 63)
        p_sh = np.where(-(sh_v + MX_PSH_GUARD) >= 63, 0, pq[:, None] >> rsh)
        mag = (p_sh * np.abs(VP)) >> MX_PSH_GUARD
        terms = np.where(sh_v >= -MX_PSH_GUARD, terms, np.where(VP < 0, -mag, mag))
    o_acc = [sum(terms[:, i].tolist()) for i in range(D_HEAD)]
    assert all(acc_lo <= a <= acc_hi for a in o_acc), "output accumulator overflow"

    ot_bits = [acc_to_fp32_bits(o_acc[i]) for i in range(D_HEAD)]
    l_bits  = acc_to_fp32_bits(l << 1)
    m_word  = m & 0xFFFFFFFF

    l_real = bits_fp32(l_bits)
    o_bits = []
    for i in range(D_HEAD):
        ov = f32(np.float64(bits_fp32(ot_bits[i])) / np.float64(l_real))
        o_bits.append(fp32_bits(ov))
    return s_bits, ot_bits, l_bits, m_word, o_bits, m / float(1 << SCORE_FRAC), l_real, n_sat


# ---------------------------------------------------------------------------


def reference(q, K, V):
    """q: (d,) fp16 ; K, V: (S, d) fp16 -> (scores fp32 bits, o fp32 bits), v1 arithmetic."""
    S = K.shape[0]
    qd = [fp16_decode(fp16_bits(x)) for x in q]
    Kd = [[fp16_decode(fp16_bits(x)) for x in row] for row in K]
    Vd = [[fp16_decode(fp16_bits(x)) for x in row] for row in V]

    # pass K: exact integer accumulation of the 128 aligned products, then s' = acc * C
    s_bits = []
    s_val = []
    n_sat = 0
    for t in range(S):
        acc = 0
        for i in range(D_HEAD):
            sa, ga, ea = qd[i]
            sb, gb, eb = Kd[t][i]
            term = aligned(ga, ea, gb, eb)
            acc += -term if (sa ^ sb) else term
        sv, sat = scale_score(acc)
        n_sat += sat
        s_bits.append(sv & 0xFFFFFFFF)
        s_val.append(sv)

    # softmax in base 2, all integer: m' = max s', p = 2^(s' - m'), l = sum p
    m = max(s_val)
    p_q31 = [exp2_q31(s - m) for s in s_val]
    l = sum(p_q31)

    # pass V: p_t already in Q1.31 times v, exact integer accumulation
    o_acc = [0] * D_HEAD
    for t in range(S):
        pq = p_q31[t]
        for i in range(D_HEAD):
            sv_, gv, ev = Vd[t][i]
            term = aligned(pq, P_EXP, gv, ev)
            o_acc[i] += -term if sv_ else term

    # what the engine actually emits: o~ in fp32, l in fp32, m in Q15.16.
    # l is an exact integer in Q1.31; acc_to_fp32_bits reads a Q_.32 word, so it
    # is doubled on the way in, exactly like the RTL does.
    ot_bits = [acc_to_fp32_bits(o_acc[i]) for i in range(D_HEAD)]
    l_bits  = acc_to_fp32_bits(l << 1)
    m_word  = m & 0xFFFFFFFF

    # what the consumer reconstructs: o = o~ / l, in fp32
    l_real = bits_fp32(l_bits)
    o_bits = []
    for i in range(D_HEAD):
        ov = f32(np.float64(bits_fp32(ot_bits[i])) / np.float64(l_real))
        o_bits.append(fp32_bits(ov))
    return s_bits, ot_bits, l_bits, m_word, o_bits, m / float(1 << SCORE_FRAC), l_real, n_sat


def attention_f64(q, K, V):
    """softmax(q.K^T / sqrt(d)) . V in float64, from the values as drawn."""
    q = np.asarray(q, dtype=np.float64)
    K = np.asarray(K, dtype=np.float64)
    V = np.asarray(V, dtype=np.float64)
    s = K @ q / math.sqrt(D_HEAD)
    p = np.exp(s - np.max(s))
    return (p @ V) / np.sum(p)


def set_format(dtype):
    """Element format: sets the number of elements in a 32 B beat."""
    global DTYPE, ELEM_PER_BEAT
    DTYPE = dtype
    ELEM_PER_BEAT = 16 if dtype == "fp16" else MX_BLOCK


def set_d_head(d):
    """Point every d-dependent constant at a new head dimension.

    d must be a power of two: the RTL splits the block offset as
    {token, block} with a $clog2(BLK_PER_ROW)-wide block field. The scale
    constant is the SAME formula the RTL uses (see P_NMP_SCALE_Q32 in
    nmp_accelerator.svh); at d = 128 it reproduces 0x20A4FB7B exactly.
    """
    global D_HEAD, BLK_PER_ROW, SCALE_Q32
    if d & (d - 1):
        raise SystemExit(f"--d-head {d}: must be a power of two")
    if d % ELEM_PER_BEAT:
        raise SystemExit(f"--d-head {d}: must be a multiple of {ELEM_PER_BEAT}")
    D_HEAD      = d
    BLK_PER_ROW = d // ELEM_PER_BEAT
    SCALE_Q32   = int(round(math.log2(math.e) / math.sqrt(d) * (1 << 32)))
    known = {64: 0x2E2A8ECA, 128: 0x20A4FB7B, 256: 0x17154765,
             512: 0x10527DBE, 1024: 0x0B8AA3B3}
    if d in known and SCALE_Q32 != known[d]:
        raise SystemExit(f"scale constant does not match the RTL for d={d}: "
                         f"0x{SCALE_Q32:08X} != 0x{known[d]:08X}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seq-len", type=int, default=256, help="S, tokens in the context (up to P_NMP_MAX_SEQ_LEN)")
    ap.add_argument("--d-head", type=int, default=128,
                    help="head dimension d (power of two: 64, 128, 256, 512). "
                         "Must match P_NMP_D_HEAD in nmp_accelerator.svh")
    ap.add_argument("--dtype", default="fp16", choices=["fp16", "mxint8"],
                    help="element format of q, K and V: fp16, or MXINT8 (OCP MX, 32-element blocks)")
    ap.add_argument("--g", type=int, default=1,
                    help="G, query heads sharing the KV head (1: MHA)")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--out-dir", default=".")
    ap.add_argument("--dist", default="normal", choices=["normal", "wide", "extreme"],
                    help="normal: N(0,1); wide: log-normal magnitudes over ~8 decades; "
                         "extreme: wide plus zeros, fp16 subnormals and values up to ~1e4")
    ap.add_argument("--mx-v-postshift", action="store_true",
                    help="MXINT8 pass V with each product shifted after the multiplication "
                         "(RTL define NMP_MX_V_POSTSHIFT)")
    args = ap.parse_args()

    set_format(args.dtype)
    set_d_head(args.d_head)
    S = args.seq_len
    G = args.g
    assert 1 <= S <= 65536, "S above 65536: raise P_NMP_MAX_SEQ_LEN in the .svh as well"
    assert G >= 1, "--g must be at least 1"
    rng = np.random.default_rng(args.seed)

    # q, k ~ N(0,1): scores q.k/sqrt(d) ~ N(0,1), a realistic softmax spread
    def draw(shape):
        if args.dist == "normal":
            x = rng.standard_normal(shape)
        else:
            x = rng.standard_normal(shape) * np.exp(rng.uniform(-9, 5, shape))   # magnitudes 1e-4 .. 1e2
            if args.dist == "extreme":
                sel = rng.uniform(size=shape)
                x = np.where(sel < 0.05, 0.0, x)
                x = np.where((sel >= 0.05) & (sel < 0.10), rng.uniform(-6e-5, 6e-5, shape), x)   # fp16 subnormals
                x = np.where((sel >= 0.10) & (sel < 0.12), rng.uniform(-1e4, 1e4, shape), x)
        return x.astype(np.float16)
    # q_0, K, V are drawn in the same order as with a single head, so K and V do
    # not depend on G and G = 1 reproduces the single-head vectors; the other
    # query heads are drawn afterwards
    qs = [draw(D_HEAD)]
    K = draw((S, D_HEAD))
    V = draw((S, D_HEAD))
    for _ in range(1, G):
        qs.append(draw(D_HEAD))

    if DTYPE == "mxint8":
        KP, KE = mx_quantize(K)
        VP, VE = mx_quantize(V)
        qq = [mx_quantize(q) for q in qs]
        refs = [reference_mxint8(qP, qE, KP, KE, VP, VE, not args.mx_v_postshift) for (qP, qE) in qq]
    else:
        refs = [reference(q, K, V) for q in qs]

    # accuracy of the engine reference against float64 attention on the drawn values
    rel_err = []
    max_err = []
    for g in range(G):
        o_true = attention_f64(qs[g], K, V)
        o_eng = np.array([bits_fp32(b) for b in refs[g][4]], dtype=np.float64)
        rel_err.append(np.linalg.norm(o_eng - o_true) / np.linalg.norm(o_true))
        max_err.append(np.max(np.abs(o_eng - o_true)))

    os.makedirs(args.out_dir, exist_ok=True)

    def write(name, lines):
        with open(os.path.join(args.out_dir, name), "w") as f:
            for ln in lines:
                f.write(ln + "\n")

    write("nmp_seq_len.hex", [f"{S:x}"])
    write("nmp_g.hex", [f"{G:x}"])
    E_ = ELEM_PER_BEAT
    if DTYPE == "mxint8":
        write("nmp_q.hex", [beat_hex_i8(qP[j * E_:(j + 1) * E_]) for (qP, _) in qq for j in range(BLK_PER_ROW)])
        write("nmp_q_scale.hex", [scale_lines(qE)[0] for (_, qE) in qq])
        for name, P in (("nmp_k.hex", KP), ("nmp_v.hex", VP)):
            write(name, [beat_hex_i8(P[t, j * E_:(j + 1) * E_]) for t in range(S) for j in range(BLK_PER_ROW)])
        write("nmp_k_scale.hex", scale_lines_pc(KE))
        write("nmp_v_scale.hex", scale_lines_pc(VE))
    else:
        write("nmp_q.hex", [beat_hex(q[j * E_:(j + 1) * E_]) for q in qs for j in range(BLK_PER_ROW)])
        for name, M in (("nmp_k.hex", K), ("nmp_v.hex", V)):
            write(name, [beat_hex(M[t, j * E_:(j + 1) * E_]) for t in range(S) for j in range(BLK_PER_ROW)])
    write("nmp_scores.hex", [f"{r[0][t]:08x}" for r in refs for t in range(S)])
    write("nmp_otilde.hex", [f"{r[1][i]:08x}" for r in refs for i in range(D_HEAD)])
    write("nmp_lm.hex", [x for r in refs for x in (f"{r[2]:08x}", f"{r[3]:08x}")])
    write("nmp_ref.hex", [f"{r[4][i]:08x}" for r in refs for i in range(D_HEAD)])

    s_bits, ot_bits, l_bits, m_word, o_bits, m, l, n_sat = refs[0]
    o = [bits_fp32(b) for b in o_bits[:4]]
    print(f"S={S} seed={args.seed}  max score s'={m:.4f}  l={l:.4f}  saturated scores={n_sat}")
    print(f"o[0:4] = {o}")
    print(f"dtype={DTYPE} G={G}  error of o vs float64 attention: "
          f"relative L2 max over heads {max(rel_err):.3e}, max abs {max(max_err):.3e}")
    print(f"files written to {os.path.abspath(args.out_dir)}")


if __name__ == "__main__":
    main()
