#!/usr/bin/env python3
"""Host side of the U280 bring-up top: loads the traffic memory over PCIe and
checks the read returns. The address map is in traffic_memory.sv.

  sudo ./bringup_traffic.py write     load n writes per lane, then start from the VIO
  sudo ./bringup_traffic.py read      load the n reads of the same addresses, then start
  sudo ./bringup_traffic.py check     compare the results with the data written

Addresses and data depend only on --pattern, --seed and -n: give the same ones
to the three commands.
"""

import argparse
import ctypes
import glob
import mmap
import os
import random
import sys

LANES = 2
ENTRIES = 2048
RECORD_WORDS = 16           # 64 bytes, in 32-bit words
DATA_WORDS = 8              # 256 bits
REGION_WORDS = ENTRIES * RECORD_WORDS
BAR_BYTES = 1 << 20
RESULTS = LANES             # regions: requests PS0, PS1, results PS0, PS1

DFI_MHZ = 450
BEAT_BYTES = 32


def find_bar():
    found = []
    for dev in glob.glob("/sys/bus/pci/devices/*"):
        with open(dev + "/vendor") as f:
            vendor = int(f.read(), 16)
        bar = dev + "/resource0"
        if vendor == 0x10EE and os.path.exists(bar) and os.path.getsize(bar) == BAR_BYTES:
            found.append(bar)
    if len(found) != 1:
        sys.exit(f"{len(found)} Xilinx devices with a 1 MB BAR0 {found}: choose one with --bar")
    return found[0]


def open_bar(path):
    fd = os.open(path, os.O_RDWR | os.O_SYNC)
    mem = mmap.mmap(fd, BAR_BYTES)
    os.close(fd)
    # An array of 32-bit words: one bus access per word, as devmem does
    return (ctypes.c_uint32 * (BAR_BYTES // 4)).from_buffer(mem)


def word(region, index, offset=0):
    return region * REGION_WORDS + index * RECORD_WORDS + offset


def address_of(row, col, bank, lane):
    """Mapping policy 1 of the controller."""
    return row << 15 | col << 10 | bank << 3 | lane << 2


def addresses(pattern, seed, lane, n):
    if pattern == "seq":        # all the banks, then the next column: row hits
        return [address_of(i >> 9, (i >> 4) & 31, i & 15, lane) for i in range(n)]
    rng = random.Random(f"address {seed} {lane}")
    return [address_of(x >> 9, (x >> 4) & 31, x & 15, lane) for x in rng.sample(range(1 << 23), n)]


def data_of(seed, address):
    bits = random.Random(f"data {seed} {address}").getrandbits(32 * DATA_WORDS)
    return [(bits >> (32 * w)) & 0xFFFFFFFF for w in range(DATA_WORDS)]


def load(bar, args, read):
    for lane in range(LANES):
        for i, address in enumerate(addresses(args.pattern, args.seed, lane, args.n)):
            data = [0] * DATA_WORDS if read else data_of(args.seed, address)
            record = data + [address, int(read)]
            base = word(lane, i)
            for w, value in enumerate(record):
                bar[base + w] = value
            if bar[base:base + len(record)] != record:
                sys.exit(f"PS{lane} request {i}: the BAR does not read back what was written. "
                         "All ones means that memory access is off: setpci -s <device> COMMAND=0002:0002")
            if read:
                for w in range(DATA_WORDS):
                    bar[word(RESULTS + lane, i, w)] = 0
    print(f"{args.n} {'reads' if read else 'writes'} per lane loaded. "
          f"VIO: n_requests = {args.n}, start 0 -> 1 -> 0, wait for done = 3")


def check(bar, args):
    failed = False
    for lane in range(LANES):
        addrs = addresses(args.pattern, args.seed, lane, args.n)
        expected = [data_of(args.seed, a) for a in addrs]
        owner = {tuple(d): i for i, d in enumerate(expected)}
        wrong = []
        for i in range(args.n):
            base = word(RESULTS + lane, i)
            got = bar[base:base + DATA_WORDS]
            if got != expected[i]:
                wrong.append((i, got))

        print(f"PS{lane}: {args.n - len(wrong)}/{args.n} correct")
        for i, got in wrong[:args.show]:
            if not any(got):
                reason = "zero: no read return, or never written"
            elif tuple(got) in owner:
                reason = f"data of request {owner[tuple(got)]}"
            else:
                flipped = sum(bin(g ^ e).count("1") for g, e in zip(got, expected[i]))
                reason = f"{flipped} of 256 bits differ"
            a = addrs[i]
            print(f"  request {i} address 0x{a:08x} (row {a >> 15} col {a >> 10 & 31} bank {a >> 3 & 15}): {reason}")
            print("    expected " + " ".join(f"{v:08x}" for v in reversed(expected[i])))
            print("    read     " + " ".join(f"{v:08x}" for v in reversed(got)))
        failed |= bool(wrong)

        if args.cycles:
            cycles = args.cycles[lane]
            print(f"PS{lane}: {args.n * BEAT_BYTES * DFI_MHZ / cycles / 1000:.2f} GB/s, "
                  f"{100 * args.n / cycles:.1f}% of the peak")
    print("FAIL" if failed else "PASS")
    return int(failed)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["write", "read", "check"])
    parser.add_argument("-n", type=int, default=ENTRIES, help="requests per lane (default %(default)s)")
    parser.add_argument("--pattern", choices=["seq", "random"], default="seq")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--bar", help="resource0 file of the board (default: found by itself)")
    parser.add_argument("--show", type=int, default=5, help="wrong results printed per lane")
    parser.add_argument("--cycles", type=int, nargs=LANES, metavar=("PS0", "PS1"),
                        help="with check: cycles of the read run, from the VIO, to get the bandwidth")
    args = parser.parse_args()
    if not 1 <= args.n <= ENTRIES:
        parser.error(f"-n must be between 1 and {ENTRIES}")
    if args.cycles and min(args.cycles) < 1:
        parser.error("--cycles must be positive")

    bar = open_bar(args.bar or find_bar())
    if args.command == "check":
        return check(bar, args)
    load(bar, args, read=args.command == "read")
    return 0


if __name__ == "__main__":
    sys.exit(main())
