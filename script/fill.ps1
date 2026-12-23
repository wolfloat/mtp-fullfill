# Copyright (c) 2026 wolfloat
# SPDX-License-Identifier: GPL-3.0-or-later

# =====================================================================
#  fill.ps1   MTP FullFill - ダミーデータ書き込みツール
#
#  ・機器の保存先を、ダミーファイルで満タンにします
#    （機器の既存データは消しません。ファイルを追加するだけです）
#  ・PCで使う容量は、ダミーファイル1個ぶんだけです
#    （ハードリンクで名前だけ増やして、同じ中身を何回もコピーします）
#  ・終わると、PC側の一時ファイルは自動で削除します
#
#  使い方: fill.bat をダブルクリック（fill.ps1 と同じフォルダに置く）
# =====================================================================

# ---------------------------------------------------------------------
# 0. 管理者権限で起動し直す
# ---------------------------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    if (-not $PSCommandPath) {
        Write-Host 'このスクリプトは、ファイルとして保存してから実行してください。'
        exit 1
    }
    try {
        $relaunchArgs = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "{0}"' -f $PSCommandPath
        Start-Process -FilePath 'powershell.exe' -ArgumentList $relaunchArgs -Verb RunAs
    } catch {
        Write-Host '管理者権限が必要です。確認の画面で「はい」を選んでください。'
        exit 1
    }
    exit 0
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$AppTitle = 'MTP FullFill - ダミーデータ書き込み'

# ---------------------------------------------------------------------
# 1. Windowsの機能を呼ぶ小さな部品
#    ・コピー画面（OperationStatusWindow）が出ているかの確認
#    ・PCがスリープしないようにする
# ---------------------------------------------------------------------
try {
    if (-not ('MtpFillNative' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;

public static class MtpFillNative
{
    private delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumProc proc, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr hWnd, StringBuilder text, int max);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("kernel32.dll")]
    private static extern uint SetThreadExecutionState(uint flags);

    public static int CountCopyDialogs()
    {
        int count = 0;
        EnumWindows(delegate(IntPtr h, IntPtr l)
        {
            StringBuilder sb = new StringBuilder(64);
            GetClassName(h, sb, sb.Capacity);
            if (sb.ToString() == "OperationStatusWindow" && IsWindowVisible(h)) { count++; }
            return true;
        }, IntPtr.Zero);
        return count;
    }

    public static void KeepAwake(bool on)
    {
        // ES_CONTINUOUS = 0x80000000, ES_SYSTEM_REQUIRED = 0x00000001
        SetThreadExecutionState(on ? 0x80000001u : 0x80000000u);
    }
}
'@
    }
} catch { }

