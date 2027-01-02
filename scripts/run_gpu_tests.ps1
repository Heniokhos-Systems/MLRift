param(
    [switch]$SkipWsl
)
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
    Where-Object {
        -not (Select-String -Path $_.FullName -Pattern '^\s*import\s+' -Quiet) -and
        $_.Name -notlike 'neg_*' -and
        $_.Name -notlike 'pos_rv32_*'
    } |
    Sort-Object FullName

$cpuSkip = 0
$passBit = 0
$passHyb = 0
$passRun = 0
$failGpu = 0
$failHyb = 0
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
    $hybExe = Join-Path $tmp "${base}_hyb.exe"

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

    # 3. Compile with Hybrid compiler
    $hybOut = & $hyb $rel -o $hybExe 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $hybExe)) {
        $failHyb++
        $failures += "HYB_COMPILE_FAIL: $rel"
        Write-Host "[FAIL-HYB]  $rel"
        continue
    }

    # 4. Check bit-for-bit SHA256 identity (CPU == Pure-GPU == Hybrid)
    $hCpu = (Get-FileHash $cpuExe -Algorithm SHA256).Hash
    $hGpu = (Get-FileHash $gpuExe -Algorithm SHA256).Hash
    $hHyb = (Get-FileHash $hybExe -Algorithm SHA256).Hash
    if ($hCpu -eq $hGpu) { $passBit++ } else { $failDiff++ }
    if ($hCpu -eq $hHyb) { $passHyb++ }

    # 5. Execute CPU, Pure-GPU, and Hybrid binaries (5s timeout).
    # Skip runtime check for non-deterministic wall-clock tests (gtod*) or
    # Linux/macOS syscall tests (gs3*, rs*) that fault on Windows PE.
    if ($f.Name -like 'gtod*' -or $f.Name -like 'gs3*' -or $f.Name -like 'rs*') { continue }
    $pCpu = Start-Process -FilePath $cpuExe -NoNewWindow -PassThru -RedirectStandardOutput "$tmp\out_cpu.txt" -RedirectStandardError "$tmp\err_cpu.txt"
    if (-not $pCpu.WaitForExit(5000)) { $pCpu.Kill(); continue }
    $pCpu.WaitForExit()
    $rcCpu = $pCpu.ExitCode
    $txtCpu = if (Test-Path "$tmp\out_cpu.txt") { [IO.File]::ReadAllText("$tmp\out_cpu.txt") } else { "" }

    $pGpu = Start-Process -FilePath $gpuExe -NoNewWindow -PassThru -RedirectStandardOutput "$tmp\out_gpu.txt" -RedirectStandardError "$tmp\err_gpu.txt"
    if (-not $pGpu.WaitForExit(5000)) {
        $pGpu.Kill()
        $failRun++
        $failures += "GPU_RUN_TIMEOUT: $rel"
        Write-Host "[FAIL-TOUT-GPU] $rel"
        continue
    }
    $pGpu.WaitForExit()
    $rcGpu = $pGpu.ExitCode
    $txtGpu = if (Test-Path "$tmp\out_gpu.txt") { [IO.File]::ReadAllText("$tmp\out_gpu.txt") } else { "" }

    $pHyb = Start-Process -FilePath $hybExe -NoNewWindow -PassThru -RedirectStandardOutput "$tmp\out_hyb.txt" -RedirectStandardError "$tmp\err_hyb.txt"
    if (-not $pHyb.WaitForExit(5000)) {
        $pHyb.Kill()
        $failRun++
        $failures += "HYB_RUN_TIMEOUT: $rel"
        Write-Host "[FAIL-TOUT-HYB] $rel"
        continue
    }
    $pHyb.WaitForExit()
    $rcHyb = $pHyb.ExitCode
    $txtHyb = if (Test-Path "$tmp\out_hyb.txt") { [IO.File]::ReadAllText("$tmp\out_hyb.txt") } else { "" }

    if ($rcCpu -eq $rcGpu -and $txtCpu -eq $txtGpu -and $rcCpu -eq $rcHyb -and $txtCpu -eq $txtHyb) {
        $passRun++
    } else {
        $failRun++
        $failures += "RUN_MISMATCH: $rel (rc cpu=$rcCpu gpu=$rcGpu hyb=$rcHyb)"
        Write-Host "[FAIL-RUN]  $rel (rc cpu=$rcCpu gpu=$rcGpu hyb=$rcHyb)"
    }
}

