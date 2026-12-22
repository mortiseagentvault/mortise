// Parallel random walk on y^2 = x^3 + 7 over a prime field, as used by Pollard rho.
// One source for CPU (g++ -x c++) and GPU (nvcc). Affine adds, batched inversion.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <chrono>
#include <vector>
#include <string>

#ifdef __CUDACC__
#define HD __host__ __device__ __forceinline__
#define GLOBAL __global__
#else
#define HD inline
#define GLOBAL
#endif

typedef uint64_t u64;

HD void mul64(u64 a, u64 b, u64 &hi, u64 &lo) {
#ifdef __CUDA_ARCH__
  lo = a * b;
  hi = __umul64hi(a, b);
#else
  unsigned __int128 r = (unsigned __int128)a * b;
  lo = (u64)r;
  hi = (u64)(r >> 64);
#endif
}

#define MAXR 32

template <int N> struct Ctx {
  u64 p[N], pinv, one[N], pm2[N];
  u64 jx[MAXR][N], jy[MAXR][N];
  u64 gx[N], gy[N], tx[N], ty[N];
  int R;
  int pbits;
  u64 dpmask;
};

template <int N> HD bool geq(const u64 *a, const u64 *b) {
  for (int i = N - 1; i >= 0; i--) {
    if (a[i] != b[i]) return a[i] > b[i];
  }
  return true;
}

template <int N> HD void subp(u64 *r, const u64 *a, const u64 *b) {
  u64 br = 0;
  for (int i = 0; i < N; i++) {
    u64 t = a[i] - b[i];
    u64 b1 = a[i] < b[i];
    u64 t2 = t - br;
    u64 b2 = t < br;
    r[i] = t2;
    br = b1 | b2;
  }
}

// r = a - b mod p
template <int N> HD void fsub(const Ctx<N> &c, u64 *r, const u64 *a, const u64 *b) {
  if (geq<N>(a, b)) {
    subp<N>(r, a, b);
  } else {
    u64 t[N];
    subp<N>(t, b, a);
    subp<N>(r, c.p, t);
  }
}

// r = a + b mod p
template <int N> HD void fadd(const Ctx<N> &c, u64 *r, const u64 *a, const u64 *b) {
  u64 nb[N];
  subp<N>(nb, c.p, b);
  fsub<N>(c, r, a, nb);
}

// Montgomery multiplication (CIOS), inputs < p, output < p, any odd p < 2^(64N).
template <int N> HD void fmul(const Ctx<N> &c, u64 *r, const u64 *a, const u64 *b) {
  u64 t[N + 2];
  for (int i = 0; i < N + 2; i++) t[i] = 0;
  for (int i = 0; i < N; i++) {
    u64 carry = 0, hi, lo;
    for (int j = 0; j < N; j++) {
      mul64(a[j], b[i], hi, lo);
      u64 s = t[j] + lo;
      u64 c1 = s < lo;
      u64 s2 = s + carry;
      u64 c2 = s2 < carry;
      t[j] = s2;
      carry = hi + c1 + c2;
    }
    u64 s = t[N] + carry;
    t[N + 1] = s < carry;
    t[N] = s;
    u64 m = t[0] * c.pinv;
    mul64(m, c.p[0], hi, lo);
    u64 s0 = t[0] + lo;
    carry = hi + (s0 < lo);
    for (int j = 1; j < N; j++) {
      mul64(m, c.p[j], hi, lo);
      u64 x = t[j] + lo;
      u64 c1 = x < lo;
      u64 x2 = x + carry;
      u64 c2 = x2 < carry;
      t[j - 1] = x2;
      carry = hi + c1 + c2;
    }
    u64 x = t[N] + carry;
    t[N - 1] = x;
    t[N] = t[N + 1] + (x < carry);
  }
  if (t[N] || geq<N>(t, c.p)) {
    subp<N>(r, t, c.p);
  } else {
    for (int i = 0; i < N; i++) r[i] = t[i];
  }
}

