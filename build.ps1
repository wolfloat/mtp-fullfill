# Copyright (c) 2026 wolfloat
# SPDX-License-Identifier: GPL-3.0-or-later

# MtpFullFill.exe をビルドする。
# Windowsに最初から入っているC#コンパイラ（.NET Framework 4.x）だけを使うので、追加のインストールは不要。
$ErrorActionPreference = 'Stop'
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
$src = Join-Path $PSScriptRoot 'src'
$dist = Join-Path $PSScriptRoot 'dist'
New-Item -ItemType Directory -Force $dist | Out-Null
$exe = Join-Path $dist 'MtpFullFill.exe'

& $csc /nologo /codepage:65001 /optimize+ /platform:anycpu /target:winexe `
    "/win32manifest:$src\app.manifest" "/win32icon:$src\app.ico" "/out:$exe" "$src\*.cs"
if ($LASTEXITCODE -ne 0) { throw 'ビルドに失敗しました。' }

# 偽の機器を使った動作テスト
$test = Join-Path $dist 'WorkerTest.exe'
& $csc /nologo /codepage:65001 "/out:$test" (Join-Path $PSScriptRoot 'tests\WorkerTest.cs') "$src\FillWorker.cs"
if ($LASTEXITCODE -ne 0) { throw 'テストのビルドに失敗しました。' }
& $test
if ($LASTEXITCODE -ne 0) { throw 'テストに失敗しました。' }
Remove-Item $test

Get-FileHash $exe -Algorithm SHA256 | Format-List Path, Hash
