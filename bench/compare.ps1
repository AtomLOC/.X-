<#
.SYNOPSIS
Times the X- bench programs against the same programs written in Rust, C++, Zig and Blood.

.DESCRIPTION
Builds each program with each language's optimising compiler, checks that every build prints
the same output as X-, then times each build: total run time (best of -Runs) and peak working
set. Every build keeps its safety checks on (overflow, index and non-finite real), as X- does.
Run it from anywhere after `zig build --release=safe`.

rustc, clang++ and zig must be on PATH. Blood is found with -Blood (a path, or a name on PATH);
without it the Blood column is left out.

.EXAMPLE
pwsh bench/compare.ps1 -Runs 7 -Blood D:\Toolchains\blood\bin\blood.exe
#>
[CmdletBinding()]
param(
    [int]$Runs = 7,
    [switch]$SkipBuild,
    [string[]]$Program = @('fib', 'loop', 'collatz', 'records', 'texts', 'reals', 'lists', 'tables'),
    [string]$Blood = 'blood',
    [string]$OutDir = (Join-Path $env:TEMP 'xminus-bench')
)

$ErrorActionPreference = 'Stop'

# PowerShell's Process.PeakWorkingSet64 is empty once a process has exited, so ask Windows directly.
if (-not ('Native.Psapi' -as [type])) {
    Add-Type -Namespace Native -Name Psapi -MemberDefinition @'
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
public struct PMC {
    public uint cb; public uint PageFaultCount;
    public System.UIntPtr PeakWorkingSetSize; public System.UIntPtr WorkingSetSize;
    public System.UIntPtr QuotaPeakPagedPoolUsage; public System.UIntPtr QuotaPagedPoolUsage;
    public System.UIntPtr QuotaPeakNonPagedPoolUsage; public System.UIntPtr QuotaNonPagedPoolUsage;
    public System.UIntPtr PagefileUsage; public System.UIntPtr PeakPagefileUsage;
}
[System.Runtime.InteropServices.DllImport("psapi.dll", SetLastError = true)]
public static extern bool GetProcessMemoryInfo(System.IntPtr hProcess, out PMC counters, uint size);
'@
}

$root = Split-Path -Parent $PSScriptRoot
$xminus = Join-Path $root 'zig-out\bin\xminus.exe'
if (-not (Test-Path $xminus)) { throw 'Build the compiler first: zig build --release=safe' }
foreach ($tool in 'rustc', 'clang++', 'zig') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "$tool is not on PATH" }
}
$bloodPath = (Get-Command $Blood -ErrorAction SilentlyContinue).Source
if (-not $bloodPath) { Write-Warning 'Blood not found; its column is left out.' }

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path

function Build-One([string]$Name, [string]$Exe, [scriptblock]$Command) {
    $log = & $Command 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $Exe)) {
        Write-Warning "$Name did not build:"
        $log | Select-Object -First 12 | ForEach-Object { Write-Warning "  $_" }
        return $false
    }
    return $true
}

function Get-Build([string]$Name, [string]$Exe, [scriptblock]$Command) {
    if ($SkipBuild) { return (Test-Path $Exe) }
    return Build-One $Name $Exe $Command
}

function Measure-Build([string]$Exe, [int]$Runs) {
    $best = [double]::PositiveInfinity
    $peak = [long]0
    $output = $null
    for ($i = 0; $i -lt $Runs; $i++) {
        $psi = [System.Diagnostics.ProcessStartInfo]::new($Exe)
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $proc = [System.Diagnostics.Process]::new()
        $proc.StartInfo = $psi
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        [void]$proc.Start()
        $text = $proc.StandardOutput.ReadToEnd()
        $proc.WaitForExit()
        $watch.Stop()
        if ($proc.ExitCode -ne 0) { $code = $proc.ExitCode; $proc.Dispose(); throw "$Exe exited with code $code" }
        $best = [math]::Min($best, $watch.Elapsed.TotalMilliseconds)
        $counters = New-Object Native.Psapi+PMC
        $counters.cb = [System.Runtime.InteropServices.Marshal]::SizeOf([type][Native.Psapi+PMC])
        if (-not [Native.Psapi]::GetProcessMemoryInfo($proc.Handle, [ref]$counters, $counters.cb)) {
            throw "could not read the memory use of $Exe"
        }
        $peak = [math]::Max($peak, [long]$counters.PeakWorkingSetSize.ToUInt64())
        if ($null -eq $output) { $output = $text.TrimEnd() }
        $proc.Dispose()
    }
    [pscustomobject]@{ Output = $output; Ms = $best; PeakMB = $peak / 1MB }
}

$langs = [ordered]@{ 'X-' = 'x'; 'Rust' = 'rust'; 'C++' = 'cpp'; 'Zig' = 'zig' }
if ($bloodPath) { $langs['Blood'] = 'blood' }

