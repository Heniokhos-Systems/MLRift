use std::time::Instant;

fn fill_lcg(buf: &mut [u64]) {
    let mut s: u64 = 0x123456789ABCDEF1;
    for x in buf.iter_mut() {
        s = s.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        *x = s;
    }
}

fn verify_sorted(buf: &[u64]) -> u64 {
    for i in 1..buf.len() {
        if buf[i] < buf[i - 1] {
            return 0;
        }
    }
    1
}

fn insertion_sort(buf: &mut [u64], lo: usize, hi: usize) {
    for i in (lo + 1)..=hi {
        let key = buf[i];
        let mut j = i;
        while j > lo && buf[j - 1] > key {
            buf[j] = buf[j - 1];
            j -= 1;
        }
        buf[j] = key;
    }
}

fn quicksort(buf: &mut [u64]) {
    let n = buf.len();
    if n < 2 {
        return;
    }
    let mut stk_lo = [0usize; 128];
    let mut stk_hi = [0usize; 128];
    stk_lo[0] = 0;
    stk_hi[0] = n - 1;
    let mut sp = 1usize;
    while sp > 0 {
        sp -= 1;
        let mut lo = stk_lo[sp];
        let mut hi = stk_hi[sp];
        while hi > lo {
            if hi - lo <= 24 {
                insertion_sort(buf, lo, hi);
                break;
            }
            let mid = lo + ((hi - lo) >> 1);
            let (a, b, c) = (buf[lo], buf[mid], buf[hi]);
            let pivot = if (a <= b && b <= c) || (c <= b && b <= a) {
                b
            } else if (b <= a && a <= c) || (c <= a && a <= b) {
                a
            } else {
                c
            };
            let mut i = lo;
            let mut j = hi;
            loop {
                while buf[i] < pivot {
                    i += 1;
                }
                while buf[j] > pivot {
                    j -= 1;
                }
                if i >= j {
                    break;
                }
                buf.swap(i, j);
                i += 1;
                j -= 1;
            }
            if j - lo > hi - (j + 1) {
                stk_lo[sp] = lo;
                stk_hi[sp] = j;
                sp += 1;
                lo = j + 1;
            } else {
                stk_lo[sp] = j + 1;
                stk_hi[sp] = hi;
                sp += 1;
                hi = j;
            }
        }
    }
}

fn sift_down(buf: &mut [u64], start: usize, end: usize) {
    let mut root = start;
    let rval = buf[root];
    loop {
        let mut child = root * 2 + 1;
        if child >= end {
            break;
        }
        let mut cval = buf[child];
        if child + 1 < end && buf[child + 1] > cval {
            child += 1;
            cval = buf[child];
        }
        if cval <= rval {
            break;
        }
        buf[root] = cval;
        root = child;
    }
    buf[root] = rval;
}

fn heapsort(buf: &mut [u64]) {
    let n = buf.len();
    if n < 2 {
        return;
    }
    let mut i = n >> 1;
    while i > 0 {
        i -= 1;
        sift_down(buf, i, n);
    }
    let mut end = n - 1;
    while end > 0 {
        buf.swap(0, end);
        sift_down(buf, 0, end);
        end -= 1;
    }
}

fn mergesort(buf: &mut [u64], tmp: &mut [u64]) {
    let n = buf.len();
    let mut width = 1usize;
    let mut flip = false;
    while width < n {
        let (src, dst): (&[u64], &mut [u64]) = if !flip { (buf, tmp) } else { (tmp, buf) };
        let mut i = 0;
        while i < n {
            let left = i;
            let mid = (i + width).min(n);
            let right = (i + width * 2).min(n);
            let (mut a, mut b, mut k) = (left, mid, left);
            while a < mid && b < right {
                if src[a] <= src[b] {
                    dst[k] = src[a];
                    a += 1;
                } else {
                    dst[k] = src[b];
                    b += 1;
                }
                k += 1;
            }
            while a < mid {
                dst[k] = src[a];
                a += 1;
                k += 1;
            }
            while b < right {
                dst[k] = src[b];
                b += 1;
                k += 1;
            }
            i += width * 2;
        }
        flip = !flip;
        width *= 2;
    }
    if flip {
        buf.copy_from_slice(tmp);
    }
}

const SHA_K: [u32; 64] = [
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2,
];

fn sha256_bench(data: &[u8], nblocks: usize) -> u64 {
    let mut h0: u32 = 0x6a09e667;
    let mut h1: u32 = 0xbb67ae85;
    let mut h2: u32 = 0x3c6ef372;
    let mut h3: u32 = 0xa54ff53a;
    let mut h4: u32 = 0x510e527f;
    let mut h5: u32 = 0x9b05688c;
    let mut h6: u32 = 0x1f83d9ab;
    let mut h7: u32 = 0x5be0cd19;
    let mut w = [0u32; 64];
    for blk in 0..nblocks {
        let base = blk * 64;
        for i in 0..16 {
            let p = base + i * 4;
            w[i] = ((data[p] as u32) << 24)
                | ((data[p + 1] as u32) << 16)
                | ((data[p + 2] as u32) << 8)
                | (data[p + 3] as u32);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let (mut a, mut b, mut c, mut d) = (h0, h1, h2, h3);
        let (mut e, mut f, mut g, mut h) = (h4, h5, h6, h7);
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = h.wrapping_add(s1).wrapping_add(ch).wrapping_add(SHA_K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            h = g; g = f; f = e; e = d.wrapping_add(t1);
            d = c; c = b; b = a; a = t1.wrapping_add(t2);
        }
        h0 = h0.wrapping_add(a); h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c); h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e); h5 = h5.wrapping_add(f);
        h6 = h6.wrapping_add(g); h7 = h7.wrapping_add(h);
    }
    (((h0 as u64) << 32) | (h1 as u64))
        ^ (((h2 as u64) << 32) | (h3 as u64))
        ^ (((h4 as u64) << 32) | (h5 as u64))
        ^ (((h6 as u64) << 32) | (h7 as u64))
}

