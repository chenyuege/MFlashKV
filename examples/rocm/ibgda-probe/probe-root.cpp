#include <hip/hip_runtime.h>
#include <dushmem.h>
#include <dushmemx.h>
#include <array>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <thread>
#include <sys/fsuid.h>
#include <unistd.h>

constexpr size_t bytes = 4096, words = bytes / sizeof(unsigned);
unsigned pattern(int rank, size_t i) {
    return 0xa5b40000u ^ (0x9e3779b9u * (i + 1)) ^ (0x10203040u * (rank + 1));
}
void check(hipError_t rc, const char* name) {
    if (rc != hipSuccess) {
        std::fprintf(stderr, "%s: %s\n", name, hipGetErrorString(rc));
        std::exit(3);
    }
}
__global__ void gpu_read(unsigned* target, const unsigned* source, int peer) {
    // The symmetric source address is interpreted on the remote PE.
    dushmem_getmem_nbi(target, source, bytes, peer);
    dushmem_quiet();
    return;
}
int main(int argc, char** argv) {
    if (argc != 3 || (std::string(argv[1]) != "0" && std::string(argv[1]) != "1")) {
        std::fprintf(stderr, "usage: %s <0|1> <bootstrap-file>\n", argv[0]);
        return 2;
    }
    const int rank = argv[1][0] - '0', peer = 1 - rank;
    const std::string filename = argv[2];
    check(hipSetDevice(0), "hipSetDevice");
    hipDeviceProp_t prop{};
    check(hipGetDeviceProperties(&prop, 0), "hipGetDeviceProperties");
    std::printf("RANK_START %d device=%s arch=%s\n", rank, prop.name, prop.gcnArchName);
    std::fflush(stdout);
    dushmemx_uniqueid_t id{};
    const char* fsuid_arg = std::getenv("PROBE_FILES_UID");
    const uid_t fsuid = fsuid_arg ? uid_t(std::stoul(fsuid_arg)) : geteuid();
    if (rank == 0) {
        if (dushmemx_get_uniqueid(&id)) return 4;
        // Use the launch user for shared-file access while keeping the runtime identity.
        const uid_t previous_fsuid = setfsuid(fsuid);
        // Publish only after the entire identifier has been written.
        std::string pending = filename + ".new";
        auto* f = std::fopen(pending.c_str(), "wb");
        if (!f) return 5;
        const bool written = std::fwrite(&id, sizeof(id), 1, f) == 1;
        const int closed = std::fclose(f);
        if (!written || closed || std::rename(pending.c_str(), filename.c_str())) return 5;
        setfsuid(previous_fsuid);
    } else {
        const uid_t previous_fsuid = setfsuid(fsuid);
        bool read = false;
        for (int i = 0; i < 160 && !read; ++i) {
            if (auto* f = std::fopen(filename.c_str(), "rb")) {
                read = std::fread(&id, sizeof(id), 1, f) == 1;
                std::fclose(f);
            }
            if (!read) std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
        setfsuid(previous_fsuid);
        if (!read) { std::fprintf(stderr, "bootstrap file timeout\n"); return 5; }
    }
    dushmemx_init_attr_t attr{};
    if (dushmemx_set_attr_uniqueid_args(rank, 2, &id, &attr)) return 6;
    if (dushmemx_init_attr(DUSHMEMX_INIT_WITH_UNIQUEID, &attr)) return 7;
    std::printf("RANK_INITIALIZED %d\n", rank);
    std::fflush(stdout);
    auto* source = static_cast<unsigned*>(dushmem_malloc(bytes));
    auto* target = static_cast<unsigned*>(dushmem_malloc(bytes));
    if (!source || !target) return 8;
    if (dushmem_ptr(source, peer)) {
        std::fprintf(stderr, "expected no remote IPC pointer\n"); return 9;
    }
    std::array<unsigned, words> buffer{};
    for (size_t i = 0; i < words; ++i) buffer[i] = pattern(rank, i);
    check(hipMemcpy(source, buffer.data(), bytes, hipMemcpyHostToDevice), "fill source");
    check(hipMemset(target, 0, bytes), "clear destination");
    check(hipDeviceSynchronize(), "initial sync");
    // Both source pages must be initialized before either PE starts its get.
    dushmem_barrier_all();
    gpu_read<<<1, 1>>>(target, source, peer);
    check(hipGetLastError(), "launch GPU get");
    check(hipDeviceSynchronize(), "wait");
    check(hipMemcpy(buffer.data(), target, bytes, hipMemcpyDeviceToHost), "read results");
    size_t correct = 0;
    for (size_t i = 0; i < words; ++i) correct += buffer[i] == pattern(peer, i);
    std::printf("CROSS_NODE_GPU_GET rank=%d peer=%d match=%zu/%zu bytes=%zu %s\n",
                rank, peer, correct, words, bytes, correct == words ? "PASS" : "FAIL");
    std::fflush(stdout);
    dushmem_barrier_all();
    dushmem_free(target);
    dushmem_free(source);
    dushmem_finalize();
    return correct == words ? 0 : 10;
}
