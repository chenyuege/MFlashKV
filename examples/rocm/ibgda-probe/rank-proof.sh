#!/usr/bin/env bash
set -euo pipefail

work=$1
rank=$2
image=$3
bootstrap_ifname=$4
bootstrap_address=$5
hca=$6
gid_index=$7

scratch=$(mktemp -d /tmp/mflashkv-ibgda.XXXXXXXX)
cleanup() {
    rm -f -- "$scratch/probe" "$scratch/peer.uid"
    rmdir -- "$scratch"
}
trap cleanup EXIT

install -m 700 "$work/probe-root" "$scratch/probe"
# Restrict the test to one low-utilization GPU with room for the runtime.
gpu_list=$(timeout 5 /opt/hyhal/bin/hy-smi 2>/dev/null | awk '
    $1 ~ /^[0-9]+$/ && $6 ~ /%$/ && $7 ~ /%$/ {
        sub(/%$/, "", $6)
        sub(/%$/, "", $7)
        print $1, $6, $7
    }
' | sort -k3,3n -k2,2n)
read -r gpu vram busy <<< "$gpu_list"
if [[ -z "$gpu" || -z "$vram" || -z "$busy" ]] ||
    ! awk -v vram="$vram" -v busy="$busy" 'BEGIN {exit !(vram < 95 && busy < 15)}'; then
    printf 'RANK_SKIP %s no low-utilization device with HBM headroom\n' "$rank" >&2
    exit 28
fi
printf 'RANK %s GPU%s vram=%s%% compute=%s%%\n' "$rank" "$gpu" "$vram" "$busy"

uid_file=/work/peer.uid
if [[ "$rank" == 1 ]]; then
    # The launcher has already verified the file from this host.
    install -m 600 "$work/peer.uid" "$scratch/peer.uid"
    uid_file=/runtimeprobe/peer.uid
fi

docker run --pull=never --rm --network host --user 0:0 \
    --security-opt seccomp=unconfined --security-opt label=disable \
    --device=/dev/kfd --device=/dev/dri --device=/dev/infiniband --ulimit memlock=-1:-1 \
    --shm-size=64m -e HOME=/tmp -e "HIP_VISIBLE_DEVICES=$gpu" -e "PROBE_FILES_UID=$(id -u)" \
    -e "DUSHMEM_BOOTSTRAP_UID_SOCK_IFNAME=$bootstrap_ifname" \
    -e "DUSHMEM_BOOTSTRAP_UID_SESSION_ID=$bootstrap_address" \
    -e "DUSHMEM_HCA_LIST=$hca" -e "DUSHMEM_IB_GID_INDEX=$gid_index" \
    -v "$work:/work" -v "$scratch:/runtimeprobe:ro" -v /opt/hyhal:/opt/hyhal:ro \
    --entrypoint /bin/bash "$image" -c '
    source /opt/dtk/env.sh > /dev/null
    export LD_LIBRARY_PATH="/opt/hyhal/lib:/opt/dtk/dushmem/lib:/opt/mpi/lib:/opt/ucx/lib:${LD_LIBRARY_PATH:-}"
    # Remove the ordinary remote transport and IPC as fallback paths.
    export DUSHMEM_REMOTE_TRANSPORT=none DUSHMEM_DISABLE_P2P=1 DUSHMEM_SYMMETRIC_SIZE=32M
    export DUSHMEM_IB_ENABLE_IBGDA=1 DUSHMEM_IBGDA_NIC_HANDLER=gpu
    export DUSHMEM_ENABLE_NIC_PE_MAPPING=1 DUSHMEM_IBGDA_NUM_DCI=1 DUSHMEM_IBGDA_NUM_RC_PER_PE=1
    export DUSHMEM_DEBUG=INFO DUSHMEM_DEBUG_SUBSYS=TRANSPORT,INIT
    umask 077
    exec timeout -k 3 45 /runtimeprobe/probe "$1" "$2"
' mflashkv-rank "$rank" "$uid_file"
