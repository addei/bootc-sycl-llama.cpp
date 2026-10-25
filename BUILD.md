# Build & Deploy Guide

End-to-end workflow for building `bootc-sycl-llama.cpp`, pushing it to the
internal Harbor registry, generating an installer ISO, and bringing up a VM with
the Intel GPU passed through.

- **Registry:** `harbor.haow.fi`
- **Project:** `bootc-images`
- **Image:** `harbor.haow.fi/bootc-images/bootc-sycl-llama.cpp`
- **Target:** Intel GPU host (validated on Arc Pro B70 / Battlemage), bare metal
  or an SR-IOV VF in a VM.

## Pipeline overview

```mermaid
flowchart LR
    A[Containerfile] -->|build.sh| B[OCI image]
    B -->|build.sh --push| C[(harbor.haow.fi/<br/>bootc-images)]
    C -->|create-disk-image.sh --type iso| D[installer ISO]
    D -->|install| E[VM / bare metal]
    E -->|GPU passthrough +<br/>bootc switch updates| F[llama-server]
```

## Prerequisites

- `podman` (rootful or rootless) on the build host.
- Network access to `harbor.haow.fi` and credentials for the `bootc-images`
  project (push permission).
- For the ISO step: ability to run `quay.io/centos-bootc/bootc-image-builder`
  (needs `sudo podman --privileged`).
- A hypervisor that can pass an Intel GPU (or SR-IOV VF) to the guest
  (Proxmox/KVM/libvirt).

---

## Step 1 — Configure

Copy the example env and set the registry to the Harbor project:

```bash
cd bootc-sycl-llama.cpp
cp .env.example .env
```

Edit `.env`:

```ini
IMAGE_NAME="bootc-sycl-llama.cpp"
REGISTRY="harbor.haow.fi/bootc-images"
FEDORA_VERSION="44"
PLATFORM="linux/amd64"
LLAMA_CPP_REF="master"     # pin a tag (e.g. b9712) for reproducible builds
```

> The scripts build the full reference as `${REGISTRY}/${IMAGE_NAME}`, i.e.
> `harbor.haow.fi/bootc-images/bootc-sycl-llama.cpp`.

## Step 2 — Log in to Harbor

```bash
podman login harbor.haow.fi
# Username + CLI secret / password for the bootc-images robot or your account
```

## Step 3 — Build the image

Local build first (no push) to validate the Containerfile:

```bash
./build.sh
```

The build is multi-stage and **fails fast** if the SYCL backend didn't actually
enable (`GGML_SYCL:BOOL=ON`) or `libggml-sycl.so` is missing. Expect a long first
run — the builder stage pulls the multi-GB oneAPI DPC++ compiler + MKL and
compiles `llama.cpp`.

Tags applied: `YYYYMMDD` (today) and `latest`.

## Step 4 — Build + push to Harbor

```bash
./build.sh --push
```

