# Memory tuning and B390 results

The main GGUF supplies the compute weights. The separate n-gram GGUF supplies rows read on demand. The runtime also allocates a KV cache and working buffers. On an integrated GPU, all of these allocations share physical RAM with Windows and your other apps. Windows can also cache pages from the GGUF files.

## Profiles

- **GPU first.** Plain `-Enable` uses 64K, Q8 K/V, flash attention, a 128-token microbatch, a single slot, and MTP off. It sends routed expert weights to Vulkan and keeps the n-gram table mapped for lazy reads. The token embedding and host-side runtime work still use system memory.
- **Lower RAM.** `-Enable -LowMemory -MoeCacheMiB 256 -MicroBatchSize 16` maps all routed experts on the CPU side with a 256 MiB Vulkan expert cache. Windows can evict the file-backed expert pages and re-read them from disk. Long prompts may touch many pages. This profile generally runs slower than GPU-first placement.
- **Smaller KV cache.** `-Enable -CacheType q4_0` reduces K/V precision and keeps the same model weights. Check retrieval quality on your workload.
- **Longer context.** `-Enable -ContextSize 131072` requests a single 128K slot. The context budget includes the prompt, chat formatting, tool schemas, and generated tokens.
- **Speculative decoding.** Try `-Enable -MtpTokens 3` after establishing a baseline. It adds draft allocations and its speed benefit varies with the workload.

## Reference measurements

These were observed on one Windows laptop with 32 GB RAM, an Intel Arc B390, llama.cpp Vulkan b13846, IQ3_XXS, and the Q8_0 n-gram table.

| Configuration | Observation |
| --- | --- |
| GPU-first 64K Q8 | About 331–351 prompt tokens/s on 14K–17K-token requests and 25–33 generated tokens/s across several requests. System RAM reached its limit during testing. |
| GPU-first 128K Q8 | Started and completed a short request. One run used 29.82 GiB of physical RAM after that request. Full 128K ingestion was untested. |
| Mapped experts, 64K Q8, 256 MiB expert cache, 16-token microbatches | 6.14 GiB minimum available sampled every two seconds on a 2,436-token prompt. Available RAM later fell below 2 GiB during a substantially longer workload. |

At 64K Q8, the attention KV and index buffers totaled about 850 MiB. File size, allocated GPU buffers, Windows physical RAM in use, and committed virtual memory describe different things. For a useful comparison, sample **Available** in Task Manager before startup, at readiness, and during a representative long prompt. Available RAM includes reclaimable standby cache. Record prompt ingestion and generation separately. The optional `-MinAvailableGiB 6` checks the reserve once at readiness.

## Troubleshooting

- **Connection refused or a server that won't stop.** Run `-Status` and `-Logs`. Closing the launch terminal can leave the background server running. Use `-Disable` from any terminal with the same script and, if specified at startup, the same `-ConfigPath`. The launcher can recover its own verified PID if the primary state file goes missing. If port 8080 belongs to an unrecognized process, it reports the conflict and leaves that process alone. `-Enable -Watch` records exit time and code while the watcher is open. The launcher has a startup timeout and no shutdown timer once ready.
- **Memory pressure.** Try 32K, Q4 KV, or the mapped-expert profile separately and compare available RAM during prompt ingestion.
- **Vulkan or model compatibility.** Run `-Check`, check the GPU driver, or try the documented runtime tag. `-PrintCommand` shows launch flags. Without `--ple`, compatible runtimes can use a second-shard hard link if both files are on the same NTFS volume.
- **Logs.** The default state directory is `.qwen-qwen.config/`. It holds lifecycle events, stdout, stderr, and process state. stdout and stderr are replaced on a new launch.

See the [model card](https://huggingface.co/ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF), [llama-server documentation](https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md), and [upstream expert-cache notes](https://github.com/ggml-org/llama.cpp/blob/master/docs/moe-cache.md).