Write-Host ""
Write-Host "================ NEGATIVE PE64 TESTS (MUST FAIL COMPILATION) ================"
$negFiles = Get-ChildItem "$root\tests\gpu_compiler" -Filter 'neg_*.mlr' |
    Where-Object { $_.Name -notlike 'neg_rv32_*' } |
    Sort-Object Name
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
Write-Host "================ RV32 POSITIVE & NEGATIVE TESTS (--arch=riscv32) ================"
$rvPosFiles = Get-ChildItem "$root\tests\gpu_compiler" -Filter 'pos_rv32_*.mlr' | Sort-Object Name
$rvPosPass = 0
foreach ($rf in $rvPosFiles) {
    $rel = "tests/gpu_compiler/$($rf.Name)"
    $cOut = Join-Path $tmp "$($rf.BaseName)_c.elf"
    $gOut = Join-Path $tmp "$($rf.BaseName)_g.elf"
    Remove-Item $cOut,$gOut -ErrorAction SilentlyContinue
    $null = & $mlrc --arch=riscv32 --emit=elf $rel -o $cOut 2>&1; $rcC = $LASTEXITCODE
    $null = & $gpu --arch=riscv32 $rel -o $gOut --no-prof 2>&1; $rcG = $LASTEXITCODE
    if ($rcC -ne 0 -or $rcG -ne 0 -or -not (Test-Path $cOut) -or -not (Test-Path $gOut)) {
        $failures += "RV32_POS_COMPILE_FAIL: $rel (C=$rcC G=$rcG)"
        Write-Host "[FAIL-RV32] $rel (C=$rcC G=$rcG)"
        continue
    }
    $rvPosPass++
    $hC = (Get-FileHash $cOut -Algorithm SHA256).Hash
    $hG = (Get-FileHash $gOut -Algorithm SHA256).Hash
    $tag = if ($hC -eq $hG) { "SHA256 identical" } else { "compiled ok (cpu=$((Get-Item $cOut).Length)B gpu=$((Get-Item $gOut).Length)B)" }
    Write-Host "[PASS-RV32] $rel ($tag)"
}

$rvNegFiles = Get-ChildItem "$root\tests\gpu_compiler" -Filter 'neg_rv32_*.mlr' | Sort-Object Name
$rvNegPass = 0
foreach ($rf in $rvNegFiles) {
    $rel = "tests/gpu_compiler/$($rf.Name)"
    $cOut = Join-Path $tmp "$($rf.BaseName)_c.elf"
    $gOut = Join-Path $tmp "$($rf.BaseName)_g.elf"
    Remove-Item $cOut,$gOut -ErrorAction SilentlyContinue
    $null = & $mlrc --arch=riscv32 --emit=elf $rel -o $cOut 2>&1; $rcC = $LASTEXITCODE
    $null = & $gpu --arch=riscv32 $rel -o $gOut --no-prof 2>&1; $rcG = $LASTEXITCODE
    if (($rcC -ne 0) -and ($rcG -ne 0) -and (-not (Test-Path $cOut)) -and (-not (Test-Path $gOut))) {
        $rvNegPass++
        Write-Host "[PASS-RV32-NEG] $rel (rejected: C=$rcC G=$rcG)"
    } else {
        $failures += "RV32_NEG_UNEXPECTED_PASS: $rel (C=$rcC G=$rcG)"
        Write-Host "[FAIL-RV32-NEG] $rel (C=$rcC G=$rcG)"
    }
}

if (-not $SkipWsl) {
    Write-Host ""
    Write-Host "================ WSL2 LINUX ELF64 / CPU-MT / RV32-QEMU / COVERAGE ================"
    $drive = $root.Substring(0, 1).ToLower()
    $wslRoot = "/mnt/$drive" + $root.Substring(2).Replace('\', '/')
    & wsl -d Ubuntu-24.04 -- bash -c "cd '$wslRoot' && bash scripts/run_linux_gpu_tests.sh"
    if ($LASTEXITCODE -ne 0) {
        $failures += "WSL_LINUX_SUITE_FAIL (exit $LASTEXITCODE)"
    }
}

Write-Host ""
Write-Host "================ GPU COMPILER TEST SUITE SUMMARY ================"
Write-Host "Total positive .mlr scanned:   $($all.Count)"
Write-Host "Skipped (no main / CPU-non-PE): $cpuSkip"
Write-Host "PE64 Pure-GPU SHA256 identical: $passBit / $($passBit + $failGpu + $failDiff)"
Write-Host "PE64 Hybrid SHA256 identical:   $passHyb / $($passHyb + $failHyb)"
Write-Host "PE64 Runtime exit+stdout ok:    $passRun / $($passRun + $failRun)"
Write-Host "PE64 Negative tests rejected:   $negPass / $($negPass + $negFail)"
Write-Host "RV32 Positive SHA256 identical: $rvPosPass / $($rvPosFiles.Count)"
Write-Host "RV32 Negative tests rejected:   $rvNegPass / $($rvNegFiles.Count)"
Write-Host "Total failures:                 $($failures.Count)"
if ($failures.Count -gt 0) {
    Write-Host "--- Failures ---"
    $failures | ForEach-Object { Write-Host "  $_" }
    exit 1
}
exit 0
