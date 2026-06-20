# bootc Image Plan — Intel GPU (SYCL) + llama.cpp

A bootable container (`bootc`) image that boots Fedora, brings up an **Intel GPU**
with the in-tree `xe` driver, ships the full Intel **oneAPI / Level Zero** compute
stack, and includes a **SYCL-built `llama.cpp`** ready to serve LLMs on the GPU.

**Built for and validated on the Intel Arc Pro B70** (Battlemage / Xe2). The
stack is generic to `xe`-class Intel GPUs (Arc / Arc Pro, Xe / Xe2); only the B70
is measured here, so VRAM size, PCI IDs and throughput will differ on other cards.

Derived from the validated bare-metal/VM setup in
`notes/ai/dataai/installation.md` and cross-checked against the community
benchmark repo [PMZFX/intel-arc-pro-b70-benchmarks](https://github.com/PMZFX/intel-arc-pro-b70-benchmarks).

## Goals

- **Immutable, reproducible** GPU inference host — the whole stack (driver
  userspace, oneAPI runtime, llama.cpp) baked into one OCI image, deployed with
  `bootc`.
- **SYCL is the primary backend** (decode ~2× Vulkan on the validated B70); Vulkan
  optional.
- **GPU passthrough or bare metal** — works on bare metal or as an SR-IOV VF guest
  (same `xe` + Level Zero chain).
- A **`llama-server` systemd unit** so the box serves an OpenAI-compatible API on
  boot.

## Non-Goals

- Not a general desktop image (headless compute only).
- No model weights baked in (pulled at runtime to a persistent volume; keeps the
  image small and license-clean).
- No multi-distro support — Fedora `bootc` only (matches the validated stack).

## Key Constraints & Findings (carried over)

| Finding | Source | Consequence for the image |
|---------|--------|---------------------------|
| `xe` is the in-tree driver for recent Intel GPUs (not `i915`) | installation.md | Kernel from `fedora-bootc` already ships `xe`; no DKMS needed. |
| Level Zero GPU driver (`intel-level-zero`) is **required** | installation.md | Must be in the final image, else SYCL falls back to CPU. |
| `intel-opencl` (NEO) provides `libigdrcl.so` | installation.md | Needed for OpenCL device + some tooling. |
| SYCL build needs oneAPI DPC++ (`icpx`) + MKL | installation.md | Build stage only — runtime needs just the redistributable libs. |
| NDEBUG/`-O3` build flag → ~2× prefill | benchmarks repo (FINDINGS) | Build with `-DCMAKE_CXX_FLAGS_RELEASE="-O3 -DNDEBUG"`. |
| SYCL decode ≈ 2× Vulkan | benchmarks repo + our table | Default the systemd unit to the SYCL binary. |
| `setvars.sh` is per-shell | installation.md | Bake env (`LD_LIBRARY_PATH`, `PATH`) into the image / unit, not a login shell. |
| SYCL stages weights through host RAM at load | installation.md | Document RAM sizing; not an image concern but a deploy note. |

## Architecture — multi-stage build

```
┌──────────────────────────────────────────────────────────┐
│ Stage 1: builder  (fedora:44 + oneAPI repo)              │
│  - intel-oneapi-compiler-dpcpp-cpp, intel-oneapi-mkl-devel│
│  - intel-level-zero, level-zero-devel, intel-opencl       │
│  - git clone llama.cpp, cmake -DGGML_SYCL=ON              │
│  - -DCMAKE_CXX_FLAGS_RELEASE="-O3 -DNDEBUG"               │
│  → produces /opt/llama.cpp/build-sycl/bin/*               │
└──────────────────────────────────────────────────────────┘
                         │ copy artifacts + redistributable libs
                         ▼
┌──────────────────────────────────────────────────────────┐
│ Stage 2: final  (quay.io/fedora/fedora-bootc:44)         │
│  - oneAPI RUNTIME only (compiler-rt, mkl runtime, tbb)    │
│  - intel-level-zero, intel-opencl, intel-igc, gmmlib      │
│  - llama.cpp binaries + libs from builder                 │
│  - /etc/profile.d + ld.so.conf.d for oneAPI libs          │
│  - systemd unit: llama-server.service (SYCL, GPU)         │
│  - bootc-compatible (kernel, systemd from base)           │
└──────────────────────────────────────────────────────────┘
```

Why multi-stage: the oneAPI **DPC++ compiler + MKL-devel** are multi-GB and only
needed to *build*. The final image carries only the **redistributable runtime**
libraries, keeping it lean and bootc-pushable.

## Package set

**Builder (build-time only):**
- `intel-oneapi-compiler-dpcpp-cpp`, `intel-oneapi-mkl-devel`
- `intel-level-zero`, `level-zero-devel`, `intel-opencl`
- `git cmake gcc-c++ ninja-build`

**Final (runtime):**
- oneAPI runtime: `intel-oneapi-runtime-dpcpp-cpp`, `intel-oneapi-runtime-mkl`,
  `intel-oneapi-runtime-tbb` (redistributable libs only)
- GPU userspace: `intel-level-zero`, `intel-opencl`, `intel-igc`,
  `intel-gmmlib`, `oneapi-level-zero`
- Diagnostics: `clinfo`, `intel-gpu-tools` (`gputop`; note `intel_gpu_top`
  doesn't support `xe`)
- Base bootc bits inherited from `fedora-bootc` (kernel + `xe`, systemd, dnf)

## Runtime layout

- llama.cpp → `/opt/llama.cpp/` (binaries under `build-sycl/bin/`)
- oneAPI runtime libs → `/opt/intel/oneapi/redist` (or installed via runtime RPMs)
- `ld.so.conf.d/oneapi.conf` so the loader finds MKL/DPC++/TBB without `setvars.sh`
- Models → `/var/lib/llama/models` (persistent; **not** in the image)
- Service env → `ONEAPI_DEVICE_SELECTOR=level_zero:gpu`

## systemd service (baked in, disabled by default)

`llama-server.service` runs:
```
/opt/llama.cpp/build-sycl/bin/llama-server \
  -m /var/lib/llama/models/<model>.gguf \
  -ngl 99 -fa on -c 8192 --host 0.0.0.0 --port 8080
```
- `Environment=ONEAPI_DEVICE_SELECTOR=level_zero:gpu`
- `DeviceAllow=/dev/dri/renderD128` + render group
- Enabled via a drop-in / `bootc` config once a model is present.

## Validation steps (post-deploy)

1. `bootc status` — image booted.
2. `lspci -nn | grep 8086:e223` — VF/PF visible.
3. `clinfo | grep 'Platform Name'` → `Intel(R) OpenCL Graphics`.
4. `ONEAPI_DEVICE_SELECTOR=level_zero:gpu /opt/llama.cpp/build-sycl/bin/llama-ls-sycl-device`
   (or `sycl-ls`) shows `[level_zero:gpu] ... Arc Pro B70`.
5. `llama-bench` on a small GGUF → `backend = SYCL`, non-trivial `pp512`.

## Build & deploy commands

```bash
# Build
podman build -t localhost/bootc-sycl-llama.cpp:latest .

# Push to a registry
podman push localhost/bootc-sycl-llama.cpp:latest <registry>/bootc-sycl-llama.cpp:latest

# Deploy onto an existing system (switch the running OS to this image)
sudo bootc switch <registry>/bootc-sycl-llama.cpp:latest
sudo systemctl reboot
```

## Open questions / follow-ups

- Pin a llama.cpp commit (reproducibility) vs. track `master` (newest arch
  support, e.g. `qwen35moe`, MTP). Plan: pin a tag, document how to bump.
- oneAPI runtime RPM names occasionally drift — resolve by provided library at
  build time (same `repoquery --whatprovides` trick as installation.md) if a
  literal package name fails.
- Optional second binary: Vulkan build for prompt-processing-heavy workloads.
