#!/usr/bin/env bash
#
# Build an optimized Clang from source: PGO + ThinLTO + BOLT
#
# Usage:
#   ./build-optimized-clang.sh [--src DIR] [--workdir DIR] [--targets LIST]
#                              [--cc COMPILER] [--cxx COMPILER] [--jobs N]
#                              [--march ARCH] [--mtune ARCH]
#                              [--no-pgo] [--no-lto] [--no-bolt] [--no-benchmark]
#
# Prerequisites: cmake, ninja, ccache, mold (for benchmarks), system clang
#
# The script produces a self-contained tarball: clang-<VERSION>-<ARCH>.tar.gz
#
# For a portable build that runs on AMD Zen 1-5:
#   ./build-optimized-clang.sh --march znver2 --mtune znver5
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
LLVM_SRC=""
WORKDIR=""
TARGETS="X86;AMDGPU"
CC="${CC:-clang}"
CXX="${CXX:-clang++}"
JOBS="$(nproc)"
MARCH="native"
MTUNE="native"
DO_BOLT=1
DO_BENCH=1
DO_PGO=1
DO_LTO=1

# ---------------------------------------------------------------------------
# Parse arguments
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --src)        LLVM_SRC="$2";  shift 2 ;;
    --workdir)    WORKDIR="$2";   shift 2 ;;
    --targets)    TARGETS="$2";   shift 2 ;;
    --cc)         CC="$2";        shift 2 ;;
    --cxx)        CXX="$2";       shift 2 ;;
    --jobs)       JOBS="$2";      shift 2 ;;
    --march)      MARCH="$2";     shift 2 ;;
    --mtune)      MTUNE="$2";     shift 2 ;;
    --no-bolt)    DO_BOLT=0;      shift ;;
    --no-pgo)     DO_PGO=0;       shift ;;
    --no-lto)     DO_LTO=0;       shift ;;
    --no-benchmark) DO_BENCH=0;   shift ;;
    -h|--help)
      sed -n '2,/^$/s/^#//p' "$0"
      exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

# ---------------------------------------------------------------------------
# Resolve paths
# ---------------------------------------------------------------------------
if [[ -z "$LLVM_SRC" ]]; then
  if [[ -d "llvm-project/llvm" ]]; then
    LLVM_SRC="$(pwd)/llvm-project"
  else
    echo "Error: --src not specified and no llvm-project/ found in cwd" >&2
    exit 1
  fi
fi
LLVM_SRC="$(cd "$LLVM_SRC" && pwd)"

if [[ -z "$WORKDIR" ]]; then
  WORKDIR="$(pwd)"
fi
WORKDIR="$(cd "$WORKDIR" && pwd)"

# Determine architecture label for package naming
if [[ "$MARCH" != "native" ]]; then
  ARCH="$MARCH"
else
  ARCH="$(gcc -march=native -Q --help=target 2>/dev/null \
          | awk '/^\s*-march=/ {print $2}' || echo "native")"
  [[ -z "$ARCH" ]] && ARCH="native"
fi

echo "=== Optimized Clang Build ==="
echo "  LLVM source:  $LLVM_SRC"
echo "  Work dir:     $WORKDIR"
echo "  -march:       $MARCH"
echo "  -mtune:       $MTUNE"
echo "  Pkg arch:     $ARCH"
echo "  Targets:      $TARGETS"
echo "  System CC:    $CC"
echo "  System CXX:   $CXX"
echo "  Parallel:     $JOBS"
echo "  PGO:          $( (( DO_PGO )) && echo yes || echo no )"
echo "  ThinLTO:      $( (( DO_LTO )) && echo yes || echo no )"
echo "  BOLT:         $( (( DO_BOLT )) && echo yes || echo no )"
echo "  Benchmark:    $( (( DO_BENCH )) && echo yes || echo no )"
echo ""

cd "$WORKDIR"