fn sieve_bench(limit: usize) -> u64 {
    let mut flags = vec![0u8; limit + 1];
    let mut p = 2usize;
    while p * p <= limit {
        if flags[p] == 0 {
            let mut m = p * p;
            while m <= limit {
                flags[m] = 1;
                m += p;
            }
        }
        p += 1;
    }
    let mut cnt = 0u64;
    for i in 2..=limit {
        if flags[i] == 0 {
            cnt += 1;
        }
    }
    cnt
}

fn nqueens_rec(all_mask: u64, cols: u64, d1: u64, d2: u64) -> u64 {
    if cols == all_mask {
        return 1;
    }
    let mut avail = all_mask & !(cols | d1 | d2);
    let mut cnt = 0u64;
    while avail != 0 {
        let bit = avail & avail.wrapping_neg();
        avail ^= bit;
        cnt += nqueens_rec(all_mask, cols | bit, (d1 | bit) << 1, (d2 | bit) >> 1);
    }
    cnt
}

fn matmul_bench(n: usize) -> u64 {
    let mut a = vec![0.0f64; n * n];
    let mut b = vec![0.0f64; n * n];
    let mut c = vec![0.0f64; n * n];
    for i in 0..n {
        for j in 0..n {
            a[i * n + j] = (((i * 7 + j * 13) % 97) + 1) as f64;
            b[i * n + j] = (((i * 11 + j * 5) % 89) + 1) as f64;
        }
    }
    for i in 0..n {
        for k in 0..n {
            let aik = a[i * n + k];
            let crow = &mut c[i * n..(i + 1) * n];
            let brow = &b[k * n..(k + 1) * n];
            for j in 0..n {
                crow[j] += aik * brow[j];
            }
        }
    }
    let sum: f64 = c.iter().sum();
    sum as u64
}

fn main() {
    const N: usize = 1_000_000;
    let mut arr = vec![0u64; N];
    let mut tmp = vec![0u64; N];

    fill_lcg(&mut arr);
    let t0 = Instant::now();
    quicksort(&mut arr);
    let dt = t0.elapsed().as_secs_f64() * 1000.0;
    println!("quicksort: {:.2} ms ok={} chk={}", dt, verify_sorted(&arr), arr[0] ^ arr[N / 2] ^ arr[N - 1]);

    fill_lcg(&mut arr);
    let t0 = Instant::now();
    heapsort(&mut arr);
    let dt = t0.elapsed().as_secs_f64() * 1000.0;
    println!("heapsort:  {:.2} ms ok={} chk={}", dt, verify_sorted(&arr), arr[0] ^ arr[N / 2] ^ arr[N - 1]);

    fill_lcg(&mut arr);
    let t0 = Instant::now();
    mergesort(&mut arr, &mut tmp);
    let dt = t0.elapsed().as_secs_f64() * 1000.0;
    println!("mergesort: {:.2} ms ok={} chk={}", dt, verify_sorted(&arr), arr[0] ^ arr[N / 2] ^ arr[N - 1]);

    let sha_blocks = 524_288usize;
    let mut sha_bytes = vec![0u8; sha_blocks * 64];
    for i in 0..(sha_blocks * 8) {
        let v = (i as u64).wrapping_mul(0x9E3779B97F4A7C15).wrapping_add(0x123456789ABCDEF0);
        sha_bytes[i * 8..(i + 1) * 8].copy_from_slice(&v.to_le_bytes());
    }
    let t0 = Instant::now();
    let chk_s = sha256_bench(&sha_bytes, sha_blocks);
    let dt = t0.elapsed().as_secs_f64() * 1000.0;
    println!("sha256:    {:.2} ms chk={}", dt, chk_s);

    let t0 = Instant::now();
    let primes = sieve_bench(20_000_000);
    let dt = t0.elapsed().as_secs_f64() * 1000.0;
    println!("sieve20M:  {:.2} ms cnt={}", dt, primes);

    let t0 = Instant::now();
    let nq = nqueens_rec((1u64 << 13) - 1, 0, 0, 0);
    let dt = t0.elapsed().as_secs_f64() * 1000.0;
    println!("nqueens13: {:.2} ms cnt={}", dt, nq);

    let t0 = Instant::now();
    let mm = matmul_bench(384);
    let dt = t0.elapsed().as_secs_f64() * 1000.0;
    println!("matmul384: {:.2} ms chk={}", dt, mm);
}
