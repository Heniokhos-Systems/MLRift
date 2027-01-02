$ErrorActionPreference = 'Continue'
$root = (Resolve-Path "$PSScriptRoot\..").Path
Set-Location $root

$tmp = Join-Path $root 'build\gpu_test_tmp'
if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
New-Item -ItemType Directory -Path $tmp | Out-Null

$mlrc = Join-Path $root 'build\mlrc.exe'
$gpu  = Join-Path $root 'build\gpu_selfhost_parallel.exe'
$hyb  = Join-Path $root 'build\gpu_selfhost_hybrid.exe'

$all = Get-ChildItem "$root\tests" -Recurse -Filter *.mlr |
    Where-Object { -not (Select-String -Path $_.FullName -Pattern '^\s*import\s+' -Quiet) -and $_.Name -notlike 'neg_*' } |
    Sort-Object FullName

$cpuSkip = 0
$passBit = 0
$passRun = 0
$failGpu = 0
$failDiff = 0
$failRun = 0
$failures = @()

foreach ($f in $all) {
    $rel = $f.FullName.Replace("$root\", '').Replace('\', '/')
    # Skip golden PTX/HIP/AMDGPU/ESP32 kernel-only files without main()
    if (-not (Select-String -Path $f.FullName -Pattern '\bfn\s+main\s*\(' -Quiet)) {
        $cpuSkip++
        continue
    }
    $base = ($rel -replace '[/\\.]', '_')
    $cpuExe = Join-Path $tmp "${base}_cpu.exe"
    $gpuExe = Join-Path $tmp "${base}_gpu.exe"

    # 1. Compile with CPU mlrc.exe (skip if CPU PE compile rejects it, e.g. negative/linux-only test)
    $null = & $mlrc --arch=x86_64 --emit=pe $rel -o $cpuExe 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $cpuExe)) {
        $cpuSkip++
        continue
    }

    # 2. Compile with Pure-GPU compiler
    $gpuOut = & $gpu $rel -o $gpuExe --no-prof 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $gpuExe)) {
        $failGpu++
        $failures += "GPU_COMPILE_FAIL: $rel"
        Write-Host "[FAIL-GPU]  $rel"
        continue
    }

    # 3. Check bit-for-bit SHA256 identity
    $hCpu = (Get-FileHash $cpuExe -Algorithm SHA256).Hash
    $hGpu = (Get-FileHash $gpuExe -Algorithm SHA256).Hash
    if ($hCpu -eq $hGpu) {
        $passBit++
    } else {
        $failDiff++
        $failures += "SHA256_DIFF: $rel (cpu=$((Get-Item $cpuExe).Length)B gpu=$((Get-Item $gpuExe).Length)B)"
        Write-Host "[FAIL-DIFF] $rel (cpu=$((Get-Item $cpuExe).Length)B gpu=$((Get-Item $gpuExe).Length)B)"
    }

    # 4. Execute GPU-compiled binary vs CPU-compiled binary (5s timeout)
    $pCpu = Start-Process -FilePath $cpuExe -NoNewWindow -PassThru -RedirectStandardOutput "$tmp\out_cpu.txt" -RedirectStandardError "$tmp\err_cpu.txt"
    $okCpu = $pCpu.WaitForExit(5000)
    if (-not $okCpu) { $pCpu.Kill(); continue }
    $rcCpu = $pCpu.ExitCode
    $txtCpu = if (Test-Path "$tmp\out_cpu.txt") { [IO.File]::ReadAllText("$tmp\out_cpu.txt") } else { "" }

    $pGpu = Start-Process -FilePath $gpuExe -NoNewWindow -PassThru -RedirectStandardOutput "$tmp\out_gpu.txt" -RedirectStandardError "$tmp\err_gpu.txt"
    $okGpu = $pGpu.WaitForExit(5000)
    if (-not $okGpu) {
        $pGpu.Kill()
        $failRun++
        $failures += "RUN_TIMEOUT: $rel"
        Write-Host "[FAIL-TOUT] $rel"
        continue
    }
    $rcGpu = $pGpu.ExitCode
    $txtGpu = if (Test-Path "$tmp\out_gpu.txt") { [IO.File]::ReadAllText("$tmp\out_gpu.txt") } else { "" }

    if ($rcCpu -eq $rcGpu -and $txtCpu -eq $txtGpu) {
        $passRun++
    } else {
        $failRun++
        $failures += "RUN_MISMATCH: $rel (rc cpu=$rcCpu gpu=$rcGpu)"
        Write-Host "[FAIL-RUN]  $rel (rc cpu=$rcCpu gpu=$rcGpu)"
    }
}

Write-Host ""
Write-Host "================ NEGATIVE TESTS (MUST FAIL COMPILATION) ================"
$negFiles = Get-ChildItem "$root\tests\gpu_compiler" -Filter 'neg_*.mlr' | Sort-Object Name
$negPass = 0
$negFail = 0
foreach ($nf in $negFiles) {
    $rel = "tests/gpu_compiler/$($nf.Name)"
    $cOut = Join-Path $tmp "$($nf.BaseName)_c.exe"
    $gOut = Join-Path $tmp "$($nf.BaseName)_g.exe"
    $hOut = Join-Path $tmp "$($nf.BaseName)_h.exe"
    Remove-Item $cOut,$gOut,$hOut -ErrorAction SilentlyContinue
    $null = & $mlrc --arch=x86_64 --emit=pe $rel -o $cOut 2>&1; $rcC = $LASTEXITCODE
    $null = & $gpu $rel -o $gOut --no-prof 2>&1; $rcG = $LASTEXITCODE
    $null = & $hyb $rel -o $hOut 2>&1; $rcH = $LASTEXITCODE
    $ok = ($rcC -ne 0) -and ($rcG -ne 0) -and ($rcH -ne 0) -and (-not (Test-Path $gOut)) -and (-not (Test-Path $hOut))
    if ($ok) {
        $negPass++
        Write-Host "[PASS-NEG]  $rel  (rejected: C=$rcC G=$rcG H=$rcH)"
    } else {
        $negFail++
        $failures += "NEG_UNEXPECTED_PASS: $rel (rc C=$rcC G=$rcG H=$rcH)"
        Write-Host "[FAIL-NEG]  $rel  (rc C=$rcC G=$rcG H=$rcH)"
    }
}

Write-Host ""
Write-Host "================ GPU COMPILER TEST SUITE SUMMARY ================"
Write-Host "Total positive .mlr scanned:   $($all.Count)"
Write-Host "Skipped (no main / CPU-non-PE): $cpuSkip"
Write-Host "Positive tested:               $($passBit + $failGpu + $failDiff)"
Write-Host "Bit-for-bit SHA256 identical:  $passBit / $($passBit + $failGpu + $failDiff)"
Write-Host "Runtime exit+stdout identical: $passRun / $($passRun + $failRun)"
Write-Host "Negative tests (must fail):    $negPass / $($negPass + $negFail)"
Write-Host "GPU compile failures:          $failGpu"
Write-Host "SHA256 diffs:                  $failDiff"
Write-Host "Runtime mismatches:            $failRun"
if ($failures.Count -gt 0) {
    Write-Host "--- Failures ---"
    $failures | ForEach-Object { Write-Host "  $_" }
}