template <int N> HD void finv(const Ctx<N> &c, u64 *r, const u64 *a) {
  u64 acc[N], base[N];
  for (int i = 0; i < N; i++) { acc[i] = c.one[i]; base[i] = a[i]; }
  for (int k = 0; k < c.pbits; k++) {
    if ((c.pm2[k >> 6] >> (k & 63)) & 1) fmul<N>(c, acc, acc, base);
    fmul<N>(c, base, base, base);
  }
  for (int i = 0; i < N; i++) r[i] = acc[i];
}

template <int N> HD bool iszero(const u64 *a) {
  u64 o = 0;
  for (int i = 0; i < N; i++) o |= a[i];
  return o == 0;
}

// Affine add (P != +-Q, neither infinity) or double; used only for start points.
template <int N> HD void padd(const Ctx<N> &c, u64 *x1, u64 *y1, const u64 *x2, const u64 *y2) {
  u64 dx[N], dy[N], l[N], t[N], x3[N];
  fsub<N>(c, dx, x2, x1);
  if (iszero<N>(dx)) {
    // doubling: l = 3x^2 / 2y
    u64 num[N], den[N];
    fmul<N>(c, t, x1, x1);
    fadd<N>(c, num, t, t);
    fadd<N>(c, num, num, t);
    fadd<N>(c, den, y1, y1);
    finv<N>(c, den, den);
    fmul<N>(c, l, num, den);
  } else {
    fsub<N>(c, dy, y2, y1);
    finv<N>(c, dx, dx);
    fmul<N>(c, l, dy, dx);
  }
  fmul<N>(c, t, l, l);
  fsub<N>(c, t, t, x1);
  fsub<N>(c, x3, t, x2);
  fsub<N>(c, t, x1, x3);
  fmul<N>(c, t, l, t);
  fsub<N>(c, y1, t, y1);
  for (int i = 0; i < N; i++) x1[i] = x3[i];
}

HD u64 splitmix(u64 &s) {
  u64 z = (s += 0x9E3779B97F4A7C15ULL);
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
  return z ^ (z >> 31);
}

// Start point s*G + t*T with 64-bit s, t from the walker seed. Double-and-add, affine.
template <int N> HD void start_point(const Ctx<N> &c, u64 seed, u64 *x, u64 *y) {
  u64 st = seed;
  u64 s = splitmix(st) | 1, t = splitmix(st) | 1;
  bool have = false;
  u64 ax[N], ay[N];
  for (int pass = 0; pass < 2; pass++) {
    u64 k = pass == 0 ? s : t;
    u64 bx[N], by[N];
    for (int i = 0; i < N; i++) { bx[i] = pass == 0 ? c.gx[i] : c.tx[i]; by[i] = pass == 0 ? c.gy[i] : c.ty[i]; }
    while (k) {
      if (k & 1) {
        if (!have) { for (int i = 0; i < N; i++) { ax[i] = bx[i]; ay[i] = by[i]; } have = true; }
        else padd<N>(c, ax, ay, bx, by);
      }
      k >>= 1;
      if (k) padd<N>(c, bx, by, bx, by);
    }
  }
  for (int i = 0; i < N; i++) { x[i] = ax[i]; y[i] = ay[i]; }
}

struct Dp { u64 walker, step, x0, x1, x2, x3; };

