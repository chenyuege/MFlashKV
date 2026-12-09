#!/usr/bin/env bash
set -euo pipefail

work=$1
image=$2
code_object_version=$3

# Device libraries and the probe must agree on the code object version.
docker run --pull=never --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$work:/work" --entrypoint /bin/bash "$image" -c '
    source /opt/dtk/env.sh > /dev/null
    export LD_LIBRARY_PATH="/opt/dtk/dushmem/lib:/opt/mpi/lib:/opt/ucx/lib:${LD_LIBRARY_PATH:-}"
    exec /opt/dtk/bin/hipcc -O2 -std=c++17 -Wno-return-type \
        -DHIP_ENABLE_WARP_SYNC_BUILTINS=1 -fgpu-rdc -mcode-object-version="$1" \
        --offload-arch=gfx938 -I/opt/dtk/dushmem/include /work/probe-root.cpp \
        -L/opt/dtk/dushmem/lib -ldushmem_host -ldushmem_device -o /work/probe-root
' mflashkv-compile "$code_object_version"
