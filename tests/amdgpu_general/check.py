#!/usr/bin/env python3
"""Check the general amdgpu-native lowering against the CPU, without a GPU.

For every @kernel in a source file:
  1. mlrc --target=amdgpu-native produces the code object under test;
     llvm-objdump disassembles it (an instruction it cannot decode is a failure).
  2. mlrc --target=hip-amd prints the same kernel as C++, which is compiled for
     the CPU with -ffp-contract=off. This is the reference.
  3. Both run on the same random arguments over the same sparse random memory,
     and every byte they wrote must match, bit for bit.

The simulator also rejects machine code that happens to give the right answer
but is not safe on hardware: reading a register while a load into it is in
flight, reading a reciprocal before the fence it needs, overlapping operands of
v_mad_u64_u32, too many scalar operands in one instruction, or a register that
was never written.

The reference has C's integer rules: literals are `int` and uint32 arithmetic is
32 bits wide, where MLRift computes in 64. A kernel that depends on the
difference (`1 << 40`, uint32 * uint32) can fail here with correct code.

Usage: check.py MLRC SOURCE.mlr [--trials N] [--only KERNEL] [--seed N]
Needs llvm-objdump, a C++ compiler and Python 3.13 or later (math.fma).
"""
import argparse, math, os, random, re, shutil, struct, subprocess, sys, tempfile

M32, M64 = 0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF
LANES = 32


def f2b(x): return struct.unpack('<Q', struct.pack('<d', x))[0]
def b2f(b): return struct.unpack('<d', struct.pack('<Q', b & M64))[0]
def s2b(x): return struct.unpack('<I', struct.pack('<f', x))[0]
def b2s(b): return struct.unpack('<f', struct.pack('<I', b & M32))[0]


class Bad(Exception):
    """The machine code is wrong or unsafe."""


# ── Reference side ────────────────────────────────────────────────────────

STUB = r'''
#pragma once
#include <cstdint>
#include <cstring>
#include <unordered_map>
#define __global__
#define __shared__ static
struct dim3 { uint32_t x, y, z; };
extern thread_local dim3 blockIdx, blockDim, threadIdx, gridDim;
struct Cell { uint64_t v; uint8_t size; bool wrote; bool f64; };
extern std::unordered_map<uint64_t, Cell> g_mem;
extern uint64_t g_seed;
static inline uint64_t mix(uint64_t x) {
  x += g_seed * 0x9E3779B97F4A7C15ull; x ^= x >> 30; x *= 0xBF58476D1CE4E5B9ull;
  x ^= x >> 27; x *= 0x94D049BB133111EBull; return x ^ (x >> 31);
}
template <class T> struct Init { static uint64_t get(uint64_t a) { return sizeof(T) == 1 ? mix(a) % 3 : mix(a) % 24; } };
template <> struct Init<double> { static uint64_t get(uint64_t a) {
  uint64_t h = mix(a); double d = (h % 8 == 0) ? 0.0 : (double)(int64_t)(h >> 11) / 4503599627370496.0 - 0.5;
  uint64_t b; memcpy(&b, &d, 8); return b; } };
template <class T> struct IsF64 { static const bool v = false; };
template <> struct IsF64<double> { static const bool v = true; };
template <class T> static Cell& cell(uint64_t a) {
  auto it = g_mem.find(a);
  if (it == g_mem.end()) it = g_mem.emplace(a, Cell{Init<T>::get(a), (uint8_t)sizeof(T), false, IsF64<T>::v}).first;
  if (it->second.size != sizeof(T)) __builtin_trap();
  return it->second;
}
template <class T> struct Ref {
  uint64_t a;
  operator T() const { uint64_t v = cell<T>(a).v; T r; memcpy(&r, &v, sizeof(T)); return r; }
  void operator=(T x) { Cell& c = cell<T>(a); uint64_t v = 0; memcpy(&v, &x, sizeof(T)); c.v = v; c.wrote = true; }
};
template <class T> struct P { uint64_t a; explicit P(uint64_t x) : a(x) {} Ref<T> operator*() const { return Ref<T>{a}; } };
'''

