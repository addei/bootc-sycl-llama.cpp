# bootc-sycl-llama.cpp

A [`bootc`](https://containers.github.io/bootc/) (bootable container) image that
turns a machine into an immutable **Intel GPU** LLM inference host: Fedora + the
in-tree `xe` driver + the full Intel **oneAPI / Level Zero** compute stack + a
**SYCL-built `llama.cpp`** serving an OpenAI-compatible API on boot.

> **Built for and validated on the Intel Arc Pro B70** (Battlemage / Xe2). The
> stack is generic to Intel `xe`-class GPUs (Arc / Arc Pro, Xe / Xe2), but only
> the B70 has been measured here — other cards should work with the same
> packages, though VRAM size, PCI IDs and exact throughput will differ.
>
> Built and validated against the setup notes in `installation.md` and the
> community benchmark repo
> [PMZFX/intel-arc-pro-b70-benchmarks](https://github.com/PMZFX/intel-arc-pro-b70-benchmarks).
> On this hardware **SYCL decodes ~2× faster than Vulkan**, so SYCL is the
> default backend.

## What's inside

| Component | Purpose |
|-----------|---------|
| `quay.io/fedora/fedora-bootc:44` | Bootable base (kernel + in-tree `xe` driver + systemd) |
| `intel-level-zero`, `oneapi-level-zero` | Level Zero GPU driver — **required** for SYCL on GPU |
| `intel-opencl` (NEO), `intel-igc`, `intel-gmmlib` | GPU userspace / compiler |
| `intel-oneapi-runtime-{dpcpp-cpp,mkl,tbb}` | oneAPI redistributable runtime libs |
| `llama.cpp` (SYCL build) | Inference engine, `-O3 -DNDEBUG`, at `/opt/llama.cpp/build-sycl/bin` |
| `llama-server.service` | systemd unit serving the API (disabled until a model exists) |
| `clinfo`, `intel-gpu-tools` | Diagnostics (`gputop`; note `intel_gpu_top` doesn't support `xe`) |

Model weights are **not** baked in — stage them on the host under
`/var/lib/llama/models` (keeps the image small and license-clean).

## Hardware / host requirements

- An Intel GPU supported by the in-tree `xe` driver (Arc / Arc Pro, Xe / Xe2).
  **Validated on the Intel Arc Pro B70** (Battlemage, PCI ID `8086:e223`) — bare
  metal **or** an SR-IOV VF passed to a VM. Other `xe`-class cards should work
  with the same software stack; adjust for their PCI ID and VRAM.
- GPU render node `/dev/dri/renderD128` available to the host OS.
- RAM ≥ model size + headroom. SYCL stages weights through **anonymous host RAM**
  at load time, so size RAM (or swap) accordingly — e.g. a ~21 GiB 35B model
  needs comparable host RAM/swap during load even when it ends up in VRAM.
- VRAM ≥ model size for full offload (`-ngl 99`). The validated B70 VF exposes
  **~28.5 GiB usable VRAM** — fits a ~32B Q4 model fully offloaded; size to your
  card otherwise.

## Build

Configure once, then use the helper scripts (copy `.env.example` to `.env` to set
defaults; CLI flags override):

```bash
cp .env.example .env        # edit IMAGE_NAME / REGISTRY / LLAMA_CPP_REF as needed

./build.sh                                   # build locally (Fedora 44, llama.cpp master)
./build.sh --llama-ref b9712                 # pin a llama.cpp commit/tag
./build.sh --registry registry.internal --push   # build + push
```

Equivalent raw `podman` build:

```bash
podman build \
  --build-arg LLAMA_CPP_REF=<commit-or-tag> \
  --build-arg FEDORA_VERSION=44 \
  -t localhost/bootc-sycl-llama.cpp:latest .
```

The build is multi-stage: a `fedora:44` **builder** compiles `llama.cpp` with the
oneAPI DPC++ compiler, and the final `fedora-bootc` image carries only the
runtime libraries + binaries. The build **fails fast** if `GGML_SYCL` didn't
actually enable or `libggml-sycl.so` is missing.

## Deploy

Push to a registry your target can reach, then switch an existing system onto it:

```bash
podman push localhost/bootc-sycl-llama.cpp:latest <registry>/bootc-sycl-llama.cpp:latest

# On the target host (already running any bootc/Fedora system):
sudo bootc switch <registry>/bootc-sycl-llama.cpp:latest
sudo systemctl reboot
```

Or generate a bootable disk image for a fresh install with
[`bootc-image-builder`](https://github.com/osbuild/bootc-image-builder) via the
helper script. Copy the example config and set your install user / SSH key first
(`config.toml` is gitignored):

```bash
cp config.toml.example config.toml
```

```bash
./create-disk-image.sh                # qcow2 for QEMU testing
./create-disk-image.sh --type raw     # raw disk image for VMs
./create-disk-image.sh --type iso     # ISO installer for bare metal
```

The result is written under `./output/` — the ISO at
`output/bootiso/install.iso`, raw/qcow2 disks undergit pull origin main --allow-unrelated-histories --no-rebase `output/<type>/`.

## Run inference

1. **Stage a model** on the host:

   ```bash
   sudo mkdir -p /var/lib/llama/models
   # e.g. pull a GGUF
   sudo curl -L -o /var/lib/llama/models/model.gguf <gguf-url>
   ```

2. **Configure** the server:

   ```bash
   sudoedit /etc/llama/llama-server.env
   ```

   ```ini
   LLAMA_MODEL=/var/lib/llama/models/gemma-4-26B-A4B-it-qat-UD-Q4_K_XL.gguf
   LLAMA_NGL=99
   LLAMA_MODEL_DRAFT=/var/lib/llama/models/gemma-4-26B-A4B-it-Q4_0-MTP.gguf
   LLAMA_NGLD=99
   LLAMA_SPEC_TYPE=draft-mtp
   LLAMA_SPEC_DRAFT_N_MAX=4
   LLAMA_CTX=8192
   LLAMA_FLASH_ATTN=on
   LLAMA_CTK=q8_0
   LLAMA_CTV=q8_0
   LLAMA_NO_MMAP=true
   LLAMA_TEMP=1.0
   LLAMA_TOP_P=0.95
   LLAMA_TOP_K=64
   LLAMA_BATCH=512
   LLAMA_UBATCH=512
   LLAMA_PARALLEL=1
   LLAMA_THREADS=4
   LLAMA_REPEAT_PENALTY=1.0
   LLAMA_API_KEY=
   LLAMA_METRICS=true
   LLAMA_HOST=0.0.0.0
   LLAMA_PORT=8080
   ```

3. **Enable the service:**

   ```bash
   sudo systemctl enable --now llama-server.service
   curl http://localhost:8080/v1/models
   ```

   The unit has `ConditionPathExistsGlob=/var/lib/llama/models/*.gguf`, so it
   stays inert until a model is present.

### Ad-hoc / manual

The binaries are on `PATH` (via `/etc/profile.d/llama.sh`) with the GPU
pre-selected:

```bash
# Quick benchmark
llama-bench -m /var/lib/llama/models/model.gguf -ngl 99

# One-off server
ONEAPI_DEVICE_SELECTOR=level_zero:gpu \
  llama-server -m /var/lib/llama/models/model.gguf -ngl 99 -fa on -c 8192 \
  --host 0.0.0.0 --port 8080
```

## Verify the GPU stack

```bash
bootc status                         # image booted
lspci -nn | grep 8086:e223           # B70 VF/PF present
clinfo | grep 'Platform Name'        # -> Intel(R) OpenCL Graphics
sycl-ls                              # -> [level_zero:gpu] ... Arc Pro B70
```

If `sycl-ls` shows only `[opencl:gpu]` (no `level_zero:gpu`), the Level Zero
driver isn't loading and SYCL will fall back to CPU — check that
`intel-level-zero` is present and `/dev/dri/renderD128` is accessible.

## Reference benchmarks (Arc Pro B70 VF, `-ngl 99`) on Fedora 44 Server VM + SR-IOV VF passthrough

| Model | Quant | Backend | pp (t/s) | tg (t/s) |
|-------|-------|---------|---------:|---------:|
| Qwen2.5 3B | Q4_K_M | Vulkan | 3045 | 77.7 |
| Qwen2.5 3B | Q4_K_M | **SYCL** | 2574 | **152.3** |
| Gemma 3 12B | Q4_K_M | Vulkan | 719 | 28.8 |
| Gemma 3 12B | Q4_K_M | **SYCL** | 624 | **48.7** |
| Qwen3 35B-A3B | Q4_K_XL | Vulkan | 1299 | 43.2 |
| Qwen3 35B-A3B | Q4_K_XL | **SYCL** | 1042 | **76.9** |

SYCL wins decode (`tg`) across the board; Vulkan edges prompt processing (`pp`).
MoE models (e.g. 35B-A3B) are the efficiency sweet spot.

## Configuration reference

| File | Role |
|------|------|
| `Containerfile` | Multi-stage build definition |
| `build.sh` | Build (and optionally push) the container image |
| `create-disk-image.sh` | Produce a bootable qcow2/raw/iso via bootc-image-builder |
| `.env.example` | Copy to `.env`; default config sourced by the scripts |
| `config.toml.example` | Copy to `config.toml`; bootc-image-builder customizations (install user, SSH key) |
| `bootc-plan.md` | Design rationale, package set, architecture |
| `systemd/llama-server.service` | systemd unit for the API server |
| `systemd/llama-server.env` | Default runtime config (copied to `/etc/llama/`) |

### Build args

| Arg | Default | Notes |
|-----|---------|-------|
| `FEDORA_VERSION` | `44` | Must match builder + bootc base |
| `LLAMA_CPP_REF` | `master` | Pin a commit/tag for reproducible builds |

## Notes & gotchas

- **`xe`, not `i915`** — recent Intel GPUs (Arc / Xe / Xe2, including the
  validated Battlemage B70) use the `xe` driver, already in the `fedora-bootc`
  kernel; no DKMS/out-of-tree module needed. Older cards on `i915` are out of
  scope here.
- **Level Zero is mandatory** for GPU SYCL; without it you silently get CPU.
- **NDEBUG build matters** — stock llama.cpp builds leave asserts on and lose
  ~50% prefill; this image builds with `-O3 -DNDEBUG`.
- **`setvars.sh` not required at runtime** — oneAPI lib paths are wired via
  `/etc/ld.so.conf.d/llama-oneapi.conf`.
- **Host RAM at load** — SYCL stages weights through anonymous host RAM; ensure
  enough RAM/swap for large models even though they run in VRAM.

## License

MIT (this packaging). `llama.cpp` is MIT; Intel oneAPI components retain their
respective Intel licenses.
