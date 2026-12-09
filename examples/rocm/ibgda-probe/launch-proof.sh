#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# != 1 || "$1" != /* ]]; then
    printf 'Usage: bash %s <absolute-shared-work-directory>\n' "$0" >&2
    exit 2
fi

: "${MFLASH_IBGDA_HOST0:?Set the SSH destination for rank 0}"
: "${MFLASH_IBGDA_HOST1:?Set the SSH destination for rank 1}"
: "${MFLASH_IBGDA_IMAGE:?Set the local DTK image present on both hosts}"
: "${MFLASH_IBGDA_BOOTSTRAP_IFNAME:?Set the RoCE network interface name}"
: "${MFLASH_IBGDA_BOOTSTRAP_ADDRESS:?Set the rank-0 RoCE address and bootstrap port}"
: "${MFLASH_IBGDA_HCA:?Set the verbs device and port}"
: "${MFLASH_IBGDA_GID_INDEX:?Set the RoCEv2 GID index}"

script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
work=$(mktemp -d "$1/mflashkv-ibgda.XXXXXXXX")
printf 'Logs: %s\n' "$work"
cp -- "$script_dir"/{probe-root.cpp,compile-root.sh,rank-proof.sh} "$work/"
trap 'rm -f -- "$work/peer.uid" "$work/peer.uid.new"' EXIT

ssh_command=(ssh -T -o StrictHostKeyChecking=yes -o ConnectTimeout=9 -o LogLevel=ERROR)
if [[ -n "${SSHPASS:-}" ]]; then
    export SSHPASS
    ssh_command=(sshpass -e "${ssh_command[@]}")
else
    ssh_command+=(-o BatchMode=yes)
fi

run_on() {
    local host=$1 command
    shift
    # OpenSSH sends a command string, so quote each local argument for the remote shell.
    printf -v command '%q ' "$@"
    "${ssh_command[@]}" -- "$host" "$command"
}

if ! run_on "$MFLASH_IBGDA_HOST0" bash "$work/compile-root.sh" "$work" \
    "$MFLASH_IBGDA_IMAGE" "${MFLASH_IBGDA_CODE_OBJECT_VERSION:-5}" >"$work/compile.log" 2>&1; then
    tail -24 "$work/compile.log" >&2
    exit 1
fi

rank_args=("$MFLASH_IBGDA_IMAGE" "$MFLASH_IBGDA_BOOTSTRAP_IFNAME" \
    "$MFLASH_IBGDA_BOOTSTRAP_ADDRESS" "$MFLASH_IBGDA_HCA" "$MFLASH_IBGDA_GID_INDEX")
run_on "$MFLASH_IBGDA_HOST0" bash "$work/rank-proof.sh" "$work" 0 "${rank_args[@]}" \
    >"$work/rank0.log" 2>&1 &
rank0=$!

# Look for publication on rank 0 before testing visibility from rank 1.
if ! run_on "$MFLASH_IBGDA_HOST0" bash -c '
    for ((i = 0; i < 30; ++i)); do
        [[ ! -s "$1" ]] || exit 0
        sleep 0.3
    done
    exit 1
' bash "$work/peer.uid" || ! run_on "$MFLASH_IBGDA_HOST1" test -r "$work/peer.uid"; then
    wait "$rank0" || true
    tail -16 "$work/rank0.log" >&2
    printf 'UID bootstrap file was not available on both hosts.\n' >&2
    exit 1
fi

run_on "$MFLASH_IBGDA_HOST1" bash "$work/rank-proof.sh" "$work" 1 "${rank_args[@]}" \
    >"$work/rank1.log" 2>&1 &
rank1=$!

rc0=0
rc1=0
wait "$rank0" || rc0=$?
wait "$rank1" || rc1=$?
printf 'RANK_STATUS none %s %s\n' "$rc0" "$rc1"
for log in "$work/rank0.log" "$work/rank1.log"; do
    grep -Ei '^RANK |^RANK_|^CROSS_NODE_GPU_GET|NIC handler|error|failed|timeout' "$log" |
        grep -Evi 'rkey|lkey|secret|unique.*id' | tail -24 || true
done
if [[ "$rc0" == 0 && "$rc1" == 0 ]] &&
    grep -q 'NIC handler will be GPU' "$work/rank0.log" &&
    grep -q 'NIC handler will be GPU' "$work/rank1.log"; then
    printf 'RESULT VERIFIED_ONLY_GDA\n'
else
    printf 'RESULT DEVICE_TEST_FAILED\n' >&2
    exit 1
fi