# Timing helper
timer_start() { eval "__timer_$1=$(date +%s)"; }
timer_end() {
  local start end elapsed
  eval "start=\$__timer_$1"
  end=$(date +%s)
  elapsed=$((end - start))
  printf "  %-40s %dm %02ds\n" "$1" $((elapsed/60)) $((elapsed%60))
}

# ---------------------------------------------------------------------------
# Stage 1: Bootstrap compiler (clang + lld + bolt + profdata + merge-fdata)
# ---------------------------------------------------------------------------
echo ">>> Stage 1: Building bootstrap compiler..."
timer_start stage1

cmake -G Ninja -S "$LLVM_SRC/llvm" -B build-stage1 \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER="$CC" \
  -DCMAKE_CXX_COMPILER="$CXX" \
  -DCMAKE_C_COMPILER_LAUNCHER=ccache \
  -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
  -DCMAKE_C_FLAGS="-march=$MARCH -mtune=$MTUNE" \
  -DCMAKE_CXX_FLAGS="-march=$MARCH -mtune=$MTUNE" \
  -DLLVM_ENABLE_PROJECTS="clang;lld;bolt" \
  -DLLVM_ENABLE_RUNTIMES="compiler-rt" \
  -DLLVM_TARGETS_TO_BUILD="$TARGETS" \
  -DLLVM_USE_LINKER=mold \
  2>&1 | tail -3

ninja -C build-stage1 -j"$JOBS" clang lld llvm-bolt llvm-profdata merge-fdata llvm-strip
ninja -C build-stage1 -j"$JOBS" runtimes

timer_end stage1

STAGE1="$WORKDIR/build-stage1"

# Detect clang major version from the built binary
CLANG_VERSION="$("$STAGE1/bin/clang" --version | head -1 | grep -oP '\d+\.\d+\.\d+' | head -1)"
CLANG_MAJOR="${CLANG_VERSION%%.*}"
echo "  Clang version: $CLANG_VERSION (major: $CLANG_MAJOR)"

# ---------------------------------------------------------------------------
# Optional: Baseline benchmark (system compiler)
# ---------------------------------------------------------------------------
if (( DO_BENCH )); then
  echo ""
  echo ">>> Benchmark: baseline (system $CC)..."
  timer_start bench_baseline

  cmake -G Ninja -S "$LLVM_SRC/llvm" -B build-bench-baseline \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DCMAKE_C_COMPILER="$CC" \
    -DCMAKE_CXX_COMPILER="$CXX" \
    -DLLVM_ENABLE_PROJECTS=mlir \
    -DLLVM_TARGETS_TO_BUILD="$TARGETS" \
    -DLLVM_ENABLE_ASSERTIONS=ON \
    -DLLVM_USE_LINKER=mold \
    2>&1 | tail -3

  BASELINE_TIME="$( { /usr/bin/time -f '%e' ninja -C build-bench-baseline -j"$JOBS" mlir-opt; } 2>&1 | tail -1 )"
  timer_end bench_baseline
  echo "  Baseline wall time: ${BASELINE_TIME}s"
fi

# ---------------------------------------------------------------------------
# Optional: Stage 1 benchmark
# ---------------------------------------------------------------------------
if (( DO_BENCH )); then
  echo ""
  echo ">>> Benchmark: stage1 clang..."
  timer_start bench_stage1

  cmake -G Ninja -S "$LLVM_SRC/llvm" -B build-bench-stage1 \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DCMAKE_C_COMPILER="$STAGE1/bin/clang" \
    -DCMAKE_CXX_COMPILER="$STAGE1/bin/clang++" \
    -DLLVM_ENABLE_PROJECTS=mlir \
    -DLLVM_TARGETS_TO_BUILD="$TARGETS" \
    -DLLVM_ENABLE_ASSERTIONS=ON \
    -DLLVM_USE_LINKER="$STAGE1/bin/ld.lld" \
    2>&1 | tail -3

  STAGE1_TIME="$( { /usr/bin/time -f '%e' ninja -C build-bench-stage1 -j"$JOBS" mlir-opt; } 2>&1 | tail -1 )"
  timer_end bench_stage1
  echo "  Stage1 wall time: ${STAGE1_TIME}s"