MAIN = r'''
#include <cstdio>
#include <cstdlib>
#include <unistd.h>
thread_local dim3 blockIdx, blockDim, threadIdx, gridDim;
std::unordered_map<uint64_t, Cell> g_mem; uint64_t g_seed;
int main(int argc, char** argv) {
  alarm(4);
  int k = atoi(argv[1]); g_seed = strtoull(argv[2], 0, 10);
  gridDim = {(uint32_t)atoi(argv[3]), 1, 1}; blockDim = {(uint32_t)atoi(argv[4]), 1, 1};
  uint64_t a[64]; for (int i = 5; i < argc; i++) a[i - 5] = strtoull(argv[i], 0, 10);
  for (blockIdx.x = 0; blockIdx.x < gridDim.x; blockIdx.x++)
    for (threadIdx.x = 0; threadIdx.x < blockDim.x; threadIdx.x++) run(k, a);
  for (auto& c : g_mem) printf("%llx %d %d %d %llx\n", (unsigned long long)c.first, c.second.size, c.second.wrote, c.second.f64, (unsigned long long)c.second.v);
}
'''


def build_reference(hip, tmp):
    text = open(hip).read()
    kernels = []
    for m in re.finditer(r'extern "C" __global__\nvoid (\w+)\(([^)]*)\)', text):
        params = [tuple(p.split()) for p in m.group(2).split(',') if p.strip()]
        kernels.append((m.group(1), params))
    text = re.sub(r'\*\(\((f64|uint64|uint32|uint16|uint8)\*\)', r'*((P<\1>)', text)
    text = re.sub(r'#include <hip/hip_runtime.h>', '#include "stub.h"', text)
    text = text.replace('    __shared__ float _lds_f32_buf[2048];\n', '')
    run = ['template <class T> static T arg(uint64_t v) { T r; memcpy(&r, &v, sizeof(T)); return r; }',
           'static void run(int k, uint64_t* a) { switch (k) {']
    for i, (name, params) in enumerate(kernels):
        args = ', '.join(f'arg<{t}>(a[{j}])' for j, (t, _) in enumerate(params))
        run.append(f'case {i}: {name}({args}); break;')
    run.append('} }')
    open(f'{tmp}/stub.h', 'w').write(STUB)
    open(f'{tmp}/ref.cpp', 'w').write(text + '\n'.join(run) + MAIN)
    cxx = os.environ.get('CXX') or shutil.which('clang++') or 'g++'
    subprocess.run([cxx, '-O1', '-ffp-contract=off', '-w', '-o', f'{tmp}/ref', f'{tmp}/ref.cpp'], check=True)
    return kernels


# ── Simulator ─────────────────────────────────────────────────────────────

def mix(seed, x):
    x = (x + seed * 0x9E3779B97F4A7C15) & M64
    x ^= x >> 30; x = x * 0xBF58476D1CE4E5B9 & M64
    x ^= x >> 27; x = x * 0x94D049BB133111EB & M64
    return x ^ (x >> 31)


class Memory:
    def __init__(self, seed): self.seed, self.cells, self.wrote = seed, {}, set()

    def load(self, a, size):
        if a not in self.cells:
            # Whether a cell starts as f64 or integer is not visible in the
            # instruction, so take it from the reference run.
            if a not in self.ref: raise Bad(f'access to {a:#x}, which the reference never touched')
            h = mix(self.seed, a)
            if self.ref[a][3]: v = f2b(0.0 if h % 8 == 0 else (h >> 11) / 4503599627370496.0 - 0.5)
            else: v = h % 3 if size == 1 else h % 24
            self.cells[a] = (v, size)
        v, s = self.cells[a]
        if s != size: raise Bad(f'mixed access sizes at {a:#x}')
        return v

    def store(self, a, size, v):
        if a in self.cells and self.cells[a][1] != size: raise Bad(f'mixed access sizes at {a:#x}')
        self.cells[a] = (v & ((1 << size * 8) - 1), size); self.wrote.add(a)


def exp2(x):
    """Biased exponent field of a double."""
    return f2b(x) >> 52 & 0x7FF


def is_denorm(x): return x != 0 and exp2(x) == 0


def fma(a, b, c):
    try: return math.fma(a, b, c)
    except (OverflowError, ValueError): pass
    try: return a * b + c      # infinities and NaNs
    except (OverflowError, ValueError): return math.nan


def recip(x):
    if x == 0: return math.copysign(math.inf, x)
    return 1.0 / x