# results[program][language] = measurement, or $null when that build failed or printed a different result.
$results = @{}
foreach ($p in $Program) {
    $results[$p] = @{}
    $exes = @{}
    foreach ($lang in $langs.Keys) { $exes[$lang] = Join-Path $OutDir "$($langs[$lang])_$p.exe" }

    $built = [ordered]@{}
    $built['X-'] = Get-Build "X- $p" $exes['X-'] { & $xminus build (Join-Path $root "bench\$p.xminus") -o $exes['X-'] }
    $built['Rust'] = Get-Build "Rust $p" $exes['Rust'] {
        rustc -C opt-level=3 -C overflow-checks=yes -C codegen-units=1 -C lto=fat -C panic=abort `
            -o $exes['Rust'] (Join-Path $root "bench\rivals\rust\$p.rs")
    }
    $built['C++'] = Get-Build "C++ $p" $exes['C++'] {
        clang++ -O3 -std=c++17 -ffp-contract=off -flto -fuse-ld=lld -I (Join-Path $root 'bench\rivals\cpp') `
            -o $exes['C++'] (Join-Path $root "bench\rivals\cpp\$p.cpp")
    }
    $built['Zig'] = Get-Build "Zig $p" $exes['Zig'] {
        Push-Location $OutDir
        try {
            zig build-exe -OReleaseSafe -mcpu=x86_64 -lc (Join-Path $root "bench\rivals\zig\$p.zig") "-femit-bin=$($exes['Zig'])"
        } finally { Pop-Location }
    }
    if ($bloodPath) {
        $built['Blood'] = Get-Build "Blood $p" $exes['Blood'] {
            Push-Location (Join-Path $root "bench\rivals\blood\$p")
            $env:BLOOD_CPU = 'generic'
            try {
                & $bloodPath build -o $exes['Blood'] --opt 3
            } finally {
                Pop-Location
                Remove-Item Env:BLOOD_CPU -ErrorAction SilentlyContinue
            }
        }
    }

    $reference = $null
    foreach ($lang in $langs.Keys) {
        if (-not $built[$lang]) { $results[$p][$lang] = $null; continue }
        $m = Measure-Build $exes[$lang] $Runs
        if ($lang -eq 'X-') { $reference = $m.Output }
        if ($m.Output -ne $reference) {
            Write-Warning "$lang $p prints a different result: '$($m.Output)' instead of '$reference'. Left out."
            $results[$p][$lang] = $null
        } else {
            $results[$p][$lang] = $m
        }
    }
    Write-Host "done $p" -ForegroundColor DarkGray
}

function Format-Ms($m) { if ($null -eq $m) { 'n/a' } else { '{0:N1} ms' -f $m.Ms } }
function Format-Mb($m) { if ($null -eq $m) { 'n/a' } else { '{0:N1} MB' -f $m.PeakMB } }

$names = @($langs.Keys)
$lines = [System.Collections.Generic.List[string]]::new()
$cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name
$lines.Add("Best of $Runs runs, total run time including process start. Machine: $cpu.")
$lines.Add('')
$lines.Add('| Program | ' + ($names -join ' | ') + ' | Fastest |')
$lines.Add('|---|' + ('---:|' * $names.Count) + '---|')
foreach ($p in $Program) {
    $valid = $names | Where-Object { $null -ne $results[$p][$_] }
    $fastest = if ($valid) { ($valid | Sort-Object { $results[$p][$_].Ms })[0] } else { 'n/a' }
    $cells = $names | ForEach-Object { Format-Ms $results[$p][$_] }
    $lines.Add("| $p | " + ($cells -join ' | ') + " | $fastest |")
}
$lines.Add('')
$lines.Add('Peak working set:')
$lines.Add('')
$lines.Add('| Program | ' + ($names -join ' | ') + ' |')
$lines.Add('|---|' + ('---:|' * $names.Count))
foreach ($p in $Program) {
    $cells = $names | ForEach-Object { Format-Mb $results[$p][$_] }
    $lines.Add("| $p | " + ($cells -join ' | ') + ' |')
}
$lines.Add('')
$lines.Add('X- against each language (rival time / X- time, over programs both finished; above 1 means X- is faster):')
$lines.Add('')
foreach ($lang in $names | Where-Object { $_ -ne 'X-' }) {
    $ratios = @(foreach ($p in $Program) {
        $x = $results[$p]['X-']; $r = $results[$p][$lang]
        if ($x -and $r) { $r.Ms / $x.Ms }
    })
    if ($ratios.Count -eq 0) { continue }
    $wins = @($ratios | Where-Object { $_ -gt 1 }).Count
    $geo = [math]::Exp((($ratios | ForEach-Object { [math]::Log($_) }) | Measure-Object -Average).Average)
    $lines.Add("- vs ${lang}: X- is faster on $wins of $(@($ratios).Count) programs, geometric mean {0:N2}x" -f $geo)
}

$lines | ForEach-Object { $_ }
$report = Join-Path $OutDir 'results.md'
$lines | Set-Content -Path $report -Encoding utf8
Write-Host "Written to $report"
