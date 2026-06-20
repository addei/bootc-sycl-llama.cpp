# syntax=docker/dockerfile:1
#
# bootc image: Intel GPU (xe driver) + SYCL llama.cpp
# Built for and validated on the Intel Arc Pro B70 (Battlemage / Xe2); the stack
# is generic to xe-class Intel GPUs (Arc / Xe / Xe2).
# See bootc-plan.md for the design rationale and README.md for usage.
#
# Multi-stage:
#   1) builder — full oneAPI DPC++ + MKL, compiles llama.cpp with GGML_SYCL=ON
#   2) final   — fedora-bootc + oneAPI *runtime* + GPU userspace + the binaries
#
# Build:  podman build -t localhost/bootc-sycl-llama.cpp:latest .
# Deploy: bootc switch <registry>/bootc-sycl-llama.cpp:latest

ARG FEDORA_VERSION=44
ARG LLAMA_CPP_REF=master

# ---------------------------------------------------------------------------
# Stage 1: builder
# ---------------------------------------------------------------------------
FROM registry.fedoraproject.org/fedora:${FEDORA_VERSION} AS builder

ARG LLAMA_CPP_REF

# Intel oneAPI package repository (DPC++ compiler + MKL live here).
RUN tee /etc/yum.repos.d/oneAPI.repo >/dev/null <<'EOF'
[oneAPI]
name=Intel oneAPI repository
baseurl=https://yum.repos.intel.com/oneapi
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://yum.repos.intel.com/intel-gpg-keys/GPG-PUB-KEY-INTEL-SW-PRODUCTS.PUB
EOF

# Build toolchain + oneAPI DPC++/MKL + Level Zero (GPU driver is REQUIRED so the
# SYCL build links against the real device runtime).
#  - libcurl-devel: enables LLAMA_CURL so `-hf user/repo` model pulls work
#  - openssl-devel: enables HTTPS in llama-server (optional; clears cmake warning)
RUN dnf install -y --setopt=install_weak_deps=False \
        git cmake ninja-build gcc-c++ make \
        intel-oneapi-compiler-dpcpp-cpp \
        intel-oneapi-mkl-devel \
        intel-level-zero \
        intel-opencl \
        libcurl-devel openssl-devel \
    && dnf clean all

# Clone and build llama.cpp with the SYCL backend.
#  - icx/icpx are the oneAPI compilers (sourced from setvars.sh)
#  - -O3 -DNDEBUG strips asserts → ~2x prefill (FINDINGS.md from the B70 repo)
#  - GGML_NATIVE=OFF: do NOT use -march=native. The image is built on one host but
#    runs on the VM, whose vCPU exposes a narrower ISA. Native bakes the build host's
#    instructions (AVX-512 etc.) into the CPU backend, which registers itself first at
#    startup → SIGILL (status=4/ILL) in ggml_cpu_init before any GPU work. AVX2+FMA is
#    a safe baseline for modern x86-64 VMs (raise/lower if the vCPU differs).
WORKDIR /opt
RUN git clone https://github.com/ggml-org/llama.cpp.git \
    && cd llama.cpp \
    && git checkout "${LLAMA_CPP_REF}"

RUN cd /opt/llama.cpp \
    && bash -c 'source /opt/intel/oneapi/setvars.sh \
        && cmake -B build-sycl -G Ninja \
            -DGGML_SYCL=ON \
            -DGGML_SYCL_TARGET=INTEL \
            -DGGML_NATIVE=OFF \
            -DGGML_AVX2=ON \
            -DGGML_FMA=ON \
            -DCMAKE_C_COMPILER=icx \
            -DCMAKE_CXX_COMPILER=icpx \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_CXX_FLAGS_RELEASE="-O3 -DNDEBUG" \
        && cmake --build build-sycl --config Release -j"$(nproc)"' \
    # Fail the build early if SYCL didn't actually get enabled.
    && grep -q '^GGML_SYCL:BOOL=ON' /opt/llama.cpp/build-sycl/CMakeCache.txt \
    && test -f /opt/llama.cpp/build-sycl/bin/libggml-sycl.so

# Collect the oneAPI redistributable runtime libraries the binaries link against
# (MKL, DPC++ runtime, TBB, OpenMP) into one directory we copy into the final image.
RUN mkdir -p /opt/oneapi-redist \
    && bash -c 'source /opt/intel/oneapi/setvars.sh \
        && for d in \
            /opt/intel/oneapi/compiler/latest/lib \
            /opt/intel/oneapi/mkl/latest/lib \
            /opt/intel/oneapi/tbb/latest/lib ; do \
              [ -d "$d" ] && cp -aL "$d"/*.so* /opt/oneapi-redist/ 2>/dev/null || true ; \
          done' \
    # UMF (Unified Memory Framework) is a separate oneAPI component that the SYCL
    # Unified Runtime adapters dlopen at runtime (libumf.so.1). It lives in its
    # own component dir (/opt/intel/oneapi/umf/<ver>/lib), NOT in the compiler/
    # mkl/tbb dirs above, is not shipped by any runtime RPM, and the runtime RPMs
    # don't pull it — so locate and bundle it explicitly. Without libumf.so.1
    # every UR adapter fails to load ("cannot open shared object file") and SYCL
    # finds no device, even though clinfo/OpenCL still work.
    && find /opt/intel/oneapi -name 'libumf.so*' -exec cp -aL {} /opt/oneapi-redist/ \; \
    && test -e /opt/oneapi-redist/libumf.so.1 \
    && ls -1 /opt/oneapi-redist | head