def ratio_denorm(n, d):
    e = math.frexp(n)[1] - math.frexp(d)[1]
    return e < -1021


def div_scale(s0, s1, s2):
    vcc, d = 0, s0
    if s2 == 0 or s1 == 0 or not (math.isfinite(s1) and math.isfinite(s2)): return math.nan, 0
    same_den, same_num = f2b(s0) == f2b(s1), f2b(s0) == f2b(s2)
    if exp2(s2) - exp2(s1) >= 768:
        vcc = 1
        if same_den: d = math.ldexp(s0, 128)
    elif is_denorm(s1): d = math.ldexp(s0, 128)
    elif is_denorm(recip(s1)) and ratio_denorm(s2, s1):
        vcc = 1
        if same_den: d = math.ldexp(s0, 128)
    elif is_denorm(recip(s1)): d = math.ldexp(s0, -128)
    elif ratio_denorm(s2, s1):
        vcc = 1
        if same_num: d = math.ldexp(s0, 128)
    elif exp2(s2) <= 53: d = math.ldexp(s0, 128)
    return d, vcc


def div_fixup(q, d, n):
    sign = math.copysign(1, d) * math.copysign(1, n)
    if math.isnan(n) or math.isnan(d): return math.nan
    if (d == 0 and n == 0) or (math.isinf(d) and math.isinf(n)): return math.nan
    if d == 0 or math.isinf(n): return sign * math.inf
    if math.isinf(d) or n == 0: return sign * 0.0
    # Finite non-zero operands: a quotient that overflowed on the way leaves a NaN
    # (inf - inf in the residual) and the fixup turns it into the overflow result.
    # The sequence is the one LLVM emits; this reading of it is not from a spec.
    if math.isnan(q): return sign * math.inf
    return math.copysign(q, sign)


CMP = {'lt': lambda a, b: a < b, 'eq': lambda a, b: a == b, 'le': lambda a, b: a <= b, 'gt': lambda a, b: a > b,
       'ne': lambda a, b: a != b, 'neq': lambda a, b: a != b, 'ge': lambda a, b: a >= b}
SPECIAL = {'vcc_lo': 106, 'exec_lo': 126, 'null': 124}


class Operand:
    __slots__ = ('kind', 'reg', 'val', 'neg', 'text')

    def __init__(self, t):
        self.text, self.neg = t, False
        if re.match(r'-[vs]', t): self.neg, t = True, t[1:]
        if t.startswith('neg('): self.neg, t = True, t[4:-1]
        m = re.fullmatch(r'([vs])\[?(\d+)(?::\d+)?\]?', t)
        if m: self.kind, self.reg = m.group(1), int(m.group(2))
        elif t in SPECIAL: self.kind, self.reg = 's', SPECIAL[t]
        elif re.fullmatch(r'-?\d+', t): self.kind, self.val = 'int', int(t)
        elif re.fullmatch(r'0x[0-9a-f]+', t): self.kind, self.val = 'lit', int(t, 16)
        elif re.fullmatch(r'-?\d+\.\d+', t): self.kind, self.val = 'flt', float(t)
        else: self.kind, self.val = 'other', t


def disassemble(co, name):
    out = subprocess.run(['llvm-objdump', '-d', '--mcpu=gfx1100', f'--disassemble-symbols={name}', co],
                         capture_output=True, text=True, check=True).stdout
    prog, index = [], {}
    for line in out.splitlines():
        m = re.match(r'\s+(.*?)\s*// ([0-9A-F]+): ', line)
        if not m:
            if re.match(r'\s+\S', line) and line.strip() != '...': raise Bad(f'undecodable: {line.strip()}')
            continue
        text, addr = m.group(1), int(m.group(2), 16)
        mn, _, rest = text.partition(' ')
        index[addr] = len(prog)
        prog.append((mn, [Operand(x.strip()) for x in rest.split(',')] if rest else [], addr, text))
    return prog, index


