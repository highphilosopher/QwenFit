#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Q8_0','BF16')][string]$Embedding = 'Q8_0',
    [string]$ReleaseTag = 'latest',
    [string]$ModelRevision = 'main',
    [switch]$RuntimeOnly,
    [switch]$ModelsOnly,
    [string]$ConfigPath
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $ConfigPath) { $ConfigPath = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'qwen.config.json' }
if ($RuntimeOnly -and $ModelsOnly) { throw 'Choose RuntimeOnly or ModelsOnly, not both.' }
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path
$base = Split-Path $ConfigPath
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$headers = @{ 'User-Agent' = 'QwenFit-Installer'; Accept = 'application/json' }
function Download([string]$url, [string]$target, [string]$sha256, [long]$size) {
    New-Item -ItemType Directory -Path (Split-Path $target) -Force | Out-Null
    if (Test-Path -LiteralPath $target) {
        Write-Output "Checking existing file: $target"
        if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -eq $sha256) { return }
        throw "Existing file has a different hash: $target. Move it aside and rerun."
    }
    $partial = $target + '.partial'
    if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) { throw 'curl.exe is required (included in current Windows versions).' }
    Write-Output "Downloading $([Math]::Round($size / 1GB, 2)) GiB to $target (resumable)"
    & curl.exe --fail --location --retry 5 --retry-delay 3 --continue-at - --output $partial $url
    if ($LASTEXITCODE -ne 0) { throw "Download interrupted. Rerun the same command to resume: $partial" }
    if ((Get-Item -LiteralPath $partial).Length -ne $size -or
        (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash -ne $sha256) {
        throw "Download size/hash mismatch: $partial. Move it aside before retrying."
    }
    Move-Item -LiteralPath $partial -Destination $target
}
if (-not $ModelsOnly) {
    $releaseUrl = 'https://api.github.com/repos/ggml-org/llama.cpp/releases/'
    if ($ReleaseTag -eq 'latest') {
        $release = (Invoke-RestMethod -Uri ($releaseUrl.TrimEnd('/') + '?per_page=20') -Headers $headers) |
            Where-Object { -not $_.draft -and ($_.assets.name -match '^llama-.*-bin-win-vulkan-x64\.zip$') } |
            Select-Object -First 1
        if (-not $release) { throw 'No Windows x64 Vulkan asset in the 20 newest releases.' }
    } else {
        $release = Invoke-RestMethod -Uri ($releaseUrl + 'tags/' + [Uri]::EscapeDataString($ReleaseTag)) -Headers $headers
    }
    $assets = @($release.assets | Where-Object { $_.name -match '^llama-.*-bin-win-vulkan-x64\.zip$' })
    if ($assets.Count -ne 1) { throw 'Could not identify exactly one Windows x64 Vulkan release asset.' }
    $asset = $assets[0]
    if (-not $asset.digest -or $asset.digest -notmatch '^sha256:[0-9a-fA-F]{64}$') {
        throw 'Release asset has no SHA-256 digest. Download and verify the runtime manually.'
    }
    $runtimeRoot = Join-Path $base 'runtime'
    $archive = Join-Path $runtimeRoot $asset.name
    Download $asset.browser_download_url $archive ($asset.digest.Substring(7)) $asset.size
    $destination = Join-Path $runtimeRoot $release.tag_name
    # Extract only into this release's directory. Keep earlier runtimes for rollback.
    if (-not (Test-Path -LiteralPath $destination)) { Expand-Archive -LiteralPath $archive -DestinationPath $destination }
    $servers = @(Get-ChildItem -LiteralPath $destination -Filter llama-server.exe -Recurse)
    if ($servers.Count -ne 1) { throw "Expected one llama-server.exe in $destination." }
    $config.ServerPath = $servers[0].FullName.Substring($base.TrimEnd('\', '/').Length + 1).Replace('\', '/')
    [pscustomobject]@{ Release = $release.tag_name; Url = $asset.browser_download_url; SHA256 = $asset.digest } |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $destination 'download.json') -Encoding UTF8
    # Persist each completed stage so an interrupted model download can be resumed.
    $config | ConvertTo-Json | Set-Content -LiteralPath $ConfigPath -Encoding UTF8
}
if (-not $RuntimeOnly) {
    $repo = 'ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF'
    $metadata = Invoke-RestMethod -Uri "https://huggingface.co/api/models/$repo/revision/$([Uri]::EscapeDataString($ModelRevision))?blobs=true" -Headers $headers
    $revision = $metadata.sha
    if ($revision -notmatch '^[0-9a-f]{40}$') { throw 'Could not resolve an immutable model revision.' }
    $files = @('Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf', "ngram/Qwen4-35B-A3B-ngram-$Embedding.gguf")
    $records = @()
    foreach ($name in $files) {
        $entry = @($metadata.siblings | Where-Object { $_.rfilename -eq $name })
        if ($entry.Count -ne 1 -or -not $entry[0].lfs -or $entry[0].lfs.sha256 -notmatch '^[0-9a-f]{64}$') {
            throw "No verifiable LFS metadata for $name."
        }
        $file = Join-Path (Join-Path $base 'models') $name
        Download "https://huggingface.co/$repo/resolve/$revision/$name" $file $entry[0].lfs.sha256 $entry[0].lfs.size
        $records += [pscustomobject]@{ File = $name; SHA256 = $entry[0].lfs.sha256; Bytes = $entry[0].lfs.size }
    }
    $config.ModelPath = "models/$($files[0])"
    $config.EmbeddingPath = "models/$($files[1])"
    [pscustomobject]@{ Repository = $repo; Revision = $revision; Files = $records } | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath (Join-Path $base 'models/download.json') -Encoding UTF8
    $config | ConvertTo-Json | Set-Content -LiteralPath $ConfigPath -Encoding UTF8
}
Write-Output 'Installation stage complete. Run .\QwenFit.ps1 -Check, then .\QwenFit.ps1 -Enable.'
