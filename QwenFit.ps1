#requires -Version 5.1
[CmdletBinding(DefaultParameterSetName = 'Status')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Enable')][switch]$Enable,
    [Parameter(Mandatory, ParameterSetName = 'Disable')][switch]$Disable,
    [Parameter(ParameterSetName = 'Status')][switch]$Status,
    [Parameter(Mandatory, ParameterSetName = 'Check')][switch]$Check,
    [Parameter(Mandatory, ParameterSetName = 'Logs')][switch]$Logs,
    [Parameter(Mandatory, ParameterSetName = 'Preview')][switch]$PrintCommand,
    [string]$ConfigPath,
    [ValidateSet(16384,32768,65536,131072,262144)][int]$ContextSize,
    [ValidateSet('f16','q8_0','q4_0')][string]$CacheType,
    [ValidateRange(0,3)][int]$MtpTokens,
    [switch]$MoeCacheFit,
    [switch]$LowMemory,
    [ValidateRange(1, 2048)][int]$MicroBatchSize,
    [ValidateRange(1, 40)][int]$CpuMoeLayers,
    [ValidateRange(1, 32768)][int]$MoeCacheMiB,
    [ValidateRange(0, 32)][int]$ContextCheckpoints,
    [Parameter(ParameterSetName = 'Enable')][ValidateRange(1, 128)][int]$MinAvailableGiB,
    [Parameter(ParameterSetName = 'Enable')][switch]$Watch
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $ConfigPath) { $ConfigPath = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'qwen.config.json' }
$ConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path
$base = Split-Path -Parent $ConfigPath
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
function LocalPath([string]$value) {
    if ([IO.Path]::IsPathRooted($value)) { return [IO.Path]::GetFullPath($value) }
    return [IO.Path]::GetFullPath((Join-Path $base $value))
}
$exe = LocalPath $config.ServerPath
$model = LocalPath $config.ModelPath
$embedding = LocalPath $config.EmbeddingPath
$stateDir = Join-Path $base ('.qwen-' + [IO.Path]::GetFileNameWithoutExtension($ConfigPath))
$statePath = Join-Path $stateDir 'process.json'
$lastLaunchPath = Join-Path $stateDir 'last-launch.json'
$stdout = Join-Path $stateDir 'server.stdout.log'
$stderr = Join-Path $stateDir 'server.stderr.log'
$lifecycle = Join-Path $stateDir 'lifecycle.log'
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
# A per-configuration file lock also serializes concurrent Enable/Disable calls.
try { $lock = [IO.File]::Open((Join-Path $stateDir 'launcher.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
catch { throw 'Another launcher operation is in progress for this configuration.' }
try {
    function Write-Lifecycle([string]$message) {
        try { Add-Content -LiteralPath $lifecycle -Encoding UTF8 -Value ('{0:o} {1}' -f (Get-Date), $message) }
        catch { Write-Warning "Could not write lifecycle log: $_" }
    }
    function OwnedProcess {
        $savedPath = $statePath
        if (-not (Test-Path -LiteralPath $savedPath)) {
            $savedPath = $lastLaunchPath
            if (-not (Test-Path -LiteralPath $savedPath)) { return $null }
        }
        $savedJson = Get-Content -LiteralPath $savedPath -Raw
        $saved = $savedJson | ConvertFrom-Json
        $process = Get-Process -Id $saved.ProcessId -ErrorAction SilentlyContinue
        if (-not $process) { return $null }
        # Guard against PID reuse: both executable and creation time must match.
        if ($process.Path -ne $saved.Executable -or
            $process.StartTime.ToUniversalTime().Ticks.ToString() -ne $saved.StartTicks) {
            if ($savedPath -eq $lastLaunchPath) { return $null }
            throw 'Saved PID belongs to a different process. No process was stopped; inspect process.json.'
        }
        if ($savedPath -eq $lastLaunchPath) {
            Set-Content -LiteralPath $statePath -Value $savedJson -Encoding UTF8
            Write-Lifecycle "Recovered verified PID $($process.Id) from last-launch.json."
        }
        return $process
    }
    function Test-PortOccupied([int]$portNumber) {
        $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $portNumber)
        $probe.ExclusiveAddressUse = $true
        try { $probe.Start(); return $false }
        catch {
            $cause = $_.Exception.GetBaseException()
            if ($cause -is [Net.Sockets.SocketException] -and
                $cause.SocketErrorCode -in @('AddressAlreadyInUse', 'AccessDenied')) { return $true }
            throw
        }
        finally { $probe.Stop() }
    }
    function Recover-LoggedProcess {
        if (-not (Test-Path -LiteralPath $lifecycle)) { return $null }
        $entry = Select-String -LiteralPath $lifecycle -Pattern ('^(\S+) Started PID (\d+) on port {0} with context \d+\.$' -f $config.Port) |
            Select-Object -Last 1
        if (-not $entry) { return $null }
        $started = [DateTimeOffset]::Parse($entry.Matches[0].Groups[1].Value)
        $candidate = Get-Process -Id ([int]$entry.Matches[0].Groups[2].Value) -ErrorAction SilentlyContinue
        if (-not $candidate -or $candidate.Path -ne $exe) { return $null }
        # A reused PID must also match the executable and the recorded launch time.
        $ageAtLog = ($started.UtcDateTime - $candidate.StartTime.ToUniversalTime()).TotalSeconds
        if ($ageAtLog -lt 0 -or $ageAtLog -gt 10) { return $null }
        Write-Lifecycle "Recovered PID $($candidate.Id) from the recorded launch."
        return $candidate
    }
    function IsReady([int]$portNumber) {
        try {
            $health = Invoke-RestMethod -Uri "http://127.0.0.1:$portNumber/health" -TimeoutSec 2
            return $health.status -eq 'ok'
        } catch { return $false }
    }
    $owned = OwnedProcess
    if ($Disable) {
        if (-not $owned) { $owned = Recover-LoggedProcess }
        if ($owned) {
            Write-Lifecycle "Disable requested for PID $($owned.Id)."
            $null = $owned.Handle
            Stop-Process -InputObject $owned
            $owned.WaitForExit()
            Write-Lifecycle "Disable completed for PID $($owned.Id)."
            Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
            Write-Output 'Qwen stopped.'
        }
        elseif (Test-PortOccupied $config.Port) {
            throw "Port $($config.Port) is occupied, but no running process matches this launcher's records. No process was stopped. Check -ConfigPath (current: $ConfigPath)."
        }
        elseif (Test-Path -LiteralPath $statePath) {
            Write-Warning 'The recorded process is not visible in this shell. Its record was kept. Retry from the Windows terminal used to launch QwenFit.'
        }
        else { Write-Output 'No QwenFit process is visible from this shell.' }
        return
    }
    if ($Logs) {
        foreach ($log in @($lifecycle, $stderr, $stdout)) {
            if (Test-Path -LiteralPath $log) { Write-Output "Log: $log"; Get-Content -LiteralPath $log -Tail 60 }
        }
        return
    }
    if ($PSCmdlet.ParameterSetName -eq 'Status') {
        if (-not $owned) {
            if (Test-PortOccupied $config.Port) {
                Write-Warning "Port $($config.Port) is occupied, but no running process matches this launcher's records. Config: $ConfigPath"
            }
            elseif (Test-Path -LiteralPath $statePath) {
                Write-Warning 'The recorded process is not visible in this shell. Its record was kept.'
            }
            else { Write-Output 'No QwenFit process is visible from this shell.' }
            return
        }
        $saved = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        [pscustomobject]@{ ProcessId = $owned.Id; Ready = (IsReady $saved.Port); ContextSize = $saved.ContextSize
            BaseUrl = "http://127.0.0.1:$($saved.Port)/v1"; WorkingSetGiB = [Math]::Round($owned.WorkingSet64 / 1GB, 2) }
        return
    }
    if ($Enable -and $owned) {
        Write-Output 'Qwen is already running. Use -Status; disable before changing settings.'
        return
    }
    if ($LowMemory) {
        if ($MoeCacheFit) { throw 'LowMemory uses a fixed expert cache. Omit -MoeCacheFit.' }
        $config.ContextSize = 65536
        $config.CacheTypeK = 'q8_0'
        $config.CacheTypeV = 'q8_0'
        $config.MicroBatchSize = 32
        $config.MtpTokens = 0
        $config.MoeCacheFit = $false
        if (-not $CpuMoeLayers) { $CpuMoeLayers = 40 }
        if (-not $MoeCacheMiB) { $MoeCacheMiB = 512 }
    }
    if ($PSBoundParameters.ContainsKey('ContextSize')) { $config.ContextSize = $ContextSize }
    if ($CacheType) { $config.CacheTypeK = $CacheType; $config.CacheTypeV = $CacheType }
    if ($PSBoundParameters.ContainsKey('MtpTokens')) { $config.MtpTokens = $MtpTokens }
    if ($MoeCacheFit) { $config.MoeCacheFit = $true }
    if ($MicroBatchSize) { $config.MicroBatchSize = $MicroBatchSize }
    if (-not $config.MoeCacheFit) {
        if (-not $CpuMoeLayers -and $config.PSObject.Properties['CpuMoeLayers']) { $CpuMoeLayers = $config.CpuMoeLayers }
        if (-not $MoeCacheMiB -and $config.PSObject.Properties['MoeCacheMiB']) { $MoeCacheMiB = $config.MoeCacheMiB }
    }
    $checkpoints = if ($PSBoundParameters.ContainsKey('ContextCheckpoints')) { $ContextCheckpoints }
        elseif ($config.PSObject.Properties['ContextCheckpoints']) { $config.ContextCheckpoints }
    if ($config.Port -lt 1 -or $config.Port -gt 65535 -or $config.ContextSize -lt 1 -or
        $config.StartupTimeoutSeconds -lt 1 -or $config.MtpTokens -lt 0 -or $config.MtpTokens -gt 3) {
        throw 'Invalid port, context size, timeout, or MTP token count in configuration.'
    }
    foreach ($file in @($exe, $model, $embedding)) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw "Missing file: $file. Run .\Install-QwenFit.ps1, or edit qwen.config.json to use existing files."
        }
    }
    $help = (& $exe --help 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { throw "llama-server --help failed: $help" }
    $serverArgs = @('-m', $model, '--load-mode', 'mmap', '--lazy-mode', 'on',
        '-ngl', [string]$config.GpuLayers, '-c', [string]$config.ContextSize, '-np', '1',
        '-b', [string]$config.BatchSize, '-ub', [string]$config.MicroBatchSize,
        '-fa', 'on', '--cache-type-k', $config.CacheTypeK, '--cache-type-v', $config.CacheTypeV,
        '--cache-ram', '0', '--host', '127.0.0.1', '--port', [string]$config.Port,
        '--alias', $config.Alias, '--jinja')
    if ($help -match '(?<!\S)--ple(?=[\s,])') { $serverArgs += @('--ple', $embedding) }
    else {
        $secondShard = $model -replace '-00001-of-00002\.gguf$', '-00002-of-00002.gguf'
        if ($secondShard -eq $model) { throw 'No --ple support; model name must end in -00001-of-00002.gguf.' }
        if (-not (Test-Path -LiteralPath $secondShard)) {
            if ($PrintCommand -or $Check) { Write-Warning "Enable will create an NTFS hard link: $secondShard -> $embedding" }
            else { New-Item -ItemType HardLink -Path $secondShard -Target $embedding | Out-Null }
        } elseif ((Get-Item -LiteralPath $secondShard).Length -ne (Get-Item -LiteralPath $embedding).Length) {
            throw 'Existing embedding shard has a different size. Correct it before launching.'
        }
    }
    if ($config.Device) { $serverArgs += @('--device', $config.Device) }
    if ($config.MtpTokens -gt 0) {
        if ($help -notmatch 'draft-mtp') { throw 'This runtime does not advertise draft-mtp. Use -MtpTokens 0 or a compatible runtime.' }
        $serverArgs += @('--spec-type', 'draft-mtp', '--spec-draft-n-max', [string]$config.MtpTokens)
    }
    if ($config.MoeCacheFit) { $serverArgs += '--moe-cache-fit' }
    if ($CpuMoeLayers) { $serverArgs += @('--n-cpu-moe', [string]$CpuMoeLayers) }
    if ($MoeCacheMiB) { $serverArgs += @('--moe-cache-mib', [string]$MoeCacheMiB) }
    if ($null -ne $checkpoints) {
        $serverArgs += @('--ctx-checkpoints', [string]$checkpoints)
    }
    # Refuse unknown flags rather than silently dropping requested behavior.
    foreach ($flag in @($serverArgs | Where-Object { $_ -match '^--?[a-z]' } | Select-Object -Unique)) {
        if ($help -notmatch ('(?<![\w-])' + [regex]::Escape($flag) + '(?=[\s,=\]])')) {
            throw "Runtime does not advertise $flag. Install a Qwen4-compatible Vulkan build."
        }
    }
    # Windows command-line quoting, including spaces, embedded quotes and trailing backslashes.
    function QuoteArgument([string]$value) {
        return '"' + ([regex]::Replace([regex]::Replace($value, '(\\*)"', '$1$1\"'), '(\\+)$', '$1$1')) + '"'
    }
    $argumentLine = ($serverArgs | ForEach-Object { QuoteArgument $_ }) -join ' '
    if ($PrintCommand) { Write-Output ((QuoteArgument $exe) + ' ' + $argumentLine); return }
    $devices = (& $exe --list-devices 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0 -or $devices -notmatch '(?i)Vulkan') { throw "No Vulkan device reported. Check the Intel graphics driver and runtime.`n$devices" }
    if ($Check) { Write-Output $devices; Write-Output 'Files and runtime flags checked. Qwen4 architecture and cache support are validated when the model loads.'; return }
    if (Test-PortOccupied $config.Port) { throw "Port $($config.Port) is already in use. No process was stopped." }
    $process = Start-Process -FilePath $exe -ArgumentList $argumentLine -WorkingDirectory (Split-Path $exe) `
        -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru
    try {
        # Keep a native handle so Windows can report the exit code after the PID has gone.
        if ($Watch) { $null = $process.Handle }
        Write-Lifecycle "Started PID $($process.Id) on port $($config.Port) with context $($config.ContextSize)."
        $launchState = [pscustomobject]@{ ProcessId = $process.Id; Executable = $process.Path
            StartTicks = $process.StartTime.ToUniversalTime().Ticks.ToString(); Port = $config.Port
            ContextSize = $config.ContextSize; Arguments = $serverArgs } |
            ConvertTo-Json -Depth 5
        Set-Content -LiteralPath $lastLaunchPath -Value $launchState -Encoding UTF8
        Set-Content -LiteralPath $statePath -Value $launchState -Encoding UTF8
        Write-Output "Loading Qwen ($($config.ContextSize) context). Logs: $stderr"
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $ready = $false
        do {
            $process.Refresh()
            if ($process.HasExited) { throw "Server exited with code $($process.ExitCode)." }
            if (IsReady $config.Port) {
                if ($MinAvailableGiB) {
                    $memory = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Memory
                    $availableGiB = $memory.AvailableMBytes / 1024
                    if ($availableGiB -lt $MinAvailableGiB) {
                        throw ('Only {0:N2} GiB available at readiness. Requested at least {1} GiB.' -f $availableGiB, $MinAvailableGiB)
                    }
                    Write-Output ('Available physical memory at readiness: {0:N2} GiB' -f $availableGiB)
                }
                $ready = $true
                break
            }
            Start-Sleep -Milliseconds 500
        } while ($timer.Elapsed.TotalSeconds -lt $config.StartupTimeoutSeconds)
        if (-not $ready) { throw "Startup exceeded $($config.StartupTimeoutSeconds) seconds." }
    } catch {
        Write-Lifecycle "Startup failed for PID $($process.Id): $($_.Exception.Message)"
        if (-not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $stderr) { Get-Content -LiteralPath $stderr -Tail 30 | Write-Warning }
        throw
    }
    Write-Lifecycle "Ready: PID $($process.Id)."
    Write-Output "Ready: http://127.0.0.1:$($config.Port)/v1 | model: $($config.Alias)"
    if ($Watch) {
        $lock.Dispose()
        $lock = $null
        Write-Output 'Watching for server exit. Use -Disable in another terminal to stop Qwen.'
        $process.WaitForExit()
        $exitMessage = 'PID {0} exited at {1:o} with code {2} (0x{2:X8}).' -f $process.Id, $process.ExitTime, $process.ExitCode
        Write-Lifecycle $exitMessage
        Write-Output $exitMessage
    }
} finally { if ($lock) { $lock.Dispose() } }