class Wave:
    def __init__(self, prog, index, kernarg, mem, group, block, lanes_from, seed):
        self.prog, self.index, self.kernarg, self.mem = prog, index, kernarg, mem
        self.s = {0: 0x5000, 1: 0, 15: group, 16: 0, 17: 0}
        self.v = {}
        live = [l for l in range(LANES) if lanes_from + l < block]
        self.s[126] = sum(1 << l for l in live)
        for l in live: self.v[0, l] = lanes_from + l
        self.scc, self.pend, self.spend, self.unfenced = 0, set(), set(), set()
        self.rng = random.Random(seed); self.covered = set(); self.max_v = 0

    def sget(self, r):
        if r == 124: return 0
        if r in self.spend: raise Bad(f'read of s{r} before its load arrived')
        if r not in self.s: raise Bad(f'read of s{r}, never written')
        return self.s[r]

    def vget(self, r, l):
        if r in self.pend: raise Bad(f'read of v{r} before its load arrived')
        if r in self.unfenced: raise Bad(f'read of v{r} before the fence its reciprocal needs')
        if (r, l) not in self.v: raise Bad(f'read of v{r} lane {l}, never written')
        return self.v[r, l]

    def vset(self, r, l, x):
        if r in self.pend: raise Bad(f'write to v{r} while a load into it is in flight')
        if r > 255: raise Bad('register out of range')
        self.v[r, l] = x & M32; self.max_v = max(self.max_v, r)

    def u32(self, o, l):
        if o.kind == 'v': return self.vget(o.reg, l)
        if o.kind == 's': return self.sget(o.reg)
        if o.kind == 'flt': return s2b(o.val)
        return o.val & M32

    def u64(self, o, l):
        if o.kind == 'v': return self.vget(o.reg, l) | self.vget(o.reg + 1, l) << 32
        if o.kind == 's': return self.sget(o.reg) | self.sget(o.reg + 1) << 32
        if o.kind == 'int': return o.val & M64
        raise Bad(f'constant {o.text} in a 64-bit integer operand')

    def f64(self, o, l):
        if o.kind in 'vs': x = b2f(self.u64(o, l))
        elif o.kind == 'flt': x = o.val
        elif o.kind == 'lit': x = b2f(o.val << 32)
        elif o.val == 0: x = 0.0
        else: raise Bad(f'integer constant {o.text} in an f64 operand')
        return -x if o.neg else x

    def set64(self, o, l, x): self.vset(o.reg, l, x); self.vset(o.reg + 1, l, x >> 32)

    def setmask(self, o, bits):
        if o.reg != 124: self.s[o.reg] = bits

    def check_scalars(self, srcs, text):
        regs = {o.reg for o in srcs if o.kind == 's' and o.reg != 124} | {o.text for o in srcs if o.kind == 'lit'}
        if len(regs) > 2: raise Bad(f'more than two scalar operands: {text}')

    def run(self):
        pc, steps = 0, 0
        while True:
            steps += 1
            if steps > 60000000: raise Bad('did not terminate')
            mn, o, addr, text = self.prog[pc]
            pc += 1
            mn = re.sub(r'_e(32|64)$', '', mn)
            execm = self.sget(126)
            if execm or mn.startswith('s_'): self.covered.add(addr)
            lanes = [l for l in range(LANES) if execm >> l & 1]
            if mn == 's_endpgm': return
            if mn[:2] == 's_':
                t = self.scalar(mn, o, text, addr)
                if t is not None:
                    if t not in self.index: raise Bad(f'branch into nowhere: {text}')
                    pc = self.index[t]
                continue
            if mn.startswith('global_'):
                self.memory(mn, o, lanes); continue
            self.vector(mn, o, lanes, text)

    def scalar(self, mn, o, text, addr):
        if mn == 's_mov_b32': self.s[o[0].reg] = self.u32(o[1], 0)
        elif mn in ('s_and_b32', 's_or_b32', 's_and_not1_b32', 's_sub_u32'):
            a, b = self.u32(o[1], 0), self.u32(o[2], 0)
            r = {'s_and_b32': a & b, 's_or_b32': a | b, 's_and_not1_b32': a & ~b, 's_sub_u32': a - b}[mn] & M32
            self.s[o[0].reg] = r; self.scc = int(r != 0)
        elif mn == 's_cmp_lg_u32': self.scc = int(self.u32(o[0], 0) != self.u32(o[1], 0))
        elif mn in ('s_branch', 's_cbranch_execz', 's_cbranch_scc1'):
            take = {'s_branch': True, 's_cbranch_execz': self.sget(126) == 0, 's_cbranch_scc1': self.scc == 1}[mn]
            if take:
                d = o[0].val
                if d > 32767: d -= 65536
                return addr + 4 + 4 * d
        elif mn in ('s_load_b64', 's_load_b32'):
            off = o[2].val if o[2].kind in ('lit', 'int') else 0
            if mn == 's_load_b64' and o[0].reg & 1: raise Bad('odd register pair')
            for i in range(2 if mn == 's_load_b64' else 1):
                self.s[o[0].reg + i] = struct.unpack_from('<I', self.kernarg, off + 4 * i)[0]
                self.spend.add(o[0].reg + i)
        elif mn == 's_waitcnt':
            if 'vmcnt(0)' in text: self.pend.clear()
            elif 'lgkmcnt(0)' in text: self.spend.clear()
            else: raise Bad(f'unknown wait: {text}')
        elif mn in ('s_nop', 's_delay_alu'): pass
        elif mn == 's_waitcnt_depctr': self.unfenced.clear()
        else: raise Bad(f'unknown instruction: {text}')
        return None

    def memory(self, mn, o, lanes):
        size = {'u8': 1, 'b8': 1, 'u16': 2, 'b16': 2, 'b32': 4, 'b64': 8}[mn.rsplit('_', 1)[1]]
        if 'load' in mn:
            new = []
            for l in lanes:
                a = self.u64(o[1], l)
                v = self.mem.load(a, size)
                new.append((l, v))
            for l, v in new:
                self.vset(o[0].reg, l, v)
                if size == 8: self.vset(o[0].reg + 1, l, v >> 32)
            self.pend.add(o[0].reg)
            if size == 8: self.pend.add(o[0].reg + 1)
        else:
            for l in lanes:
                v = self.u64(o[1], l) if size == 8 else self.u32(o[1], l)
                self.mem.store(self.u64(o[0], l), size, v)

    def vector(self, mn, o, lanes, text):
        m = re.fullmatch(r'v_cmp_(\w+)_(u64|u32|i32|f64)', mn)
        if m:
            self.check_scalars(o[1:], text)
            get = {'u64': self.u64, 'u32': self.u32, 'f64': self.f64,
                   'i32': lambda x, l: (self.u32(x, l) ^ 0x80000000) - 0x80000000}[m.group(2)]
            self.setmask(o[0], sum(1 << l for l in lanes if CMP[m.group(1)](get(o[1], l), get(o[2], l))))
            return
        out = []
        if mn in ('v_add_co_u32', 'v_sub_co_u32', 'v_add_co_ci_u32', 'v_sub_co_ci_u32'):
            self.check_scalars(o[2:], text); carry = 0
            for l in lanes:
                c = self.sget(o[4].reg) >> l & 1 if '_ci_' in mn else 0
                a, b = self.u32(o[2], l), self.u32(o[3], l)
                r = a + b + c if 'add' in mn else a - b - c
                carry |= int(r > M32 or r < 0) << l; out.append((l, r))
            for l, r in out: self.vset(o[0].reg, l, r)
            self.setmask(o[1], carry); return
        if mn == 'v_mad_u64_u32':
            self.check_scalars(o[2:], text)
            for x in o[2:]:
                if x.kind == 'v' and x.reg in (o[0].reg, o[0].reg + 1): raise Bad(f'destination overlaps source: {text}')
            for l in lanes: out.append((l, self.u32(o[2], l) * self.u32(o[3], l) + self.u64(o[4], l)))
            for l, r in out: self.set64(o[0], l, r)
            return
        if mn == 'v_div_scale_f64':
            flag = 0
            for l in lanes:
                r, f = div_scale(*(self.f64(x, l) for x in o[2:5])); flag |= f << l; out.append((l, f2b(r)))
            for l, r in out: self.set64(o[0], l, r)
            self.setmask(o[1], flag); return
        self.check_scalars(o[1:], text)
        one32 = {'v_mov_b32': lambda a: a, 'v_cvt_f32_u32': lambda a: s2b(float(a)),
                 'v_rcp_f32': lambda a: s2b(self.rcp32(b2s(a))),
                 'v_cvt_u32_f32': lambda a: min(M32, int(b2s(a))) if math.isfinite(b2s(a)) else M32}
        two32 = {'v_add_nc_u32': lambda a, b: a + b, 'v_sub_nc_u32': lambda a, b: a - b, 'v_mul_lo_u32': lambda a, b: a * b,
                 'v_mul_hi_u32': lambda a, b: a * b >> 32, 'v_and_b32': lambda a, b: a & b, 'v_or_b32': lambda a, b: a | b,
                 'v_xor_b32': lambda a, b: a ^ b, 'v_lshrrev_b32': lambda a, b: b >> (a & 31),
                 'v_mul_f32': lambda a, b: self.mul32(a, b)}
        for l in lanes:
            if mn in one32: out.append((l, one32[mn](self.u32(o[1], l)) & M32, 4))
            elif mn in two32: out.append((l, two32[mn](self.u32(o[1], l), self.u32(o[2], l)) & M32, 4))
            elif mn == 'v_bfe_u32':
                a, b, c = (self.u32(x, l) for x in o[1:]); out.append((l, a >> (b & 31) & ((1 << (c & 31)) - 1), 4))
            elif mn == 'v_cndmask_b32':
                out.append((l, self.u32(o[2] if self.sget(o[3].reg) >> l & 1 else o[1], l), 4))
            elif mn == 'v_lshlrev_b64': out.append((l, self.u64(o[2], l) << (self.u32(o[1], l) & 63), 8))
            elif mn == 'v_lshrrev_b64': out.append((l, self.u64(o[2], l) >> (self.u32(o[1], l) & 63), 8))
            elif mn == 'v_add_f64': out.append((l, f2b(self.f64(o[1], l) + self.f64(o[2], l)), 8))
            elif mn == 'v_mul_f64': out.append((l, f2b(self.f64(o[1], l) * self.f64(o[2], l)), 8))
            elif mn == 'v_fma_f64': out.append((l, f2b(fma(*(self.f64(x, l) for x in o[1:]))), 8))
            elif mn == 'v_rcp_f64':
                x = self.f64(o[1], l)   # the hardware estimate is good to about 2^-27
                out.append((l, f2b(recip(x) * (1 + self.rng.uniform(-1, 1) * 2 ** -27) if x == x else x), 8))
            elif mn == 'v_div_fmas_f64':
                a, b, c = (self.f64(x, l) for x in o[1:]); r = fma(a, b, c)
                if self.sget(106) >> l & 1: r = r * 2.0 ** (128 if exp2(c) > 1023 else -128)
                out.append((l, f2b(r), 8))
            elif mn == 'v_div_fixup_f64': out.append((l, f2b(div_fixup(*(self.f64(x, l) for x in o[1:]))), 8))
            else: raise Bad(f'unknown instruction: {text}')
        for l, r, n in out: (self.set64(o[0], l, r) if n == 8 else self.vset(o[0].reg, l, r))
        if mn.startswith('v_rcp_'): self.unfenced |= {o[0].reg} | ({o[0].reg + 1} if mn == 'v_rcp_f64' else set())

    def rcp32(self, x):
        """Within 1 ulp, as specified: either float next to the true value."""
        if x == 0: return math.copysign(math.inf, x)
        y = 1.0 / x; near = b2s(s2b(y))
        if near == y: return near
        return self.rng.choice([near, b2s(s2b(near) + (1 if abs(near) < abs(y) else -1))])

    def mul32(self, a, b):
        r = b2s(a) * b2s(b)
        return 0x7F800000 if r > 3.4e38 else s2b(r)