// One batched step for B points of one walker group. Returns DPs found.
template <int N, int B>
HD void walk(const Ctx<N> &c, u64 *X, u64 *Y, u64 base_walker, u64 step0, int steps,
             Dp *dps, unsigned int *ndp, unsigned int maxdp, u64 *bad) {
  u64 pre[B][N];
  for (int s = 0; s < steps; s++) {
    u64 acc[N];
    for (int i = 0; i < N; i++) acc[i] = c.one[i];
    for (int b = 0; b < B; b++) {
      int r = (int)(X[b * N] & (u64)(c.R - 1));
      u64 d[N];
      fsub<N>(c, d, c.jx[r], &X[b * N]);
      if (iszero<N>(d)) { (*bad)++; for (int i = 0; i < N; i++) d[i] = c.one[i]; }
      for (int i = 0; i < N; i++) pre[b][i] = acc[i];
      fmul<N>(c, acc, acc, d);
    }
    u64 inv[N];
    finv<N>(c, inv, acc);
    for (int b = B - 1; b >= 0; b--) {
      u64 *x = &X[b * N], *y = &Y[b * N];
      int r = (int)(x[0] & (u64)(c.R - 1));
      u64 d[N], ib[N], l[N], t[N], x3[N];
      fsub<N>(c, d, c.jx[r], x);
      if (iszero<N>(d)) for (int i = 0; i < N; i++) d[i] = c.one[i];
      fmul<N>(c, ib, inv, pre[b]);
      fmul<N>(c, inv, inv, d);
      fsub<N>(c, t, c.jy[r], y);
      fmul<N>(c, l, t, ib);
      fmul<N>(c, t, l, l);
      fsub<N>(c, t, t, x);
      fsub<N>(c, x3, t, c.jx[r]);
      fsub<N>(c, t, x, x3);
      fmul<N>(c, t, l, t);
      fsub<N>(c, y, t, y);
      for (int i = 0; i < N; i++) x[i] = x3[i];
      if ((x[0] & c.dpmask) == 0 && dps) {
#ifdef __CUDA_ARCH__
        unsigned int k = atomicAdd(ndp, 1u);
#else
        unsigned int k = (*ndp)++;
#endif
        if (k < maxdp) {
          Dp e;
          e.walker = base_walker + b;
          e.step = step0 + s + 1;
          e.x0 = x[0]; e.x1 = N > 1 ? x[1] : 0; e.x2 = N > 2 ? x[2] : 0; e.x3 = N > 3 ? x[3] : 0;
          dps[k] = e;
        }
      }
    }
  }
}

#ifdef __CUDACC__
template <int N> __constant__ Ctx<N> dctx;

template <int N, int B> __global__ void k_init(u64 *X, u64 *Y, u64 seed0) {
  u64 tid = blockIdx.x * (u64)blockDim.x + threadIdx.x;
  for (int b = 0; b < B; b++) {
    u64 w = tid * B + b;
    start_point<N>(dctx<N>, seed0 + w, &X[w * N], &Y[w * N]);
  }
}

template <int N, int B> __global__ void k_walk(u64 *X, u64 *Y, u64 step0, int steps, Dp *dps,
                                               unsigned int *ndp, unsigned int maxdp, u64 *bad) {
  u64 tid = blockIdx.x * (u64)blockDim.x + threadIdx.x;
  u64 lx[B * N], ly[B * N];
  for (int i = 0; i < B * N; i++) { lx[i] = X[tid * B * N + i]; ly[i] = Y[tid * B * N + i]; }
  __shared__ Ctx<N> sc;
  if (threadIdx.x == 0) sc = dctx<N>;
  __syncthreads();
  u64 lbad = 0;
  walk<N, B>(sc, lx, ly, tid * B, step0, steps, dps, ndp, maxdp, &lbad);
  for (int i = 0; i < B * N; i++) { X[tid * B * N + i] = lx[i]; Y[tid * B * N + i] = ly[i]; }
  if (lbad) atomicAdd((unsigned long long *)bad, (unsigned long long)lbad);
}

#define CK(x) do { cudaError_t e = (x); if (e != cudaSuccess) { fprintf(stderr, "CUDA %s at %d\n", cudaGetErrorString(e), __LINE__); exit(2); } } while (0)
#endif

