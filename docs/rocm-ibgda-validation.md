# Two-node ROCm / Hygon DCU IBGDA validation

**Result.** On December 9, 2026, HIP kernels on two BW1101 hosts successfully read 4,096 bytes from each other's HBM over RoCEv2. Each rank verified all 1,024 32-bit words. Both ranks reported GPU NIC handling and exited with status 0. The run establishes GPU-initiated cross-node HBM reads through DUShmem IBGDA. The remote NVMe queue and SSD read path require a separate test.

## Test setup

- Two Rocky Linux 8.6 hosts, each with eight Hygon BW1101 devices (`gfx938`, 64-lane wavefronts) and ConnectX-7 adapters. The probe selected GPU 0 on each host for the successful run.
- The selected verbs port was `mlx5_2:1` on both hosts. Both ports reported active 200 Gb/s Ethernet. GID index 3 selected the IPv4-mapped RoCEv2 GID on the test network.
- The DTK container supplied HIP and DUShmem 3.2.5 with IBGDA support. Each rank used a 32 MiB symmetric heap and two 4 KiB buffers. A private shared directory held the executable, bootstrap file and run logs.
- In the tested container image, the non-root launch returned `HSA_STATUS_ERROR_OUT_OF_RESOURCES` when enumerating devices. A temporary root container with the host `/opt/hyhal` mounted read-only could enumerate the DCUs. The probe linked successfully with code object version 5, which matched the image's DUShmem device archive.

## 1. Check the RoCE path

A host-side verbs test ran first. It used one RC QP, 4,096-byte reads and 256 iterations. The client on rank 0 read from the server on rank 1. Both programs exited with status 0, establishing connectivity for this HCA, GID and route.

```sh
# On rank 1
ib_read_bw -d mlx5_2 -i 1 -x 3 -s 4096 -n 256 -p 52926 --report_gbits

# On rank 0. Set RANK1_ROCE_ADDRESS to the receiving host's RoCE address.
ib_read_bw -d mlx5_2 -i 1 -x 3 -s 4096 -n 256 -p 52926 --report_gbits "$RANK1_ROCE_ADDRESS"
```

## 2. Run the device-initiated read

1. **Build the HIP probe.** Compile for `gfx938` with relocatable GPU code and link the matching DUShmem host and device libraries. The [compile script](../examples/rocm/ibgda-probe/compile-root.sh) runs inside the DTK image.
2. **Start two ranks on separate hosts.** Rank 0 writes a DUShmem UID to a temporary file and renames it into place after the complete identifier has been written. The launcher checks that the file is readable on the receiving host before starting rank 1. Rank 1 stages a local copy. This ordering resolved a bootstrap timeout seen when both ranks started together and the receiving process had not found the shared UID.
3. **Select IBGDA and the GPU NIC handler.** Configure both ranks with the chosen HCA, GID index and bootstrap interface. The final run set the switches below. The ordinary remote transport and direct IPC were disabled for this run.
4. **Read and check a remote page.** Each rank fills its symmetric source page with a pattern derived from its rank and word index. A barrier makes both pages ready. A HIP kernel then issues `dushmem_getmem_nbi` against the peer and calls `dushmem_quiet`. After the kernel completes, each host checks every word of its local destination against the peer's expected pattern.
5. **Check the transport log and process status.** Require the GPU NIC handler message from both ranks, a full match for both destinations and zero exit status on both sides.

```sh
DUSHMEM_REMOTE_TRANSPORT=none
DUSHMEM_DISABLE_P2P=1
DUSHMEM_IB_ENABLE_IBGDA=1
DUSHMEM_IBGDA_NIC_HANDLER=gpu
```

To repeat the test with the checked-in launcher, set the node, image and fabric parameters from the [README](../README.md), then run:

```sh
bash examples/rocm/ibgda-probe/launch-proof.sh /absolute/path/to/shared-private-directory
```

The device-read probe and transport settings were exercised on the two physical hosts. The parameterized launcher in this repository was checked with Bash syntax validation and a mocked two-node run, including command quoting and failure when GPU handler evidence is missing.

## Results

The host-side control run returned exit status 0 on both the client and server. The final IBGDA-only run produced these excerpts. The headings identify which rank emitted each line.

**Rank 0**

```text
NIC handler will be GPU.
CROSS_NODE_GPU_GET rank=0 peer=1 match=1024/1024 bytes=4096 PASS
```

**Rank 1**

```text
NIC handler will be GPU.
CROSS_NODE_GPU_GET rank=1 peer=0 match=1024/1024 bytes=4096 PASS
```

**Launcher**

```text
RANK_STATUS none 0 0
RESULT VERIFIED_ONLY_GDA
```

## Why the SSD path was not tested

The test scope was GPU-initiated communication between the two compute hosts. The active RoCE ports and the successful 4 KiB HBM reads validated that link. Extending the test to a real SSD requires both a storage target and a DCU initiator that can drive it.

- **A dedicated NVMe target.** Neither host was running `mflashkv_target`, and no controller had been designated and authorized for takeover. The upstream Linux target requires exclusive access to the selected NVMe controller. Unbinding the native driver interrupts Linux access to all namespaces on that controller, even for a read-only test. A previously deployed test target or a designated offline test controller would provide the endpoint for the next validation. [MFlashKV target setup](../target/README.md)
- **A DCU initiator for the exported regions.** The probe reads a peer's DUShmem symmetric allocation. MFlashKV connects to a storage target that exports the submission queue (SQ), completion queue (CQ), staging memory and NVMe doorbell registers. A DCU initiator must import the target's memory regions and access credentials, issue ordered device-side transfers against them, and check both NVMe and transport completion. The upstream CUDA and Ascend implementations provide examples of this contract. [IoLink API](../API_IOLINK.md) · [Transport design](../DESIGN.md)

### First real-SSD validation

1. **Submit one 4 KiB read.** Write the NVMe submission queue entry (SQE) to the exported SQ. Establish visibility of the SQE to the SSD controller before writing the **SQ-tail doorbell**. The controller then fetches the command and reads the selected SSD block.
2. **Check controller completion.** The controller writes the page into storage-side staging and publishes a CQ entry. Match the command ID, phase and status to the request.
3. **Verify the destination page.** Transfer the staging page to the reserved DCU HBM slot. Wait for transport completion and establish visibility to the consuming HIP kernel before checking all 4 KiB against the known block contents.

The current results establish device-initiated, bidirectional HBM transfer. SSD completion latency and end-to-end MFlashKV performance require measurements after the real-SSD path passes.