# ── Driver ────────────────────────────────────────────────────────────────

def is_pointer(name): return 'ptr' in name


def choose_args(params, rng):
    args = []
    style = rng.randrange(4)
    for i, (t, name) in enumerate(params):
        if t == 'f64':
            args.append(f2b(rng.choice([0.0, 0.5, 1.0, 2.0, rng.uniform(0, 2), rng.uniform(-1, 1), rng.uniform(0, 30)])))
        elif is_pointer(name): args.append((i + 1) << 36)
        elif style == 0: args.append(rng.choice([1, 2, 3, 4, 8, 16]))
        elif style == 1: args.append(rng.choice([4, 8, 16, 32, 64]))
        else: args.append(rng.randrange(0 if rng.random() < .15 else 1, 48))
    return args


def same(size, a, b):
    if a == b: return True
    return size == 8 and math.isnan(b2f(a)) and math.isnan(b2f(b))


def check_kernel(tmp, co, idx, name, params, trials, seed):
    prog, index = disassemble(co, name)
    rng = random.Random(f'{seed}{name}')
    ran, skipped, writes, covered, vmax = 0, 0, 0, set(), 0
    real = {a for mn, _, a, _ in prog if mn not in ('s_code_end',)}
    while ran < trials and skipped < trials * 12:
        args = choose_args(params, rng)
        grid, block, ms = rng.choice([1, 2]), rng.choice([32, 64, 40]), rng.randrange(1 << 30)
        # The reference decides whether this is a fair trial: division by zero and
        # runaway loops are the source program's business, not the compiler's.
        p = subprocess.run([f'{tmp}/ref', str(idx), str(ms), str(grid), str(block), *map(str, args)],
                           capture_output=True, text=True)
        if p.returncode != 0: skipped += 1; continue
        ref = {}
        for line in p.stdout.splitlines():
            a, size, wrote, f64, v = line.split(); ref[int(a, 16)] = (int(v, 16), int(size), wrote == '1', f64 == '1')
        if len(ref) > 20000: skipped += 1; continue
        kernarg = bytearray()
        for (t, _), a in zip(params, args):
            kernarg += struct.pack('<I', a & M32) if t == 'uint32' else b'\0' * (-len(kernarg) % 8) + struct.pack('<Q', a)
        kernarg += b'\0' * (-len(kernarg) % 8) + struct.pack('<IIIHHHHHH', grid, 1, 1, block, 1, 1, 0, 0, 0) + b'\0' * 16
        mem = Memory(ms)
        mem.ref = ref
        for g in range(grid):
            for first in range(0, block, LANES):
                w = Wave(prog, index, kernarg, mem, g, block, first, ran)
                w.run(); covered |= w.covered; vmax = max(vmax, w.max_v)
        wrote_ref = {a for a, c in ref.items() if c[2]}
        if wrote_ref != mem.wrote:
            raise Bad(f'writes differ: missing {[hex(a) for a in sorted(wrote_ref - mem.wrote)[:3]]}, '
                      f'extra {[hex(a) for a in sorted(mem.wrote - wrote_ref)[:3]]} (args {args}, seed {ms}, grid {grid}, block {block})')
        for a in wrote_ref:
            if not same(ref[a][1], ref[a][0], mem.cells[a][0]):
                raise Bad(f'value differs at {a:#x}: expected {ref[a][0]:#x} got {mem.cells[a][0]:#x} (args {args}, seed {ms}, grid {grid}, block {block})')
        writes += len(wrote_ref); ran += 1
    if ran == 0: raise Bad('no usable trial')
    return ran, writes, 100 * len(covered & real) / len(real), len(prog)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('mlrc'); ap.add_argument('source'); ap.add_argument('--trials', type=int, default=6)
    ap.add_argument('--only'); ap.add_argument('--seed', type=int, default=1)
    a = ap.parse_args()
    if not hasattr(math, 'fma'): sys.exit('check.py needs Python 3.13 or later')
    with tempfile.TemporaryDirectory() as tmp:
        for target, out in (('amdgpu-native', 'nat'), ('hip-amd', 'hip')):
            r = subprocess.run([a.mlrc, '--arch=x86_64', f'--target={target}', a.source, '-o', f'{tmp}/{out}'],
                               capture_output=True, text=True)
            want = f'{tmp}/nat.co' if out == 'nat' else f'{tmp}/hip.hip'
            if not os.path.exists(want): sys.exit(f'mlrc --target={target} produced nothing:\n{r.stderr[-2000:]}')
        kernels = build_reference(f'{tmp}/hip.hip', tmp)
        bad = 0
        for i, (name, params) in enumerate(kernels):
            if a.only and a.only != name: continue
            try:
                ran, writes, cov, n = check_kernel(tmp, f'{tmp}/nat.co', i, name, params, a.trials, a.seed)
                print(f'PASS {name:44s} {ran} trials  {writes:6d} writes  {cov:3.0f}% of {n} instructions run')
            except Bad as e:
                bad += 1; print(f'FAIL {name}: {e}')
            sys.stdout.flush()
        print(f'{"FAILED" if bad else "OK"}: {bad} of {len(kernels)} kernels wrong')
        sys.exit(1 if bad else 0)


if __name__ == '__main__': main()
