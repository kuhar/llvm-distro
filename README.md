# Optimized Clang Distribution

PGO + ThinLTO + BOLT optimized Clang built from source.

## Benchmark: Build mlir-opt (4387 targets, on Zen 5)

Benchmark date: 2026-03-07.

| Compiler | Optimizations | -march | -mtune | RelWithDebInfo+Asserts | Release | Speedup (Release) |
|---|---|---|---|---|---|---|
| system clang-20 | (distro) | (distro) | | 173.6s | 136.0s | 1.00x |
| clang-23 znver5 | PGO+ThinLTO+BOLT | znver5 | znver5 | 123.6s | 92.2s | 1.48x |
| clang-23 znver2 | PGO+ThinLTO+BOLT | znver2 | znver5 | 122.6s | 90.3s | 1.51x |
| clang-23 x86-64-v3 | PGO+ThinLTO+BOLT | x86-64-v3 | znver5 | 122.7s | 90.3s | 1.51x |
| clang-23 x86-64-v3 | PGO+ThinLTO+BOLT | x86-64-v3 | znver2 | 123.8s | 90.4s | 1.50x |
| clang-23 x86-64-v3 | BOLT only | x86-64-v3 | znver5 | 136.1s | 99.6s | 1.37x |
| clang-23 x86-64-v2 | BOLT only | x86-64-v2 | znver2 | 139.9s | 101.7s | 1.34x |

## Key Takeaways

- All PGO+ThinLTO+BOLT variants within noise of each other (~90s Release, ~123s RelWithDebInfo)
- ISA level (znver2 vs znver5 vs x86-64-v3) irrelevant for compiler workload
- -mtune choice (znver2 vs znver5) irrelevant for compiler workload
- PGO+ThinLTO+BOLT combined: ~1.5x speedup over system clang-20
- BOLT alone: ~1.34-1.37x speedup -- accounts for most of the gain
- PGO+ThinLTO on top of BOLT: additional ~10% (1.37x -> 1.50x)

## Binary Size Impact of BOLT (clang-23, x86-64-v3 BOLT-only build)

| Binary | File (unstripped) | File (stripped) | .text |
|---|---|---|---|
| stage 1 | 163 MB | 136 MB | 134 MB |
| pre-BOLT | 219 MB | 137 MB | 134 MB |
| post-BOLT | 210 MB | 178 MB | 172 MB |

- BOLT grows .text by +28% (38 MB) for hot/cold code splitting
- Stripped post-BOLT is +30% larger than stripped pre-BOLT (178 vs 137 MB)
- Pre-BOLT unstripped is large (219 MB) due to `--emit-relocs` metadata

## Usage

```bash
# Full optimization (PGO+ThinLTO+BOLT):
./build-optimized-clang.sh --march x86-64-v3 --mtune znver5 \
  --cc clang-20 --cxx clang++-20

# BOLT only (no PGO, no LTO):
./build-optimized-clang.sh --march x86-64-v2 --mtune znver2 \
  --no-pgo --no-lto --cc clang-20 --cxx clang++-20
```