fi

# ---------------------------------------------------------------------------
# Stage 2-3: PGO instrumentation + profile collection (optional)
# ---------------------------------------------------------------------------
if (( DO_PGO )); then
  echo ""
  echo ">>> Stage 2: Building PGO-instrumented compiler..."
  timer_start stage2

  cmake -G Ninja -S "$LLVM_SRC/llvm" -B build-stage2-instrumented \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$STAGE1/bin/clang" \
    -DCMAKE_CXX_COMPILER="$STAGE1/bin/clang++" \
    -DCMAKE_C_FLAGS="-march=$MARCH -mtune=$MTUNE" \
    -DCMAKE_CXX_FLAGS="-march=$MARCH -mtune=$MTUNE" \
    -DLLVM_ENABLE_PROJECTS="clang;lld" \
    -DLLVM_TARGETS_TO_BUILD="$TARGETS" \
    -DLLVM_USE_LINKER="$STAGE1/bin/ld.lld" \
    -DLLVM_BUILD_INSTRUMENTED=IR \
    -DLLVM_BUILD_RUNTIME=No \
    2>&1 | tail -3

  ninja -C build-stage2-instrumented -j"$JOBS" clang lld

  timer_end stage2

  echo ""
  echo ">>> Stage 3: Collecting PGO profiles (training build)..."
  timer_start stage3

  # Clear any stale profiles
  rm -rf build-stage2-instrumented/profiles
  mkdir -p build-stage2-instrumented/profiles

  cmake -G Ninja -S "$LLVM_SRC/llvm" -B build-profile-training \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DCMAKE_C_COMPILER="$WORKDIR/build-stage2-instrumented/bin/clang" \
    -DCMAKE_CXX_COMPILER="$WORKDIR/build-stage2-instrumented/bin/clang++" \
    -DLLVM_ENABLE_PROJECTS="clang;lld;mlir" \
    -DLLVM_TARGETS_TO_BUILD="$TARGETS" \
    -DLLVM_ENABLE_ASSERTIONS=ON \
    -DLLVM_USE_LINKER="$STAGE1/bin/ld.lld" \
    2>&1 | tail -3

  ninja -C build-profile-training -j"$JOBS" clang lld mlir-opt

  # Merge profiles
  "$STAGE1/bin/llvm-profdata" merge \
    -output="$WORKDIR/merged.profdata" \
    build-stage2-instrumented/profiles/*.profraw

  echo "  Merged profile: $(du -sh "$WORKDIR/merged.profdata" | cut -f1)"

  timer_end stage3
else
  echo ""
  echo ">>> Skipping PGO (stages 2-3)"
fi

# ---------------------------------------------------------------------------
# Stage 4: Final optimized compiler (PGO + ThinLTO)
# ---------------------------------------------------------------------------
echo ""
OPT_LABEL=""
(( DO_PGO )) && OPT_LABEL+="PGO+"
(( DO_LTO )) && OPT_LABEL+="ThinLTO+"
(( DO_BOLT )) && OPT_LABEL+="BOLT+"
OPT_LABEL="${OPT_LABEL%+}"  # trim trailing +
[[ -z "$OPT_LABEL" ]] && OPT_LABEL="plain"
echo ">>> Stage 4: Building ${OPT_LABEL} optimized compiler..."
timer_start stage4

EXTRA_LINKER_FLAGS=""
if (( DO_BOLT )); then
  EXTRA_LINKER_FLAGS="-Wl,--emit-relocs"
fi

CMAKE_STAGE4_ARGS=(
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_C_COMPILER="$STAGE1/bin/clang"
  -DCMAKE_CXX_COMPILER="$STAGE1/bin/clang++"
  -DCMAKE_C_FLAGS="-march=$MARCH -mtune=$MTUNE"
  -DCMAKE_CXX_FLAGS="-march=$MARCH -mtune=$MTUNE"
  -DLLVM_ENABLE_PROJECTS="clang;lld"
  -DLLVM_TARGETS_TO_BUILD="$TARGETS"
  -DLLVM_USE_LINKER="$STAGE1/bin/ld.lld"
  -DCMAKE_EXE_LINKER_FLAGS="$EXTRA_LINKER_FLAGS"
  -DCMAKE_SHARED_LINKER_FLAGS="$EXTRA_LINKER_FLAGS"
)

if (( DO_PGO )); then
  CMAKE_STAGE4_ARGS+=(-DLLVM_PROFDATA_FILE="$WORKDIR/merged.profdata")
fi
if (( DO_LTO )); then
  CMAKE_STAGE4_ARGS+=(-DLLVM_ENABLE_LTO=Thin)
fi

cmake -G Ninja -S "$LLVM_SRC/llvm" -B build-optimized \
  "${CMAKE_STAGE4_ARGS[@]}" \
  2>&1 | tail -3

ninja -C build-optimized -j"$JOBS" clang lld

timer_end stage4

# ---------------------------------------------------------------------------
# Stage 5: BOLT optimization (optional)
# ---------------------------------------------------------------------------
CLANG_BIN="clang-${CLANG_MAJOR}"

if (( DO_BOLT )); then
  echo ""
  echo ">>> Stage 5: Applying BOLT optimization..."
  timer_start stage5

  BOLT_PROF_DIR=$(mktemp -d "${TMPDIR:-/tmp}/bolt-prof.XXXXXX")

  # 5a. Instrument
  "$STAGE1/bin/llvm-bolt" \
    "build-optimized/bin/$CLANG_BIN" \
    -instrument \
    -instrumentation-file-append-pid \
    -instrumentation-file="$BOLT_PROF_DIR/clang.fdata" \
    -o "build-optimized/bin/${CLANG_BIN}.inst"

  mv "build-optimized/bin/$CLANG_BIN" "build-optimized/bin/${CLANG_BIN}.prebolt"
  mv "build-optimized/bin/${CLANG_BIN}.inst" "build-optimized/bin/$CLANG_BIN"

  # 5b. Training build
  cmake -G Ninja -S "$LLVM_SRC/llvm" -B build-bolt-training \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DCMAKE_C_COMPILER="$WORKDIR/build-optimized/bin/clang" \
    -DCMAKE_CXX_COMPILER="$WORKDIR/build-optimized/bin/clang++" \
    -DLLVM_ENABLE_PROJECTS="clang;lld" \
    -DLLVM_TARGETS_TO_BUILD="$TARGETS" \
    -DLLVM_ENABLE_ASSERTIONS=ON \
    -DLLVM_USE_LINKER="$STAGE1/bin/ld.lld" \
    2>&1 | tail -3

  ninja -C build-bolt-training -j"$JOBS" clang lld

  # 5c. Merge BOLT profiles (filter out non-data lines from merge-fdata)
  "$STAGE1/bin/merge-fdata" "$BOLT_PROF_DIR"/*.fdata \
    | grep -v '^Using legacy profile format' \
    | grep -v 'files merged' \
    > "$WORKDIR/clang.bolt.fdata"

  echo "  BOLT profile: $(du -sh "$WORKDIR/clang.bolt.fdata" | cut -f1)"

  # 5d. Optimize
  "$STAGE1/bin/llvm-bolt" \
    "build-optimized/bin/${CLANG_BIN}.prebolt" \
    -o "build-optimized/bin/$CLANG_BIN" \
    -data="$WORKDIR/clang.bolt.fdata" \
    -reorder-blocks=ext-tsp \
    -reorder-functions=cdsort \
    -split-functions \
    -split-all-cold \
    -dyno-stats 2>&1 | tail -5

  # Cleanup
  rm -rf "$BOLT_PROF_DIR" build-bolt-training

  timer_end stage5
fi

# ---------------------------------------------------------------------------
# Build compiler-rt for the optimized compiler
# ---------------------------------------------------------------------------
echo ""
echo ">>> Building compiler-rt for the optimized compiler..."
timer_start compilerrt

cmake -G Ninja \
  -S "$LLVM_SRC/runtimes" \
  -B build-optimized-rt \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER="$WORKDIR/build-optimized/bin/clang" \
  -DCMAKE_CXX_COMPILER="$WORKDIR/build-optimized/bin/clang++" \
  -DLLVM_ENABLE_RUNTIMES="compiler-rt" \
  -DCOMPILER_RT_BUILD_BUILTINS=ON \
  -DCOMPILER_RT_BUILD_SANITIZERS=ON \
  -DCOMPILER_RT_BUILD_XRAY=ON \
  -DCOMPILER_RT_BUILD_LIBFUZZER=ON \
  -DCOMPILER_RT_BUILD_PROFILE=ON \
  -DCOMPILER_RT_INSTALL_PATH="$WORKDIR/build-optimized/lib/clang/$CLANG_MAJOR" \
  -DCMAKE_INSTALL_PREFIX="$WORKDIR/build-optimized" \
  2>&1 | tail -3

ninja -C build-optimized-rt -j"$JOBS"
ninja -C build-optimized-rt install

timer_end compilerrt

# ---------------------------------------------------------------------------
# Package
# ---------------------------------------------------------------------------
echo ""
echo ">>> Packaging..."

PKG="clang-${CLANG_MAJOR}-${ARCH}"
rm -rf "$PKG"
mkdir -p "$PKG/bin" "$PKG/lib/clang/$CLANG_MAJOR"

# Binaries: copy and strip first, then create hardlinks.
# (hardlinks share inodes, so stripping after linking would only strip one name)
cp "build-optimized/bin/$CLANG_BIN" "$PKG/bin/$CLANG_BIN"
cp "build-optimized/bin/lld" "$PKG/bin/lld"

# Strip binaries (use llvm-strip for BOLT'd binary since GNU strip breaks BOLT section layout)
"$STAGE1/bin/llvm-strip" "$PKG/bin/$CLANG_BIN"
"$STAGE1/bin/llvm-strip" "$PKG/bin/lld"

# clang++ and clang++-NN must be hardlinks to clang-NN so argv[0] contains "++"
# (clang uses argv[0] to detect C++ driver mode)
ln "$PKG/bin/$CLANG_BIN" "$PKG/bin/clang++"
ln "$PKG/bin/$CLANG_BIN" "$PKG/bin/clang++-${CLANG_MAJOR}"

# Symlinks for other names (these resolve to clang-NN which is fine for C mode)
(cd "$PKG/bin" && ln -s "$CLANG_BIN" clang)
(cd "$PKG/bin" && ln -s "$CLANG_BIN" clang-cl)
(cd "$PKG/bin" && ln -s "$CLANG_BIN" clang-cpp)

# lld symlinks
(cd "$PKG/bin" && ln -s lld ld.lld)
(cd "$PKG/bin" && ln -s lld ld.lld-${CLANG_MAJOR})
(cd "$PKG/bin" && ln -s lld ld64.lld)
(cd "$PKG/bin" && ln -s lld lld-link)
(cd "$PKG/bin" && ln -s lld wasm-ld)

# Resource dir (headers + compiler-rt)
cp -a "build-optimized/lib/clang/$CLANG_MAJOR/include" "$PKG/lib/clang/$CLANG_MAJOR/"
cp -a "build-optimized/lib/clang/$CLANG_MAJOR/lib" "$PKG/lib/clang/$CLANG_MAJOR/"
if [[ -d "build-optimized/lib/clang/$CLANG_MAJOR/share" ]]; then
  cp -a "build-optimized/lib/clang/$CLANG_MAJOR/share" "$PKG/lib/clang/$CLANG_MAJOR/"
fi

# Strip compiler-rt shared libraries
find "$PKG/lib" -name '*.so' -exec "$STAGE1/bin/llvm-strip" {} +

# Verify
echo "  Verifying package..."
"$PKG/bin/clang" --version | head -1
echo 'int main(){}' | "$PKG/bin/clang" -x c - -o /dev/null
echo 'int main(){}' | "$PKG/bin/clang++" -x c++ - -o /dev/null
echo 'int main(){}' | "$PKG/bin/clang" -x c -fsanitize=address - -o /dev/null
echo 'int main(){}' | "$PKG/bin/clang" -x c -fprofile-generate - -o /dev/null
echo "  All checks passed."

# Create tarball
TARBALL="${PKG}.tar.gz"
tar czf "$TARBALL" "$PKG"/
echo ""
echo "  Package: $TARBALL ($(du -sh "$TARBALL" | cut -f1))"
echo "  Contents: $(du -sh "$PKG" | cut -f1) uncompressed"

# ---------------------------------------------------------------------------
# Optional: Final benchmark
# ---------------------------------------------------------------------------
if (( DO_BENCH )); then
  echo ""
  echo ">>> Benchmark: optimized clang..."
  timer_start bench_optimized

  cmake -G Ninja -S "$LLVM_SRC/llvm" -B build-bench-optimized \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DCMAKE_C_COMPILER="$WORKDIR/$PKG/bin/clang" \
    -DCMAKE_CXX_COMPILER="$WORKDIR/$PKG/bin/clang++" \
    -DLLVM_ENABLE_PROJECTS=mlir \
    -DLLVM_TARGETS_TO_BUILD="$TARGETS" \
    -DLLVM_ENABLE_ASSERTIONS=ON \
    -DLLVM_USE_LINKER="$WORKDIR/$PKG/bin/ld.lld" \
    2>&1 | tail -3

  OPTIMIZED_TIME="$( { /usr/bin/time -f '%e' ninja -C build-bench-optimized -j"$JOBS" mlir-opt; } 2>&1 | tail -1 )"
  timer_end bench_optimized
  echo "  Optimized wall time: ${OPTIMIZED_TIME}s"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "============================================="
echo "  Build complete!"
echo "============================================="
echo ""
echo "  Package: $WORKDIR/$TARBALL"
echo ""

if (( DO_BENCH )); then
  # Compute speedups
  SPEEDUP_S1=$(awk "BEGIN {printf \"%.2f\", $BASELINE_TIME / $STAGE1_TIME}")
  SPEEDUP_OPT=$(awk "BEGIN {printf \"%.2f\", $BASELINE_TIME / $OPTIMIZED_TIME}")

  FMT_BASELINE=$(awk "BEGIN {m=int($BASELINE_TIME/60); s=$BASELINE_TIME-m*60; printf \"%dm %04.1fs\", m, s}")
  FMT_STAGE1=$(awk "BEGIN {m=int($STAGE1_TIME/60); s=$STAGE1_TIME-m*60; printf \"%dm %04.1fs\", m, s}")
  FMT_OPTIMIZED=$(awk "BEGIN {m=int($OPTIMIZED_TIME/60); s=$OPTIMIZED_TIME-m*60; printf \"%dm %04.1fs\", m, s}")

  printf "  %-25s %-12s %s\n" "Compiler" "Wall time" "Speedup"
  printf "  %-25s %-12s %s\n" "-------------------------" "------------" "-------"
  printf "  %-25s %-12s %s\n" "system ($CC)" "$FMT_BASELINE" "1.00x"
  printf "  %-25s %-12s %s\n" "stage1 (-march=$MARCH)" "$FMT_STAGE1" "${SPEEDUP_S1}x"
  printf "  %-25s %-12s %s\n" "optimized (${OPT_LABEL})" "$FMT_OPTIMIZED" "${SPEEDUP_OPT}x"
fi

echo ""
echo "  Install: extract $TARBALL and add bin/ to PATH"
echo ""