# ---------------------------------------------------------------------
# 2. 作業スレッド
#    画面が固まらないように、別のRunspaceで動かします。
#    $cfg（設定と進み具合）と $logQ（ログの待ち行列）を画面側と共有します。
# ---------------------------------------------------------------------
$workerBlock = {
    $ErrorActionPreference = 'Stop'
    $ctx = @{ Shell = $null; Storage = $null; Dest = $null }

    function Add-Log([string]$m) {
        $logQ.Enqueue(('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $m))
    }
    function Set-Status([string]$s) { $cfg.Status = $s }
    function Wait-Ms([int]$ms) { Start-Sleep -Milliseconds $ms }

    function Set-KeepAwake([bool]$on) { [MtpFillNative]::KeepAwake($on) }
    function Get-CopyDialogCount {
        try { return [int][MtpFillNative]::CountCopyDialogs() } catch { return 0 }
    }

    # ---- PC側 ----
    function Get-LocalFree([string]$path) {
        try {
            $di = New-Object System.IO.DriveInfo([System.IO.Path]::GetPathRoot($path))
            return [long]$di.AvailableFreeSpace
        } catch { return [long]-1 }
    }

    function New-DummyFile([string]$path, [long]$bytes, [bool]$random) {
        $free = Get-LocalFree $path
        if ($free -ge 0 -and $free -lt ($bytes + 100MB)) {
            throw ('PCの空き容量が足りません（約 {0:N1} GB 必要）。作業フォルダを、空きの多いドライブにしてください。' -f (($bytes + 100MB) / 1GB))
        }
        $bufSize = 4MB
        $buf = New-Object byte[] $bufSize
        $rnd = New-Object System.Random
        $fs = New-Object System.IO.FileStream($path, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 1MB)
        try {
            $left = $bytes
            while ($left -gt 0) {
                if ($cfg.Stop) { throw 'STOP' }
                $n = [int][Math]::Min([long]$bufSize, $left)
                if ($random) { $rnd.NextBytes($buf) }
                $fs.Write($buf, 0, $n)
                $left -= $n
            }
        } finally {
            $fs.Dispose()
        }
    }

    function Remove-Quiet([string]$p) {
        try { Remove-Item -LiteralPath $p -Force -ErrorAction Stop; return $true } catch { return $false }
    }

    # 他のプログラムが、このファイルを開いている間は $false
    function Test-SourceFree([string]$p) {
        try {
            $fs = [System.IO.File]::Open($p, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
            $fs.Dispose()
            return $true
        } catch { return $false }
    }

    # ---- 機器側 ----
    function Initialize-Dest {
        $sh = New-Object -ComObject Shell.Application
        $phone = $null
        foreach ($it in $sh.NameSpace(17).Items()) {
            if ([string]$it.Path -eq [string]$cfg.PhonePath) { $phone = $it; break }
        }
        if ($null -eq $phone) {
            throw '機器が見つかりません。USBの接続と、機器のロック解除を確認してください。'
        }
        $storage = $null
        foreach ($it in $phone.GetFolder.Items()) {
            if ([string]$it.Name -eq [string]$cfg.StorageName) { $storage = $it; break }
        }
        if ($null -eq $storage) {
            throw '機器の保存先が見つかりません。USBを「ファイル転送」にして、ロックを解除してください。'
        }
        $ctx.Shell = $sh
        $ctx.Storage = $storage
        $ctx.Dest = $storage.GetFolder
    }

    # 取れた場合だけ使う（取れなければ -1）
    function Get-FreeBytes {
        try {
            $v = $ctx.Storage.ExtendedProperty('System.FreeSpace')
            if ($null -ne $v) { return [long]$v }
        } catch { }
        return [long]-1
    }

    function Send-ToPhone([string]$path) {
        # 16 = 確認画面を出さずに「はい」にする
        $ctx.Dest.CopyHere($path, 16)
    }

    # 機器側のファイルの大きさ。無ければ -1
    function Get-DestSize([string]$name) {
        try {
            $it = $ctx.Dest.ParseName($name)
            if ($null -eq $it) {
                foreach ($c in $ctx.Dest.Items()) {
                    if ([string]$c.Name -like ($name + '*')) { $it = $c; break }
                }
            }
            if ($null -eq $it) { return [long]-1 }
            $v = $it.ExtendedProperty('System.Size')
            if ($null -eq $v) { $v = $it.Size }
            return [long]$v
        } catch { return [long]-1 }
    }

    function Get-HalfChunk([long]$c) {
        $h = [long][Math]::Floor([double]$c / 2)
        if ($h -lt [long]$cfg.MinBytes) { $h = [long]$cfg.MinBytes }
        return $h
    }

    # コピーが終わるのを待つ。'ok' か 'fail' を返す。
    #  ・Windowsのコピー画面が出ている、またはコピー元を誰かが開いている間は「進行中」
    #  ・進行中でなくなってから、機器側に同じ大きさのファイルがあれば成功
    #  ・何も動きがない状態が IdleLimit 秒続いたら失敗（満タンなど）
    function Wait-Copy([string]$name, [string]$link, [long]$expected) {
        Wait-Ms (2 * [int]$cfg.PollMs)
        $idleStart = $null
        $okCount = 0
        $prev = [long]-2
        while ($true) {
            $dlg = Get-CopyDialogCount
            $busy = -not (Test-SourceFree $link)
            if ($dlg -gt 0 -or $busy) {
                $idleStart = $null
                $okCount = 0
            } else {
                $size = Get-DestSize $name
                if ($size -eq $expected) {
                    $okCount++
                    if ($okCount -ge 2) { return 'ok' }
                } else {
                    $okCount = 0
                    if ($size -gt $prev) {
                        $idleStart = $null
                    } elseif ($null -eq $idleStart) {
                        $idleStart = Get-Date
                    } elseif (((Get-Date) - $idleStart).TotalSeconds -ge [double]$cfg.IdleLimit) {
                        return 'fail'
                    }
                }
                $prev = $size
            }
            Wait-Ms ([int]$cfg.PollMs)
        }
    }

    function Invoke-FillMain {
        $token = Get-Date -Format 'MMddHHmmss'
        $runDir = Join-Path ([string]$cfg.WorkBase) ('mtp_fill_' + $token)
        $links = New-Object System.Collections.ArrayList
        $srcPath = $null
        $srcSize = [long]0
        $chunk = [long]$cfg.SizeBytes
        $n = 0
        $result = ''
        $awake = $false
        try {
            try { Set-KeepAwake $true; $awake = $true } catch { }

            Set-Status '機器に接続しています'
            Initialize-Dest
            $free0 = Get-FreeBytes
            if ($free0 -gt 0) {
                $cfg.Free0 = $free0
                Add-Log ('機器の空き容量: 約 {0:N1} GB' -f ($free0 / 1GB))
            } else {
                Add-Log '機器の空き容量は取得できませんでした。進捗は書き込み合計で表示します。'
            }

            New-Item -ItemType Directory -Path $runDir -Force | Out-Null
            Add-Log ('PCの作業フォルダ: ' + $runDir)

            while ($true) {
                if ($cfg.Stop) { break }

                # 残りの空きがわかるときは、残りより大きいファイルを使わない
                if ([long]$cfg.Free0 -gt 0) {
                    $est = [long]$cfg.Free0 - [long]$cfg.TotalBytes
                    if ($est -lt 0) {
                        Add-Log '空き容量の見積もりがずれていたので、見積もりを使わずに続けます。'
                        $cfg.Free0 = [long]-1
                        $chunk = [long]$cfg.SizeBytes
                    } else {
                        while ($chunk -gt [long]$cfg.MinBytes -and $chunk -gt $est) {
                            $chunk = Get-HalfChunk $chunk
                        }
                    }
                }

                # コピー元のダミーファイル（大きさが変わったときだけ作り直す）
                if ($srcSize -ne $chunk) {
                    foreach ($l in @($links)) { [void](Remove-Quiet $l) }
                    $links.Clear()
                    if ($srcPath) { [void](Remove-Quiet $srcPath) }
                    $srcPath = Join-Path $runDir ('src_{0}.bin' -f $chunk)
                    Set-Status ('ダミーファイルを作っています（{0:N0} MB）' -f ($chunk / 1MB))
                    Add-Log ('ダミーファイルを作ります: {0:N0} MB' -f ($chunk / 1MB))
                    New-DummyFile $srcPath $chunk ([bool]$cfg.Random)
                    $srcSize = $chunk
                }

                # 毎回ちがう名前のハードリンクを作る（中身は同じ1個のファイル）
                $n++
                $name = 'dummy_{0}_{1:D4}' -f $token, $n
                $link = Join-Path $runDir $name
                New-Item -ItemType HardLink -Path $link -Value $srcPath | Out-Null
                [void]$links.Add($link)

                # 前のコピー画面が残っていたら、閉じるまで待つ
                $warned = $false
                while ((Get-CopyDialogCount) -gt 0 -and -not $cfg.Stop) {
                    if (-not $warned) { Add-Log 'Windowsのコピー画面が閉じるのを待っています。'; $warned = $true }
                    Wait-Ms ([int]$cfg.PollMs)
                }
                if ($cfg.Stop) { break }

                Set-Status ('コピー中: {0}（{1:N0} MB）' -f $name, ($chunk / 1MB))
                $t0 = Get-Date
                Send-ToPhone $link
                $r = Wait-Copy $name $link $chunk

                if ($r -eq 'ok') {
                    $sec = ((Get-Date) - $t0).TotalSeconds
                    if ($sec -lt 0.1) { $sec = 0.1 }
                    $cfg.TotalBytes = [long]$cfg.TotalBytes + $chunk
                    $cfg.Count = [int]$cfg.Count + 1
                    $cfg.LastSpeed = [double](($chunk / 1MB) / $sec)
                    Add-Log ('完了: {0}（{1:N0} MB, {2:N0} MB/秒）' -f $name, ($chunk / 1MB), $cfg.LastSpeed)
                    if (Remove-Quiet $link) { $links.Remove($link) }
                } else {
                    Add-Log ('書き込めませんでした: {0}（{1:N0} MB）' -f $name, ($chunk / 1MB))
                    if ($cfg.Stop) { break }
                    # 満タンなのか、接続が切れたのかを区別する。切れていれば、ここでエラーになる
                    Initialize-Dest
                    if ($chunk -le [long]$cfg.MinBytes) {
                        $left = [long]$cfg.Free0 - [long]$cfg.TotalBytes
                        $now = Get-FreeBytes
                        if ($now -ge 0 -and $now -lt $left) { $left = $now }
                        if ([long]$cfg.TotalBytes -gt 0 -and $left -gt 1GB) {
                            $result = 'error'
                            $cfg.Message = ('まだ約 {0:N1} GB 空いているはずですが、書き込めなくなりました。機器のロックと接続を確認してください。' -f ($left / 1GB))
                        } elseif ([long]$cfg.TotalBytes -gt 0) {
                            $result = 'full'
                        } else {
                            $result = 'error'
                            $cfg.Message = '何も書き込めませんでした。機器のロック解除、USBの「ファイル転送」、空き容量を確認してください。'
                        }
                        break
                    }
                    $chunk = Get-HalfChunk $chunk
                    Add-Log ('ファイルを小さくして続けます: {0:N0} MB' -f ($chunk / 1MB))
                }
            }
            if ($result -eq '') { $result = 'stopped' }
        } catch {
            if ($_.Exception.Message -eq 'STOP') {
                $result = 'stopped'
            } else {
                $result = 'error'
                $cfg.Message = $_.Exception.Message
                Add-Log ('エラー: ' + $_.Exception.Message)
            }
        } finally {
            if (Test-Path -LiteralPath $runDir) {
                Set-Status 'PCの一時ファイルを削除しています'
                $removed = $false
                for ($k = 0; $k -lt 20; $k++) {
                    try {
                        Remove-Item -LiteralPath $runDir -Recurse -Force -ErrorAction Stop
                        $removed = $true
                        break
                    } catch {
                        Wait-Ms (2 * [int]$cfg.PollMs)
                    }
                }
                if ($removed) {
                    Add-Log 'PCの一時ファイルを削除しました。'
                } else {
                    Add-Log ('PCの一時ファイルを削除できませんでした。手で消してください: ' + $runDir)
                }
            }
            if ($awake) { try { Set-KeepAwake $false } catch { } }
        }
        $cfg.Result = $result
    }

    #MAIN-START
    try {
        Invoke-FillMain
    } catch {
        $cfg.Result = 'error'
        $cfg.Message = $_.Exception.Message
        Add-Log ('エラー: ' + $_.Exception.Message)
    } finally {
        $cfg.Done = $true
    }
}

# ---------------------------------------------------------------------
# 3. 画面
# ---------------------------------------------------------------------
$script:phones = @()
$script:cfg = $null
$script:ps = $null
$script:rs = $null
$script:async = $null
$script:running = $false
$script:closeAfter = $false
$script:logQ = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'

$form = New-Object System.Windows.Forms.Form
$form.Text = $AppTitle
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.ClientSize = New-Object System.Drawing.Size(640, 620)
$form.MinimumSize = New-Object System.Drawing.Size(600, 560)
$form.Font = New-Object System.Drawing.Font('Yu Gothic UI', 9)

function New-Label([string]$text, [int]$x, [int]$y) {
    $c = New-Object System.Windows.Forms.Label
    $c.Text = $text
    $c.AutoSize = $true
    $c.Location = New-Object System.Drawing.Point($x, $y)
    $form.Controls.Add($c)
    return $c
}
function New-Button([string]$text, [int]$x, [int]$y, [int]$w, [int]$h) {
    $c = New-Object System.Windows.Forms.Button
    $c.Text = $text
    $c.Location = New-Object System.Drawing.Point($x, $y)
    $c.Size = New-Object System.Drawing.Size($w, $h)
    $form.Controls.Add($c)
    return $c
}
function New-Combo([int]$x, [int]$y, [int]$w) {
    $c = New-Object System.Windows.Forms.ComboBox
    $c.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $c.Location = New-Object System.Drawing.Point($x, $y)
    $c.Width = $w
    $form.Controls.Add($c)
    return $c
}

# 機器
[void](New-Label '機器' 16 18)
$cmbPhone = New-Combo 130 14 400
$btnRefresh = New-Button '更新' 540 13 84 28

# 保存先
[void](New-Label '保存先' 16 54)
$cmbStorage = New-Combo 130 50 400
$lblFree = New-Label '' 130 80
$lblFree.ForeColor = [System.Drawing.Color]::Gray

# ファイルの大きさ・中身
[void](New-Label 'ファイルの大きさ' 16 112)
$numSize = New-Object System.Windows.Forms.NumericUpDown
$numSize.Minimum = 1
$numSize.Maximum = 32
$numSize.Value = 4
$numSize.Location = New-Object System.Drawing.Point(130, 108)
$numSize.Width = 70
$form.Controls.Add($numSize)
[void](New-Label 'GB' 206 112)
[void](New-Label '中身' 262 112)
$cmbContent = New-Combo 300 108 170
[void]$cmbContent.Items.Add('ランダム')
[void]$cmbContent.Items.Add('すべてゼロ（作成が速い）')
$cmbContent.SelectedIndex = 0

# 作業フォルダ
[void](New-Label '作業フォルダ' 16 148)
$txtWork = New-Object System.Windows.Forms.TextBox
$txtWork.Location = New-Object System.Drawing.Point(130, 144)
$txtWork.Width = 400
$txtWork.Text = [System.IO.Path]::GetTempPath().TrimEnd('\')
$form.Controls.Add($txtWork)
$btnBrowse = New-Button '参照...' 540 143 84 28
$lblNote = New-Label 'PCの空きは、ダミーファイル1個ぶんだけ使います。終わると自動で消します。' 130 180
$lblNote.ForeColor = [System.Drawing.Color]::Gray

# 開始・停止
$btnStart = New-Button '開始' 16 212 130 38
$btnStop = New-Button '停止（今のファイルが終わったら）' 156 212 260 38
$btnStop.Enabled = $false

# 進み具合
$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Location = New-Object System.Drawing.Point(16, 264)
$bar.Size = New-Object System.Drawing.Size(608, 20)
$bar.Minimum = 0
$bar.Maximum = 100
$bar.Anchor = 'Top,Left,Right'
$form.Controls.Add($bar)
$lblStatus = New-Label '状態: 待機中' 16 292
$lblStats = New-Label '書き込み済み: 0.0 GB（0 個）' 16 314

# ログ
$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$txtLog.BackColor = [System.Drawing.Color]::White
$txtLog.Font = New-Object System.Drawing.Font('MS Gothic', 9)
$txtLog.Location = New-Object System.Drawing.Point(16, 342)
$txtLog.Size = New-Object System.Drawing.Size(608, 262)
$txtLog.Anchor = 'Top,Bottom,Left,Right'
$form.Controls.Add($txtLog)

# ---- 画面まわりの関数 ----
function Write-UiLog([string]$m) {
    $txtLog.AppendText(('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $m) + "`r`n")
}

function Show-Msg([string]$text, [string]$icon = 'Information') {
    [void][System.Windows.Forms.MessageBox]::Show($text, $AppTitle, [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]$icon)
}

function Set-Controls([bool]$idle) {
    $cmbPhone.Enabled = $idle
    $btnRefresh.Enabled = $idle
    $cmbStorage.Enabled = $idle
    $numSize.Enabled = $idle
    $cmbContent.Enabled = $idle
    $txtWork.Enabled = $idle
    $btnBrowse.Enabled = $idle
    $btnStart.Enabled = $idle
    $btnStop.Enabled = -not $idle
}

function Find-PhoneItem([string]$path) {
    $sh = New-Object -ComObject Shell.Application
    foreach ($it in $sh.NameSpace(17).Items()) {
        if ([string]$it.Path -eq $path) { return $it }
    }
    return $null
}

function Update-FreeLabel {
    $lblFree.Text = ''
    if ($script:running) { return }
    if ($cmbPhone.SelectedIndex -lt 0 -or $cmbStorage.SelectedIndex -lt 0) { return }
    try {
        $phone = Find-PhoneItem ([string]$script:phones[$cmbPhone.SelectedIndex].Path)
        if ($null -eq $phone) { return }
        $name = [string]$cmbStorage.SelectedItem
        foreach ($s in $phone.GetFolder.Items()) {
            if ([string]$s.Name -eq $name) {
                $f = $s.ExtendedProperty('System.FreeSpace')
                $t = $s.ExtendedProperty('System.Capacity')
                if ($null -ne $f -and $null -ne $t) {
                    $lblFree.Text = ('空き {0:N1} GB / 全体 {1:N1} GB' -f ([double]$f / 1GB), ([double]$t / 1GB))
                } elseif ($null -ne $f) {
                    $lblFree.Text = ('空き {0:N1} GB' -f ([double]$f / 1GB))
                }
                break
            }
        }
    } catch { }
}

function Update-StorageList {
    $cmbStorage.Items.Clear()
    $lblFree.Text = ''
    $i = $cmbPhone.SelectedIndex
    if ($i -lt 0) { return }
    try {
        $phone = Find-PhoneItem ([string]$script:phones[$i].Path)
        if ($null -ne $phone) {
            $folder = $phone.GetFolder
            if ($null -ne $folder) {
                foreach ($s in $folder.Items()) { [void]$cmbStorage.Items.Add([string]$s.Name) }
            }
        }
    } catch {
        Write-UiLog ('保存先の一覧を取得できませんでした: ' + $_.Exception.Message)
    }
    if ($cmbStorage.Items.Count -gt 0) {
        $cmbStorage.SelectedIndex = 0
    } else {
        Write-UiLog '機器の中身が見えません。機器のロックを解除し、USBを「ファイル転送」にして、「更新」を押してください。'
    }
}

function Update-PhoneList {
    $list = @()
    try {
        $sh = New-Object -ComObject Shell.Application
        foreach ($it in $sh.NameSpace(17).Items()) {
            try {
                $isFs = $true
                try { $isFs = [bool]$it.IsFileSystem } catch { $isFs = $true }
                if ($it.IsFolder -and -not $isFs) {
                    $list += [pscustomobject]@{ Name = [string]$it.Name; Path = [string]$it.Path }
                }
            } catch { }
        }
    } catch {
        Write-UiLog ('機器の一覧を取得できませんでした: ' + $_.Exception.Message)
    }
    $script:phones = $list
    $cmbPhone.Items.Clear()
    foreach ($p in $list) { [void]$cmbPhone.Items.Add($p.Name) }
    if ($cmbPhone.Items.Count -gt 0) {
        $cmbPhone.SelectedIndex = 0
    } else {
        $cmbStorage.Items.Clear()
        Write-UiLog '機器が見つかりません。USBでつないで、機器のロックを解除し、「ファイル転送」にしてから「更新」を押してください。'
    }
}

function Start-Fill {
    if ($script:running) { return }
    if ($cmbPhone.SelectedIndex -lt 0 -or $cmbStorage.SelectedIndex -lt 0) {
        Show-Msg '機器と保存先を選んでください。見つからないときは、機器のロックを解除して、USBを「ファイル転送」にしてから「更新」を押してください。'
        return
    }
    $work = $txtWork.Text.Trim()
    if (-not $work) { Show-Msg '作業フォルダを指定してください。' 'Warning'; return }

    $sizeBytes = [long]$numSize.Value * 1GB
    try {
        $di = New-Object System.IO.DriveInfo([System.IO.Path]::GetPathRoot($work))
        if (@('NTFS', 'ReFS') -notcontains $di.DriveFormat) {
            Show-Msg '作業フォルダは、NTFSのドライブにしてください（ハードリンクを使うため）。' 'Warning'
            return
        }
        if ($di.AvailableFreeSpace -lt ($sizeBytes + 300MB)) {
            Show-Msg ('作業フォルダのドライブの空きが足りません。約 {0:N1} GB 必要です。' -f (($sizeBytes + 300MB) / 1GB)) 'Warning'
            return
        }
    } catch {
        Show-Msg 'この作業フォルダは使えません。PC内のドライブ（C: など）を指定してください。' 'Warning'
        return
    }

    $p = $script:phones[$cmbPhone.SelectedIndex]
    $storageName = [string]$cmbStorage.SelectedItem
    $ask = @(
        ('機器「{0}」の「{1}」を、ダミーファイルで満タンにします。' -f $p.Name, $storageName),
        '機器の既存データは消しません（ファイルを追加するだけです）。',
        '数十分から数時間かかります。PCのスリープは自動で止めます。',
        '',
        '機器は充電しながら、画面のスリープ時間を最長にしておいてください。',
        '',
        '開始しますか？'
    ) -join "`r`n"
    $ans = [System.Windows.Forms.MessageBox]::Show($ask, $AppTitle, [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    $script:logQ = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
    $script:cfg = [hashtable]::Synchronized(@{
        PhonePath   = [string]$p.Path
        StorageName = $storageName
        SizeBytes   = $sizeBytes
        MinBytes    = [long](128MB)
        Random      = ($cmbContent.SelectedIndex -eq 0)
        WorkBase    = $work
        IdleLimit   = 20
        PollMs      = 1000
        Stop        = $false
        Done        = $false
        Result      = ''
        Message     = ''
        Status      = '準備中'
        TotalBytes  = [long]0
        Count       = 0
        Free0       = [long]-1
        LastSpeed   = [double]0
        StartTime   = (Get-Date)
    })

    $script:rs = [runspacefactory]::CreateRunspace()
    $script:rs.ApartmentState = [System.Threading.ApartmentState]::STA
    $script:rs.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
    $script:rs.Open()
    $script:rs.SessionStateProxy.SetVariable('cfg', $script:cfg)
    $script:rs.SessionStateProxy.SetVariable('logQ', $script:logQ)
    $script:ps = [powershell]::Create()
    $script:ps.Runspace = $script:rs
    [void]$script:ps.AddScript($workerBlock.ToString())

    $script:running = $true
    Set-Controls $false
    $lblFree.Text = ''
    Write-UiLog ('開始します: {0} / {1} / {2} GB' -f $p.Name, $storageName, [int]$numSize.Value)
    $script:async = $script:ps.BeginInvoke()
}

function Complete-Fill {
    $timer.Stop()
    $c = $script:cfg
    try {
        foreach ($er in $script:ps.Streams.Error) { $txtLog.AppendText('[内部エラー] ' + $er.ToString() + "`r`n") }
    } catch { }
    try { [void]$script:ps.EndInvoke($script:async) } catch { }
    try { $script:ps.Dispose() } catch { }
    try { $script:rs.Close(); $script:rs.Dispose() } catch { }
    $script:ps = $null
    $script:rs = $null
    $script:async = $null
    $script:running = $false
    Set-Controls $true
    $bar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
    $lblStatus.Text = '状態: 終了'

    $gb = [double]$c.TotalBytes / 1GB
    $next = @(
        '次にやること:',
        '1. 機器の中の「dummy_」で始まるファイルを、全部消す',
        '2. 機器の設定から、もう一度「すべてのデータを消去」で初期化する'
    ) -join "`r`n"
    switch ([string]$c.Result) {
        'full' {
            Write-UiLog ('満タンになりました。合計 {0:N1} GB（{1} 個）' -f $gb, $c.Count)
            Show-Msg (('満タンになりました。合計 {0:N1} GB（{1} 個）を書き込みました。' -f $gb, $c.Count) + "`r`n`r`n" + $next)
        }
        'stopped' {
            Write-UiLog ('停止しました。合計 {0:N1} GB（{1} 個）' -f $gb, $c.Count)
            Show-Msg (('停止しました。ここまでに {0:N1} GB（{1} 個）を書き込みました。' -f $gb, $c.Count) + "`r`n`r`n" + $next)
        }
        default {
            Show-Msg (('エラーで止まりました。' + "`r`n`r`n" + [string]$c.Message)) 'Warning'
        }
    }
    if ($script:closeAfter) { $form.Close(); return }
    $timer.Start()
}

# ---- イベント ----
$btnRefresh.Add_Click({
    try { Update-PhoneList } catch { Write-UiLog ('エラー: ' + $_.Exception.Message) }
})
$cmbPhone.Add_SelectedIndexChanged({
    try { Update-StorageList } catch { Write-UiLog ('エラー: ' + $_.Exception.Message) }
})
$cmbStorage.Add_SelectedIndexChanged({
    try { Update-FreeLabel } catch { }
})
$btnBrowse.Add_Click({
    try {
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = '作業フォルダを選んでください（この中に一時ファイルを作ります）'
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $txtWork.Text = $dlg.SelectedPath }
    } catch { Write-UiLog ('エラー: ' + $_.Exception.Message) }
})
$btnStart.Add_Click({
    try { Start-Fill } catch {
        Write-UiLog ('エラー: ' + $_.Exception.Message)
        if ($script:running -eq $false) { Set-Controls $true }
    }
})
$btnStop.Add_Click({
    if ($null -ne $script:cfg) { $script:cfg.Stop = $true }
    $btnStop.Enabled = $false
    Write-UiLog '停止を受け付けました。今のコピーが終わったら止めます。すぐ止めたいときは、Windowsのコピー画面で「キャンセル」を押してください。'
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({
    try {
        $done = $false
        if ($null -ne $script:async) { $done = $script:async.IsCompleted }

        $line = $null
        while ($script:logQ.TryDequeue([ref]$line)) {
            $txtLog.AppendText($line + "`r`n")
        }

        $c = $script:cfg
        if ($script:running -and $null -ne $c) {
            $el = (Get-Date) - [datetime]$c.StartTime
            $gb = [double]$c.TotalBytes / 1GB
            $avg = 0
            if ($el.TotalSeconds -gt 1) { $avg = ([double]$c.TotalBytes / 1MB) / $el.TotalSeconds }
            $lblStatus.Text = '状態: ' + [string]$c.Status
            $lblStats.Text = ('書き込み済み: {0:N1} GB（{1} 個）　平均 {2:N0} MB/秒　経過 {3:D2}:{4:D2}:{5:D2}' -f $gb, $c.Count, $avg, [int][Math]::Floor($el.TotalHours), $el.Minutes, $el.Seconds)
            if ([long]$c.Free0 -gt 0) {
                if ($bar.Style -ne [System.Windows.Forms.ProgressBarStyle]::Continuous) { $bar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous }
                $pct = [int][Math]::Min(100, [Math]::Floor(100.0 * [double]$c.TotalBytes / [double]$c.Free0))
                $bar.Value = $pct
            } else {
                if ($bar.Style -ne [System.Windows.Forms.ProgressBarStyle]::Marquee) {
                    $bar.Style = [System.Windows.Forms.ProgressBarStyle]::Marquee
                    $bar.MarqueeAnimationSpeed = 30
                }
            }
        }
        if ($done) { Complete-Fill }
    } catch { }
})

$form.Add_Shown({
    Write-UiLog '1. 機器をUSBでつなぎ、ロックを解除して、USBを「ファイル転送」にする'
    Write-UiLog '2. 機器と保存先を選んで「開始」を押す'
    try { Update-PhoneList } catch { Write-UiLog ('エラー: ' + $_.Exception.Message) }
})

$form.Add_FormClosing({
    param($sender, $e)
    if ($script:running) {
        $ans = [System.Windows.Forms.MessageBox]::Show('実行中です。止めてから閉じますか？（PCの一時ファイルは自動で消します）', $AppTitle, [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
            $script:closeAfter = $true
            if ($null -ne $script:cfg) { $script:cfg.Stop = $true }
            $btnStop.Enabled = $false
            Write-UiLog '停止を受け付けました。今のコピーが終わったら、後片付けをして閉じます。'
        }
        $e.Cancel = $true
    }
})

$form.Add_FormClosed({
    try { $timer.Stop(); $timer.Dispose() } catch { }
})

# ---------------------------------------------------------------------
# 4. 起動
# ---------------------------------------------------------------------
try {
    $timer.Start()
    [void]$form.ShowDialog()
} catch {
    $msg = $_.Exception.Message + "`r`n`r`n" + $_.ScriptStackTrace
    try {
        [void][System.Windows.Forms.MessageBox]::Show($msg, $AppTitle, [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    } catch {
        Write-Host $msg
    }
    exit 1
}
