#!/usr/bin/env python3
"""Stimulus and expected outputs for nmp_lane_array_mxint8_tb (unit test of the MXINT8 lane array).

Writes, in --out-dir (default: current directory):
  nmp_lane8_stim.hex : 9 words per cycle, in this order: valid, mode (0 K, 1 V), beat (32 int8),
                       q block (32 int8), E8M0 code of the beat, E8M0 code of the q block,
                       p_t (Q1.31), token, block
  nmp_lane8_exp.hex  : 5 words per VALID beat, in input order: mode, token, block,
                       K partial (64-bit two's complement), V products (32 x 64 bits, lane i at [64i +: 64])

Expected values follow the arithmetic of utils/nmp_gen_vectors.py --dtype mxint8:
  K: sum_i Pq_i * Pk_i shifted by cq + ck - 234 (= Eq + Ek - 12 + ACC_FRAC)
  V: p_t shifted by cv - 132 + G first (G = 8 guard bits, floor), then
     sign(Pv) * floor(p_sh * |Pv| / 2^G)  (nmp_lane_array_mxint8_preshift)
  left shifts are exact, right shifts truncate toward zero.
With --v-postshift (RTL define NMP_MX_V_POSTSHIFT) V is p_t * Pv_i shifted by
cv - 132 (= Ev - 6 - 31 + ACC_FRAC), as nmp_gen_vectors.py --mx-v-postshift.
Scale codes are mostly in [110, 137] (realistic exponents), sometimes in [0, 40]
(deep right shifts); int8 values include -128, 127 and 0; p_t includes 0 and 1.0.
"""
import argparse
import os
import random

N_CYCLES = 4000                    # must match N in nmp_lane_array_mxint8_tb.sv
LO, HI = -(1 << 63), (1 << 63) - 1
PSH_GUARD = 8                      # P_NMP_MX_PSH_GUARD


def shift_tz(x, sh):
    if sh >= 0:
        return x << sh
    return -((-x) >> (-sh)) if x < 0 else x >> (-sh)


def v_preshift(p, b, sh):
    """p_t shifted by sh + G before the product, guard bits dropped after it."""
    p_sh = shift_tz(p, sh + PSH_GUARD)
    mag = (p_sh * abs(b)) >> PSH_GUARD
    return -mag if b < 0 else mag


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--out-dir", default=".")
    ap.add_argument("--v-postshift", action="store_true",
                    help="V products as nmp_lane_array_mxint8 (define NMP_MX_V_POSTSHIFT)")
    args = ap.parse_args()
    random.seed(args.seed)

    def i8():
        r = random.random()
        if r < 0.05:
            return -128
        if r < 0.10:
            return 127
        if r < 0.15:
            return 0
        return random.randint(-128, 127)

    def code():
        return random.randint(110, 137) if random.random() < 0.85 else random.randint(0, 40)

    def word(vals, w):
        x = 0
        for i, v in enumerate(vals):
            x |= (v & ((1 << w) - 1)) << (w * i)
        return x

    os.makedirs(args.out_dir, exist_ok=True)
    n_valid = 0
    with open(os.path.join(args.out_dir, "nmp_lane8_stim.hex"), "w") as fs, \
         open(os.path.join(args.out_dir, "nmp_lane8_exp.hex"), "w") as fe:
        for _ in range(N_CYCLES):
            valid = int(random.random() < 0.8)
            mode = random.randint(0, 1)
            d = [i8() for _ in range(32)]
            q = [i8() for _ in range(32)]
            c, cq = code(), code()
            r = random.random()
            p = 0 if r < 0.05 else (1 << 31) if r < 0.10 else random.randint(0, 1 << 31)
            tok, blk = random.randint(0, (1 << 16) - 1), random.randint(0, 3)
            ek, ev = 0, [0] * 32
            if mode == 0:
                ek = shift_tz(sum(a * b for a, b in zip(q, d)), cq + c - 234)
                assert LO <= ek <= HI
            else:
                if args.v_postshift:
                    ev = [shift_tz(p * b, c - 132) for b in d]
                else:
                    ev = [v_preshift(p, b, c - 132) for b in d]
                assert all(LO <= x <= HI for x in ev)
            fs.write(f"{valid:x} {mode:x} {word(d, 8):064x} {word(q, 8):064x} {c:02x} {cq:02x} "
                     f"{p:08x} {tok:04x} {blk:x}\n")
            if valid:
                n_valid += 1
                fe.write(f"{mode:x} {tok:04x} {blk:x} {ek & ((1 << 64) - 1):016x} {word(ev, 64):0512x}\n")
    print(f"{N_CYCLES} cycles, {n_valid} valid beats, seed {args.seed}")


if __name__ == "__main__":
    main()