(Equivalently `./build.sh --registry harbor.haow.fi/bootc-images --push` if you
didn't set `REGISTRY` in `.env`.) This pushes both the date tag and `latest`:

```
harbor.haow.fi/bootc-images/bootc-sycl-llama.cpp:YYYYMMDD
harbor.haow.fi/bootc-images/bootc-sycl-llama.cpp:latest
```

## Step 5 — Generate the installer ISO

Copy the example config and edit it to set the install user + SSH key.
`config.toml` is gitignored so your key is never committed:

```bash
cp config.toml.example config.toml
```

```toml
[[customizations.user]]
name = "admin"
groups = ["wheel"]
key = "ssh-ed25519 AAAA... you@host"
```

> **Do not** add `render`/`video` to the user's `groups` here. Those groups
> exist only in the deployed image (via `sysusers.d`), not in the Anaconda
> installer environment, so the install aborts while creating the user. A
> first-boot service adds the login user to `render`/`video` automatically, and
> `llama-server.service` has GPU access on its own — so you never set them here.

Then build the ISO. bootc-image-builder no longer pulls images itself — it
reads the local (root) podman store — so the script pulls the image into root's
store first. For a private registry, log in to root's podman once beforehand:

```bash
sudo podman login harbor.haow.fi      # one-time, for root's store
./create-disk-image.sh --type iso
```

Output lands in `./output/`. The ISO is written to
`output/bootiso/install.iso` (raw/qcow2 builds land in `output/<type>/`). For a
raw/qcow2 disk instead, use `--type raw` or `--type qcow2`.

> If Harbor needs auth for the pull, the script auto-mounts your
> `containers/auth.json`; make sure `podman login harbor.haow.fi` succeeded.

## Step 6 — Create the VM

1. Upload `output/bootiso/install.iso` to your hypervisor's ISO storage.
2. Create a VM (UEFI/OVMF firmware, disk ≥ 30 GiB). **Size RAM to cover model
   load**: the SYCL backend stages the *entire* model through anonymous host RAM
   before it lands in VRAM (unlike Vulkan, which mmaps the GGUF), so host RAM —
   not just VRAM — must hold the weights. Budget **host RAM ≥ model size + ~4 GiB**
   (e.g. a ~14 GiB q4_0 26B wants ≥ 18–20 GiB RAM). If you can't give it that much
   RAM, add swap to lift the kernel's commit limit — slower on first load but it
   works (see below). Too little of both → load fails with
   `__vm_enough_memory: ... not enough memory for the allocation` (commit-limit
   refusal) or an OOM-kill.
3. **Attach the GPU**: pass the Intel GPU PCI device, or an SR-IOV VF, to the VM
   (e.g. Proxmox *Hardware → Add → PCI Device*; pick the VF, e.g. `0000:0c:00.1`).
4. Boot from the ISO and complete the install; reboot into the bootc system.

> **Adding swap (when RAM is tight).** `/var` and `/etc` are writable on bootc, so
> a swapfile persists cleanly:
>
> ```bash
> sudo fallocate -l 24G /var/swapfile || \
>   sudo dd if=/dev/zero of=/var/swapfile bs=1M count=24576
> sudo chmod 600 /var/swapfile
> sudo mkswap /var/swapfile
> sudo swapon /var/swapfile
> echo '/var/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab   # persist
> ```
>
> Size swap so that **RAM + swap ≥ model size + ~4 GiB**.


## Step 7 — First boot

Verify the GPU stack:

```bash
bootc status
lspci -nn | grep -i 8086            # GPU / VF present
clinfo | grep 'Platform Name'        # -> Intel(R) OpenCL Graphics
sycl-ls                              # -> [level_zero:gpu] ...
```

Stage a model and start the server:

```bash
sudo mkdir -p /var/lib/llama/models
sudo curl -L -o /var/lib/llama/models/model.gguf <gguf-url>
sudoedit /etc/llama/llama-server.env   # set LLAMA_MODEL + options
sudo systemctl enable --now llama-server.service
curl http://localhost:8080/v1/models
```

## Step 8 — Updates

The host tracks the image tag it was installed from. To roll out a new build:

```bash
# rebuild + push
./build.sh --push

# on the VM
sudo bootc upgrade        # or: sudo bootc switch harbor.haow.fi/bootc-images/bootc-sycl-llama.cpp:latest
sudo systemctl reboot
```

`bootc` keeps the previous deployment for rollback (`sudo bootc rollback`).

> **Private registry auth for `bootc upgrade`.** `bootc` does *not* read
> podman's login store — it reads `/etc/ostree/auth.json`. A plain
> `podman login` won't work (and root's login lands in `/run/containers/0/`,
> which is tmpfs and lost on reboot). Write the credentials to the persistent
> path once:
>
> ```bash
> sudo mkdir -p /etc/ostree
> sudo podman login --authfile /etc/ostree/auth.json harbor.haow.fi
> sudo chmod 600 /etc/ostree/auth.json
> ```
>
> After that, `sudo bootc upgrade` can pull from Harbor on every update.

---

## Performance tuning

The image ships the full llama.cpp toolset (the Containerfile copies the entire
`build-sycl/bin`), so `llama-bench` is on `PATH` for benchmarking. Stop
`llama-server` first so the bench isn't competing for VRAM:

```bash
sudo systemctl stop llama-server
MODEL=/var/lib/llama/models/gemma-4-12B-it-qat-UD-Q4_K_XL.gguf
UR_L0_ENABLE_RELAXED_ALLOCATION_LIMITS=1 ONEAPI_DEVICE_SELECTOR=level_zero:gpu \
  llama-bench -m "$MODEL" -ngl 99 -fa 1 -ctk q8_0 -ctv q8_0 \
    -ub 512,1024,2048 -p 2048 -n 128 -d 0,16384 -o md
```

**Findings on the Arc Pro B70 (Gemma 4 12B Q4_K_XL, flash attn on, q8_0 KV):**

| `-ub` | pp2048 @ d0 | pp2048 @ d16k | tg128 @ d0 | tg128 @ d16k |
|------:|------------:|--------------:|-----------:|-------------:|
| 512  | 462 | 330 | 44.98 | 21.03 |
| 1024 | 549 | 343 | 45.00 | 21.45 |
| 2048 | 591 | 350 | 44.91 | 21.44 |