template <int N> bool load(const char *path, Ctx<N> &c, u64 &seed0) {
  FILE *f = fopen(path, "r");
  if (!f) return false;
  int n;
  if (fscanf(f, "%d", &n) != 1 || n != N) { fclose(f); return false; }
  auto rd = [&](u64 *v) { for (int i = 0; i < N; i++) if (fscanf(f, "%lx", (unsigned long *)&v[i]) != 1) exit(3); };
  rd(c.p);
  if (fscanf(f, "%lx", (unsigned long *)&c.pinv) != 1) exit(3);
  rd(c.one); rd(c.pm2); rd(c.gx); rd(c.gy); rd(c.tx); rd(c.ty);
  if (fscanf(f, "%d %lx %lx", &c.R, (unsigned long *)&c.dpmask, (unsigned long *)&seed0) != 3) exit(3);
  if (c.R < 2 || c.R > MAXR || (c.R & (c.R - 1))) exit(3);
  for (int r = 0; r < c.R; r++) { rd(c.jx[r]); rd(c.jy[r]); }
  fclose(f);
  c.pbits = 0;
  for (int i = N - 1; i >= 0 && !c.pbits; i--)
    if (c.pm2[i]) c.pbits = 64 * i + 64 - __builtin_clzll(c.pm2[i]);
  return true;
}

static void print_dp(const Dp &d) {
  printf("DP %lu %lu %016lx %016lx %016lx %016lx\n", (unsigned long)d.walker, (unsigned long)d.step,
         (unsigned long)d.x3, (unsigned long)d.x2, (unsigned long)d.x1, (unsigned long)d.x0);
}

static void print_end(const char *tag, const u64 *x, int n) {
  printf("%s", tag);
  for (int i = n - 1; i >= 0; i--) printf(" %016lx", (unsigned long)x[i]);
  printf("\n");
}

// cpu <params> <walkers> <steps>: walk on CPU, print DPs and the final x of the first and last walker.
template <int N> int run_cpu(const Ctx<N> &c, u64 seed0, u64 walkers, u64 steps) {
  const int B = 16;
  if (walkers == 0 || walkers % B) { fprintf(stderr, "walkers must be a positive multiple of %d\n", B); return 1; }
  std::vector<u64> X(walkers * N), Y(walkers * N);
  for (u64 w = 0; w < walkers; w++) start_point<N>(c, seed0 + w, &X[w * N], &Y[w * N]);
  std::vector<Dp> dps(1 << 22);
  unsigned int ndp = 0;
  u64 bad = 0;
  auto t0 = std::chrono::steady_clock::now();
  for (u64 g = 0; g < walkers / B; g++)
    walk<N, B>(c, &X[g * B * N], &Y[g * B * N], g * B, 0, (int)steps, dps.data(), &ndp, (unsigned)dps.size(), &bad);
  double sec = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
  for (unsigned i = 0; i < ndp && i < dps.size(); i++) print_dp(dps[i]);
  print_end("END0", &X[0], N);
  print_end("ENDL", &X[(walkers - 1) * N], N);
  printf("RATE %.0f adds/s dps=%u overflow=%d bad=%lu\n", walkers * (double)steps / sec, ndp,
         ndp > dps.size() ? 1 : 0, (unsigned long)bad);
  return 0;
}

