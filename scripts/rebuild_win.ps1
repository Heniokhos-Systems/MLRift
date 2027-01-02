$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot\..
$srcs = @(
  'src/lexer.mlr','src/ast.mlr','src/parser.mlr','src/codegen.mlr',
  'src/codegen_aarch64.mlr','src/ir.mlr','src/ir_aarch64.mlr','src/ir_hip.mlr','src/ir_riscv.mlr','src/codegen_riscv.mlr',
  'src/ir_xtensa.mlr','src/codegen_xtensa.mlr',
  'src/format_macho.mlr','src/format_pe.mlr','src/format_hip.mlr','src/format_amdgpu.mlr','src/format_amdgpu_megakernel.mlr','src/format_amdgpu_general.mlr','src/format_ptx.mlr','src/format_elf_dyn.mlr','src/dyn_sym_registry.mlr',
  'src/format_archive.mlr','src/format_android.mlr','src/bcj.mlr','src/analysis.mlr','src/inliner.mlr','src/living.mlr',
  'std/sha256.mlr','src/format_espimage.mlr',
  'src/runtime.mlr','src/formatter.mlr','src/x86_len_tables.mlr','src/main.mlr'
)
$sb = New-Object System.Text.StringBuilder
foreach ($f in $srcs) {
  foreach ($line in [System.IO.File]::ReadLines((Join-Path $PWD $f))) {
    if (-not $line.StartsWith('import "')) {
      [void]$sb.Append($line).Append("`n")
    }
  }
}
[System.IO.File]::WriteAllText((Join-Path $PWD 'build/mlrc.mlr'), $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
& .\build\mlrc.exe --arch=x86_64 --emit=pe build/mlrc.mlr -o build/mlrc.new.exe
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
Move-Item build/mlrc.new.exe build/mlrc.exe -Force
Write-Output "Rebuilt build/mlrc.exe ($((Get-Item build/mlrc.exe).Length) bytes)"