# ---------------------------------------------------------------------------
# Stage 2: final (bootc-bootable)
# ---------------------------------------------------------------------------
FROM quay.io/fedora/fedora-bootc:${FEDORA_VERSION} AS final

LABEL containers.bootc=1 \
      org.opencontainers.image.title="bootc-sycl-llama.cpp" \
      org.opencontainers.image.description="Fedora bootc image: Intel GPU (xe) SYCL + llama.cpp — validated on Arc Pro B70 (Xe2)"

# Intel oneAPI repo (for the runtime RPMs) + GPU userspace stack.
RUN tee /etc/yum.repos.d/oneAPI.repo >/dev/null <<'EOF'
[oneAPI]
name=Intel oneAPI repository
baseurl=https://yum.repos.intel.com/oneapi
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://yum.repos.intel.com/intel-gpg-keys/GPG-PUB-KEY-INTEL-SW-PRODUCTS.PUB
EOF

# Runtime-only stack:
#  - GPU userspace: Level Zero driver (REQUIRED for SYCL GPU), OpenCL NEO, IGC, gmmlib
#  - oneAPI runtimes: DPC++/MKL/TBB redistributables (also copied from builder below)
#  - diagnostics: clinfo, gputop (intel_gpu_top does NOT support xe)
# Kernel + xe driver + systemd come from the fedora-bootc base.
RUN dnf install -y --setopt=install_weak_deps=False \
        intel-level-zero \
        intel-opencl \
        intel-igc \
        intel-gmmlib \
        oneapi-level-zero \
        intel-oneapi-runtime-dpcpp-cpp \
        intel-oneapi-runtime-mkl \
        intel-oneapi-runtime-tbb \
        libcurl \
        clinfo intel-gpu-tools \
    && dnf clean all \
    && rm -f /etc/yum.repos.d/oneAPI.repo

# llama.cpp binaries + bundled SYCL lib, and the oneAPI redistributable libs.
COPY --from=builder /opt/llama.cpp/build-sycl/bin /opt/llama.cpp/build-sycl/bin
COPY --from=builder /opt/oneapi-redist /opt/llama.cpp/lib

# Make the loader find the oneAPI + llama.cpp libs without sourcing setvars.sh.
RUN tee /etc/ld.so.conf.d/llama-oneapi.conf >/dev/null <<'EOF'
/opt/llama.cpp/lib
/opt/llama.cpp/build-sycl/bin
EOF
RUN ldconfig

# Convenience: put the binaries on PATH and select the GPU by default.
RUN tee /etc/profile.d/llama.sh >/dev/null <<'EOF'
export PATH="/opt/llama.cpp/build-sycl/bin:$PATH"
export ONEAPI_DEVICE_SELECTOR="level_zero:gpu"
EOF

# Persistent model + config locations. In bootc, /var is machine-local state
# and must be provisioned at boot via tmpfiles.d, not baked with mkdir.
COPY tmpfiles.d/llama.conf /usr/lib/tmpfiles.d/llama.conf

# Guarantee the GPU access groups exist in the image. Installer user creation
# (e.g. config.toml `groups = ["render", "video"]`) fails if these are missing,
# and they are what grants /dev/dri access for SYCL. Declared via sysusers.d
# (the Fedora-preferred, idempotent mechanism) rather than imperative groupadd.
COPY sysusers.d/llama-gpu.conf /usr/lib/sysusers.d/llama-gpu.conf
RUN systemd-sysusers /usr/lib/sysusers.d/llama-gpu.conf

# Passwordless sudo for wheel. The base image does not configure this, so a
# key-only user (no password set via config.toml) otherwise cannot use sudo.
COPY --chmod=0440 sudoers.d/wheel-passwordless-sudo /etc/sudoers.d/wheel-passwordless-sudo

# llama-server systemd unit (disabled by default; enable once a model is staged).
COPY systemd/llama-server.service /usr/lib/systemd/system/llama-server.service
COPY systemd/llama-server.env     /usr/lib/llama/llama-server.env

# First-boot oneshot: add the install-created login user(s) to render/video so
# they can use the GPU from a shell. (config.toml can't set these groups — they
# don't exist in the Anaconda installer env.) Enabled so it runs on first boot.
COPY --chmod=0755 libexec/llama-gpu-groups-setup /usr/libexec/llama-gpu-groups-setup
COPY systemd/llama-gpu-groups.service /usr/lib/systemd/system/llama-gpu-groups.service
RUN systemctl enable llama-gpu-groups.service

# Ship a default env file in /etc only if absent (bootc-friendly).
RUN mkdir -p /etc/llama \
    && [ -f /etc/llama/llama-server.env ] || cp /usr/lib/llama/llama-server.env /etc/llama/llama-server.env

# Clean build-time leftovers so the image is lint-clean: bootc expects empty
# runtime dirs (/run, /tmp) and no stray dnf caches/logs/state in /var.
# Note: only /run/dnf is removed here; /run/secrets and /run/systemd/* are live
# podman build mounts (not part of the image) and cannot be removed.
RUN rm -rf /var/cache/* /var/log/* /var/tmp/* /var/lib/dnf/* /tmp/* /run/dnf

# bootc requires the container to be a valid OS root; lint it.
RUN bootc container lint