#ifdef __CUDACC__
// gpu|gpudp <params> <threads> <steps_per_launch> <launches> [batch 16|32|64]
template <int N, int B> int run_gpu(const Ctx<N> &c, u64 seed0, u64 threads, int spl, int launches, bool print_dps) {
  const int tpb = 128;
  if (threads == 0 || threads % tpb) { fprintf(stderr, "threads must be a positive multiple of %d\n", tpb); return 1; }
  if (spl <= 0 || launches <= 0) { fprintf(stderr, "steps and launches must be positive\n"); return 1; }
  CK(cudaMemcpyToSymbol(dctx<N>, &c, sizeof(c)));
  u64 pts = threads * B;
  u64 *X, *Y, *bad;
  Dp *dps;
  unsigned int *ndp;
  const unsigned maxdp = 1u << 22;
  CK(cudaMalloc(&X, pts * N * 8)); CK(cudaMalloc(&Y, pts * N * 8));
  CK(cudaMalloc(&dps, sizeof(Dp) * maxdp)); CK(cudaMalloc(&ndp, 4)); CK(cudaMalloc(&bad, 8));
  CK(cudaMemset(ndp, 0, 4)); CK(cudaMemset(bad, 0, 8));
  k_init<N, B><<<threads / tpb, tpb>>>(X, Y, seed0);
  CK(cudaGetLastError());
  CK(cudaDeviceSynchronize());
  double sec = 0;
  for (int l = 0; l < launches; l++) {
    auto t0 = std::chrono::steady_clock::now();
    k_walk<N, B><<<threads / tpb, tpb>>>(X, Y, (u64)l * spl, spl, dps, ndp, maxdp, bad);
    CK(cudaGetLastError());
    CK(cudaDeviceSynchronize());
    // the first launch also pays module loading and the stack resize: not timed
    if (l > 0) sec += std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
  }
  unsigned int h_ndp; u64 h_bad;
  CK(cudaMemcpy(&h_ndp, ndp, 4, cudaMemcpyDeviceToHost)); CK(cudaMemcpy(&h_bad, bad, 8, cudaMemcpyDeviceToHost));
  if (print_dps) {
    std::vector<Dp> h(h_ndp < maxdp ? h_ndp : maxdp);
    CK(cudaMemcpy(h.data(), dps, sizeof(Dp) * h.size(), cudaMemcpyDeviceToHost));
    for (auto &d : h) print_dp(d);
  }
  std::vector<u64> x0(N), xl(N);
  CK(cudaMemcpy(x0.data(), X, N * 8, cudaMemcpyDeviceToHost));
  CK(cudaMemcpy(xl.data(), X + (pts - 1) * N, N * 8, cudaMemcpyDeviceToHost));
  print_end("END0", x0.data(), N);
  print_end("ENDL", xl.data(), N);
  double timed = launches > 1 ? (double)pts * spl * (launches - 1) : 0;
  printf("RATE %.0f adds/s batch=%d points=%lu seconds=%.3f dps=%u overflow=%d bad=%lu\n", sec > 0 ? timed / sec : 0.0, B,
         (unsigned long)pts, sec, h_ndp, h_ndp > maxdp ? 1 : 0, (unsigned long)h_bad);
  cudaFree(X); cudaFree(Y); cudaFree(dps); cudaFree(ndp); cudaFree(bad);
  return 0;
}
#endif

template <int N> int main_n(int argc, char **argv) {
  Ctx<N> c;
  u64 seed0;
  if (!load<N>(argv[2], c, seed0)) { fprintf(stderr, "bad params\n"); return 1; }
  std::string mode = argv[1];
  if (mode == "cpu" && argc >= 5) return run_cpu<N>(c, seed0, strtoull(argv[3], 0, 10), strtoull(argv[4], 0, 10));
#ifdef __CUDACC__
  if ((mode == "gpu" || mode == "gpudp") && argc >= 6) {
    u64 t = strtoull(argv[3], 0, 10);
    int spl = atoi(argv[4]), launches = atoi(argv[5]), b = argc >= 7 ? atoi(argv[6]) : 64;
    bool p = mode == "gpudp";
#ifndef TENNY_WALK_ONLY
    if (b == 16) return run_gpu<N, 16>(c, seed0, t, spl, launches, p);
    if (b == 32) return run_gpu<N, 32>(c, seed0, t, spl, launches, p);
#endif
    if (b == 64) return run_gpu<N, 64>(c, seed0, t, spl, launches, p);
    fprintf(stderr, "batch must be 16, 32 or 64\n");
    return 1;
  }
#endif
  fprintf(stderr, "unknown mode or missing arguments\n");
  return 1;
}

int main(int argc, char **argv) {
  if (argc < 5) { fprintf(stderr, "usage: ecbench cpu|gpu|gpudp params ...\n"); return 1; }
  FILE *f = fopen(argv[2], "r");
  int n = 0;
  if (!f || fscanf(f, "%d", &n) != 1) return 1;
  fclose(f);
  switch (n) {
    case 1: return main_n<1>(argc, argv);
    case 2: return main_n<2>(argc, argv);
#ifndef TENNY_WALK_ONLY
    case 3: return main_n<3>(argc, argv);
    case 4: return main_n<4>(argc, argv);
#endif
  }
  return 1;
}