- **`-ub` only moves prompt prefill, never generation.** Token generation is
  memory-bandwidth-bound and stays flat (~45 t/s @ d0, ~21 t/s @ d16k) at every
  `-ub`. Raising `-ub` will not speed up decoding — only prefill of new prompts.
- **Larger `-ub` is a free prefill win** with diminishing returns:
  512→1024 = +19 %, 1024→2048 = +8 % (+28 % total at empty context). The benefit
  shrinks to ~+6 % at 16k depth, where attention over the KV cache dominates.
  The default in `llama-server.env` is therefore `LLAMA_UBATCH=2048`; on a 32 GiB
  VF the extra compute buffer is negligible. Lower it only if VRAM is tight.
- **Generation slows with context depth, not with `-ub`.** tg fell 45 → 21 t/s
  (−53 %) from 0 → 16k. When a long-context run *looks* slow, suspect depth
  first — a low t/s at deep context is expected, not a misconfiguration.
- **`llama-bench` benchmarks the target model only** (no draft/MTP head). To
  measure MTP's decode speedup, compare `llama-server` `timings.predicted_per_second`
  with the draft model enabled vs. disabled at a matched context depth — this
  table is the no-MTP baseline.

---

## Troubleshooting

**SYCL reports "No device of requested type available" (but `clinfo` sees the GPU).**
The SYCL Unified Runtime adapters failed to load. Confirm with the loader log:

```bash
UR_LOG_LOADER="level:info;output:stderr" llama-ls-sycl-device 2>&1 | head
```

If it says `libumf.so.1: cannot open shared object file`, the **Unified Memory
Framework** library is missing. `libumf` is a standalone oneAPI component
(`/opt/intel/oneapi/umf/<ver>/lib/libumf.so.1`); it is **not** shipped by any
`intel-oneapi-runtime-*` RPM and has no soname `Provides`, so nothing pulls it
in. The Containerfile copies it out of the builder explicitly — if you refactor
the runtime libs, make sure `libumf.so.1` still lands on the loader path
(`/opt/llama.cpp/lib`). `clinfo` keeps working regardless because it uses the
OpenCL ICD directly, bypassing SYCL/UR.

---

**`llama-server` crashes immediately with `status=4/ILL` / "dumped core" in
`ggml_cpu_init`.** This is an *illegal instruction*, not a GPU fault — the
coredump backtrace starts at `ggml_cpu_init` → `ggml_backend_cpu_reg` (the CPU
backend registers itself at startup, even for SYCL runs). The image was built on
a host whose CPU is wider than the VM's vCPU, and `-march=native` baked
instructions (AVX-512, etc.) the VM can't execute. The Containerfile builds with
`-DGGML_NATIVE=OFF -DGGML_AVX2=ON -DGGML_FMA=ON` to pin a portable baseline. If
the VM's vCPU is even narrower (e.g. plain `qemu64`), lower the baseline
(`-DGGML_AVX2=OFF`) or set the VM CPU model to `host-passthrough`. Check what the
vCPU actually exposes with `lscpu | grep -i flags`.

---

**`llama-server` fails to load a large model with `ggml_backend_sycl_buffer_type_alloc_buffer:
can't allocate N Bytes of memory on device` — while VRAM is mostly free.**
The Level Zero / Unified Runtime default caps a *single* `malloc_device` at
**4 GiB**, so a model whose weights buffer exceeds that (e.g. a ~13 GiB q4_0 26B)
fails even though the device reports tens of GiB free — it's a per-allocation cap,
not VRAM exhaustion. The service sets `UR_L0_ENABLE_RELAXED_ALLOCATION_LIMITS=1`
(see `systemd/llama-server.service`) to allow >4 GiB allocations. To apply it on a
running host without rebuilding, add the line to `/etc/llama/llama-server.env` and
`sudo systemctl restart llama-server`. (If instead the model genuinely doesn't fit,
the same error appears — lower `LLAMA_CTX` or `LLAMA_NGL`.)

---

## Quick reference

| Action | Command |
|--------|---------|
| Build local | `./build.sh` |
| Build + push | `./build.sh --push` |
| Pin llama.cpp | `./build.sh --llama-ref b9712 --push` |
| ISO installer | `./create-disk-image.sh --type iso` |
| qcow2 (QEMU) | `./create-disk-image.sh --type qcow2` |
| Update host | `sudo bootc upgrade && sudo systemctl reboot` |
| Rollback | `sudo bootc rollback && sudo systemctl reboot` |
