#requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$temp = Join-Path $PSScriptRoot ('.tmp-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp | Out-Null
$configPath = Join-Path $temp 'test.json'
$launcher = Join-Path $root 'QwenFit.ps1'
function Assert($condition, [string]$message) { if (-not $condition) { throw $message } }
function ExpectFailure([scriptblock]$action, [string]$pattern) {
    $failed = $false
    try { & $action | Out-Null } catch {
        $failed = $true
        Assert ($_.Exception.Message -match $pattern) "Unexpected error: $_"
    }
    Assert $failed "Expected failure: $pattern"
}
try {
    $bin = Join-Path $temp 'runtime with spaces'
    New-Item -ItemType Directory -Path $bin | Out-Null
    $exe = Join-Path $bin 'llama-server.exe'
    Add-Type -OutputAssembly $exe -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
public class FakeQwenServer {
    public static void Main(string[] args) {
        string folder = AppDomain.CurrentDomain.BaseDirectory;
        string modeFile = Path.Combine(folder, "mode.txt");
        string mode = File.Exists(modeFile) ? File.ReadAllText(modeFile).Trim() : "normal";
        if (args.Length == 1 && args[0] == "--help") {
            Console.WriteLine(mode == "badhelp" ? "-m --ple" :
                "-m --load-mode --lazy-mode -ngl -c -np -b -ub -fa --cache-type-k --cache-type-v --cache-ram --host --port --alias --jinja --ple --device --spec-type --spec-draft-n-max draft-mtp --moe-cache-fit --n-cpu-moe --moe-cache-mib --ctx-checkpoints");
            return;
        }
        if (args.Length == 1 && args[0] == "--list-devices") { Console.WriteLine("Vulkan0: fake test device"); return; }
        File.WriteAllLines(Path.Combine(folder, "args.txt"), args);
        if (mode == "fail") { Console.Error.WriteLine("deliberate model load failure"); Environment.Exit(9); }
        int port = int.Parse(args[Array.IndexOf(args, "--port") + 1]);
        TcpListener server = new TcpListener(IPAddress.Loopback, port);
        server.Start();
        while (true) {
            using (TcpClient client = server.AcceptTcpClient()) {
                NetworkStream stream = client.GetStream();
                byte[] request = new byte[8192]; stream.Read(request, 0, request.Length);
                string body = mode == "loading" ? "{\"status\":\"loading\"}" : "{\"status\":\"ok\"}";
                byte[] response = Encoding.UTF8.GetBytes("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: " + Encoding.UTF8.GetByteCount(body) + "\r\n\r\n" + body);
                stream.Write(response, 0, response.Length);
            }
            if (mode == "exit-after-ready") { System.Threading.Thread.Sleep(1000); Environment.Exit(17); }
        }
    }
}
'@
    $config = Get-Content (Join-Path $root 'qwen.config.json') -Raw | ConvertFrom-Json
    $config.ServerPath = $exe
    $config.ModelPath = Join-Path $temp 'model with spaces.gguf'
    $config.EmbeddingPath = Join-Path $temp 'embedding with spaces.gguf'
    Set-Content -LiteralPath $config.ModelPath -Value 'fake'
    Set-Content -LiteralPath $config.EmbeddingPath -Value 'fake'
    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $probe.Start(); $config.Port = $probe.LocalEndpoint.Port; $probe.Stop()
    $config.StartupTimeoutSeconds = 3
    $config.Alias = 'test alias'
    $config | ConvertTo-Json | Set-Content -LiteralPath $configPath
    $preview = & $launcher -PrintCommand -ConfigPath $configPath
    Assert ($preview -match '"-c" "65536"' -and $preview -match '"q8_0"' -and
        $preview -match '"-ngl" "99"' -and $preview -notmatch '"--n-cpu-moe"|"--moe-cache-mib"' -and
        $preview -match '"-ub" "128"' -and $preview -match '"--ctx-checkpoints" "0"') '64K/Q8 Vulkan defaults missing.'
    & $launcher -Check -ConfigPath $configPath
    & $launcher -Enable -ConfigPath $configPath
    $status = & $launcher -Status -ConfigPath $configPath
    Assert ($status.Ready -and $status.ContextSize -eq 65536) 'Server did not become ready at 64K.'
    $serverPid = $status.ProcessId
    & $launcher -Enable -ConfigPath $configPath
    Assert ((& $launcher -Status -ConfigPath $configPath).ProcessId -eq $serverPid) 'Enable was not idempotent.'
    $received = Get-Content -LiteralPath (Join-Path $bin 'args.txt')
    Assert ($received -contains $config.ModelPath -and $received -contains 'test alias') 'Windows argument quoting failed.'
    # Stop from a separate PowerShell process with a different cwd and missing primary state.
    Remove-Item -LiteralPath (Join-Path $temp '.qwen-test/process.json')
    Push-Location -LiteralPath $temp
    try {
        $stopOutput = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $launcher -Disable -ConfigPath $configPath
        Assert ($LASTEXITCODE -eq 0 -and $stopOutput -contains 'Qwen stopped.') 'Cross-terminal Disable did not stop the server.'
    } finally { Pop-Location }
    & $launcher -Disable -ConfigPath $configPath
    Assert (-not (Get-Process -Id $serverPid -ErrorAction SilentlyContinue)) 'Disable left the server running.'
    & $launcher -Enable -ConfigPath $configPath -ContextSize 32768 -CacheType f16 -MtpTokens 3 -MoeCacheFit
    $received = Get-Content -LiteralPath (Join-Path $bin 'args.txt')
    Assert ($received -contains '32768' -and $received -contains 'draft-mtp' -and $received -contains '--moe-cache-fit') 'Overrides missing.'
    Remove-Item -LiteralPath (Join-Path $temp '.qwen-test/process.json'), (Join-Path $temp '.qwen-test/last-launch.json')
    Assert ((& $launcher -Disable -ConfigPath $configPath) -contains 'Qwen stopped.') 'Recovery from the lifecycle log failed.'
    $blocker = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, [int]$config.Port)
    $blocker.Start()
    try {
        ExpectFailure { & $launcher -Enable -ConfigPath $configPath } 'already in use'
        ExpectFailure { & $launcher -Disable -ConfigPath $configPath } 'Port .* is occupied'
        Assert ($blocker.Server.IsBound) 'Disable closed an unrelated listener.'
    }
    finally { $blocker.Stop() }
    Set-Content -LiteralPath (Join-Path $bin 'mode.txt') -Value 'badhelp'
    ExpectFailure { & $launcher -Enable -ConfigPath $configPath } 'does not advertise'
    Set-Content -LiteralPath (Join-Path $bin 'mode.txt') -Value 'fail'
    ExpectFailure { & $launcher -Enable -ConfigPath $configPath } 'Server exited'
    $statePath = Join-Path $temp '.qwen-test/process.json'
    Assert (-not (Test-Path -LiteralPath $statePath)) 'Failed startup left stale process state.'
    Set-Content -LiteralPath (Join-Path $bin 'mode.txt') -Value 'loading'
    ExpectFailure { & $launcher -Enable -ConfigPath $configPath } 'Startup exceeded'
    Assert (-not (Test-Path -LiteralPath $statePath)) 'Timeout left stale process state.'
    $self = Get-Process -Id $PID
    @{ ProcessId = $PID; Executable = $self.Path; StartTicks = '0' } | ConvertTo-Json | Set-Content -LiteralPath $statePath
    ExpectFailure { & $launcher -Disable -ConfigPath $configPath } 'different process'
    Remove-Item -LiteralPath $statePath
    Set-Content -LiteralPath (Join-Path $bin 'mode.txt') -Value 'exit-after-ready'
    & $launcher -Enable -Watch -ConfigPath $configPath
    $lifecycle = Get-Content -LiteralPath (Join-Path $temp '.qwen-test/lifecycle.log') -Raw
    Assert ($lifecycle -match 'exited at .* with code 17 \(0x00000011\)') 'Watch did not record the server exit code.'
    Write-Output 'PASS: readiness, quoting, 64K defaults, overrides, idempotent lifecycle, occupied port, flag rejection, failed load, timeout cleanup, and PID reuse protection.'
} finally {
    if (Test-Path -LiteralPath $configPath) {
        try { & $launcher -Disable -ConfigPath $configPath | Out-Null } catch { Write-Warning $_ }
    }
    # Preserve test artifacts for inspection; no recursive cleanup of computed paths.
    Write-Output "Test artifacts: $temp"
}
