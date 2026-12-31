# QwenFit

**Run Qwen4-35B-A3B on Windows with less RAM than the model files would normally require.** QwenFit packages the llama.cpp settings and PowerShell commands that made the model usable on a 32 GB Intel Arc B390 laptop.

The default download is **37.3 GB (34.7 GiB)**. It includes an IQ3_XXS main GGUF and a separate Q8_0 n-gram embedding table. llama.cpp puts the compute weights on the Vulkan GPU and reads the n-gram rows it needs from a file mapping on the SSD. The whole embedding table can stay off the active working set. On an integrated GPU, the weights, KV cache, and Windows still share physical RAM.

## Quick start

Use Windows x64, Windows PowerShell 5.1 or PowerShell 7, `curl.exe`, a Vulkan-capable GPU with current drivers, and an SSD with at least 40 GB free for the default install. The 32 GB B390 laptop is a reference machine. Memory fit and throughput depend on the hardware, drivers, and other apps.

Clone the project and run the installer from its directory:

```powershell
git clone https://github.com/HighPhilosopher/QwenFit.git
Set-Location QwenFit
.\Install-QwenFit.ps1
.\QwenFit.ps1 -Check
.\QwenFit.ps1 -Enable
```

The installer downloads the Windows x64 Vulkan build and the two GGUFs, checks their SHA-256 hashes against publisher metadata, and records the release and model revision. Repeat the install command to resume interrupted downloads. For the larger BF16 embedding table, use `-Embedding BF16` and allow about 57 GB for the model files.

The default is **65,536 tokens, Q8 K/V, one slot, Vulkan compute weights, and lazy SSD reads for the n-gram table**. Enable waits for the model to load and leaves the server running in the background.

```powershell
.\QwenFit.ps1 -Status
.\QwenFit.ps1 -Logs
.\QwenFit.ps1 -Disable
```

If Windows PowerShell blocks local scripts, start a session with `powershell.exe -NoProfile -ExecutionPolicy Bypass` where your organization's policy permits it. This applies to that session only.

## Connect a client

| Setting | Value |
| --- | --- |
| OpenAI-compatible base URL | `http://localhost:8080/v1` |
| Model | `qwen4-local` |
| API key | None required by the server |

The API listens on loopback. Use the URL and model in your client, or test with PowerShell:

```powershell
$body = @{
    model = 'qwen4-local'
    messages = @(@{ role = 'user'; content = 'Reply with a brief greeting.' })
    max_tokens = 64
} | ConvertTo-Json -Depth 5
Invoke-RestMethod http://localhost:8080/v1/chat/completions `
    -Method Post -ContentType 'application/json' -Body $body
```

## Tune for your machine

| Goal | Launch command |
| --- | --- |
| Standard GPU-first launch | `.\QwenFit.ps1 -Enable` |
| Reduce KV memory | `.\QwenFit.ps1 -Enable -CacheType q4_0` |
| Start with a smaller context | `.\QwenFit.ps1 -Enable -ContextSize 32768` |
| Map routed experts and use a smaller GPU cache | `.\QwenFit.ps1 -Enable -LowMemory` |
| Capture an unexplained exit | `.\QwenFit.ps1 -Enable -Watch` |

Disable the running instance before switching settings. Launch overrides apply to that run. [qwen.config.json](qwen.config.json) holds persistent settings and supports paths relative to the config file. See [Memory tuning and B390 results](docs/memory-tuning.md) for measurements, tradeoffs, and troubleshooting.

## Reproduce the tested install

The installer selects the newest visible release with a Windows x64 Vulkan ZIP and resolves the current model revision. To reproduce the reference setup:

```powershell
.\Install-QwenFit.ps1 -ReleaseTag b13846 -ModelRevision 5b8788d17dd22efd7ba0b78c05ac2d02ce35a121
```

Use `-RuntimeOnly` or `-ModelsOnly` to install one component. Download records are under `runtime/<release>/download.json` and `models/download.json`. To reuse compatible local files, set `ServerPath`, `ModelPath`, and `EmbeddingPath` and run `-Check`.

## Contributing

Run the offline launcher suite before submitting changes. It uses a fake HTTP server and checks startup, process ownership, shutdown, and exit logging.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Launcher.ps1
```

When reporting a problem or benchmark, include your GPU, RAM, driver, llama.cpp release, model revision, launch options, and relevant log excerpts. Remove local paths, prompts, and credentials from excerpts before sharing.

## License

The QwenFit scripts and documentation are released under the [MIT License](LICENSE). The installer fetches [llama.cpp](https://github.com/ggml-org/llama.cpp) under its [upstream MIT license](https://github.com/ggml-org/llama.cpp/blob/master/LICENSE) and [ISTA-DASLab's Qwen4 GGUFs](https://huggingface.co/ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF) under Apache 2.0. Runtime binaries and model weights are downloaded separately.
