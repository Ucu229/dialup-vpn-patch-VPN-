param(
    [ValidateSet('Menu', 'Status', 'Sync', 'Watch', 'InstallStartup', 'UninstallStartup', 'RenameAscii')]
    [string]$Action = 'Menu'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$ConnRegPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings\Connections'
$ConnSubKey  = 'Software\Microsoft\Windows\CurrentVersion\Internet Settings\Connections'
$UserPbk     = Join-Path $env:APPDATA 'Microsoft\Network\Connections\Pbk\rasphone.pbk'
$AllUserPbk  = Join-Path $env:ProgramData 'Microsoft\Network\Connections\Pbk\rasphone.pbk'
$BackupDir   = Join-Path $PSScriptRoot 'backups'
$StartupDir  = [Environment]::GetFolderPath('Startup')
$StartupVbs  = Join-Path $StartupDir 'DialupVpnProxyGuard.vbs'

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class DialupPatchNative
{
    private const int INTERNET_OPTION_SETTINGS_CHANGED = 39;
    private const int INTERNET_OPTION_REFRESH = 37;

    private static readonly IntPtr HKEY_CURRENT_USER = (IntPtr)unchecked((int)0x80000001);
    private const int KEY_NOTIFY = 0x0010;
    private const int REG_NOTIFY_CHANGE_LAST_SET = 0x00000004;

    [DllImport("wininet.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern int RegOpenKeyEx(IntPtr hKey, string lpSubKey, int ulOptions, int samDesired, out IntPtr phkResult);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern int RegNotifyChangeKeyValue(IntPtr hKey, bool bWatchSubtree, int dwNotifyFilter, IntPtr hEvent, bool fAsynchronous);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern int RegCloseKey(IntPtr hKey);

    public static void RefreshWinInet()
    {
        InternetSetOption(IntPtr.Zero, INTERNET_OPTION_SETTINGS_CHANGED, IntPtr.Zero, 0);
        InternetSetOption(IntPtr.Zero, INTERNET_OPTION_REFRESH, IntPtr.Zero, 0);
    }

    public static int WaitForRegChange(string subKey)
    {
        IntPtr hKey;
        int rc = RegOpenKeyEx(HKEY_CURRENT_USER, subKey, 0, KEY_NOTIFY, out hKey);
        if (rc != 0) return rc;
        try
        {
            return RegNotifyChangeKeyValue(hKey, false, REG_NOTIFY_CHANGE_LAST_SET, IntPtr.Zero, false);
        }
        finally
        {
            RegCloseKey(hKey);
        }
    }
}
"@

function Get-DialupEntryNames {
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($pbk in @($UserPbk, $AllUserPbk)) {
        if (Test-Path -LiteralPath $pbk) {
            $text = [System.IO.File]::ReadAllText($pbk, [System.Text.Encoding]::UTF8)
            foreach ($m in [regex]::Matches($text, '(?m)^\[([^\r\n]+)\]\r?$')) {
                $entry = $m.Groups[1].Value.Trim()
                if ($entry -and -not $names.Contains($entry)) {
                    $names.Add($entry)
                }
            }
        }
    }
    return $names.ToArray()
}

function Get-MojibakeVariants([string[]]$RealNames) {
    $variants = New-Object System.Collections.Generic.HashSet[string]
    try {
        $gbk = [System.Text.Encoding]::GetEncoding(936)
        foreach ($n in $RealNames) {
            $utf8Bytes = [System.Text.Encoding]::UTF8.GetBytes($n)
            $garbled = $gbk.GetString($utf8Bytes)
            if ($garbled -ne $n) {
                [void]$variants.Add($garbled)
            }
        }
    } catch { }
    return $variants
}

function Get-ProxySummary([byte[]]$Bytes) {
    if (-not $Bytes -or $Bytes.Length -lt 16) {
        return '未配置 / 数据无效'
    }
    $flag = $Bytes[8]
    $enabled = (($flag -band 0x02) -ne 0)
    $pac     = (($flag -band 0x04) -ne 0)
    $len     = [BitConverter]::ToInt32($Bytes, 12)
    $server  = ''
    if ($len -gt 0 -and (16 + $len) -le $Bytes.Length) {
        $server = [System.Text.Encoding]::ASCII.GetString($Bytes, 16, $len)
    }
    $state = if ($enabled) { '已启用代理' } elseif ($pac) { 'PAC 自动代理' } else { '直连 (未启用代理)' }
    if ($server) {
        return "$state | Flag=0x$($flag.ToString('X2')) | $server"
    }
    return "$state | Flag=0x$($flag.ToString('X2'))"
}

function Compare-ByteArrays([byte[]]$A, [byte[]]$B) {
    if ($null -eq $A -and $null -eq $B) { return $true }
    if ($null -eq $A -or $null -eq $B) { return $false }
    if ($A.Length -ne $B.Length) { return $false }
    for ($i = 0; $i -lt $A.Length; $i++) {
        if ($A[$i] -ne $B[$i]) { return $false }
    }
    return $true
}

function Backup-ConnectionsRegistry {
    if (-not (Test-Path -LiteralPath $BackupDir)) {
        New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
    }
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $regFile = Join-Path $BackupDir "Connections_$stamp.reg"
    & reg.exe export "HKCU\$ConnSubKey" $regFile /y | Out-Null
    return $regFile
}

function Get-WatcherProcesses {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*DialupVpnPatch.ps1*' -and $_.CommandLine -like '*-Action Watch*' }
}

function Show-Status {
    Write-Host ''
    Write-Host '================ 拨号 VPN 代理状态诊断 ================' -ForegroundColor Cyan

    $dialups = Get-DialupEntryNames
    Write-Host ("检测到的拨号连接 ({0}): {1}" -f $dialups.Count, ($(if ($dialups.Count -gt 0) { $dialups -join ', ' } else { '无' })))

    $key = Get-Item -Path $ConnRegPath -ErrorAction SilentlyContinue
    if (-not $key) {
        Write-Host '注册表 Connections 项不存在。' -ForegroundColor Yellow
        return
    }

    $defBytes = $key.GetValue('DefaultConnectionSettings')
    Write-Host ("LAN 默认代理 (DefaultConnectionSettings): {0}" -f (Get-ProxySummary $defBytes)) -ForegroundColor Green

    $mojibakeSet = Get-MojibakeVariants $dialups
    foreach ($d in $dialups) {
        $dBytes = $key.GetValue($d)
        if ($null -eq $dBytes) {
            Write-Host ("拨号连接 [{0}]: 缺失 (未同步 -> 拨号后 VPN/代理将失效!)" -f $d) -ForegroundColor Red
        } else {
            $same = Compare-ByteArrays $defBytes $dBytes
            $color = if ($same) { 'Green' } else { 'Yellow' }
            $syncTag = if ($same) { '[已同步]' } else { '[与LAN不一致]' }
            Write-Host ("拨号连接 [{0}]: {1} {2}" -f $d, $syncTag, (Get-ProxySummary $dBytes)) -ForegroundColor $color
        }
    }

    $garbage = @()
    foreach ($valName in $key.GetValueNames()) {
        if ($valName -in @('DefaultConnectionSettings', 'SavedLegacySettings')) { continue }
        if ($valName -in $dialups) { continue }
        if ($mojibakeSet.Contains($valName) -or $valName -match '锟斤拷') {
            $garbage += $valName
        }
    }
    if ($garbage.Count -gt 0) {
        Write-Host ("检测到编码乱码残留项 ({0}): {1}" -f $garbage.Count, ($garbage -join ', ')) -ForegroundColor Yellow
    } else {
        Write-Host '未检测到编码乱码残留项。' -ForegroundColor DarkGray
    }

    $watchers = @(Get-WatcherProcesses)
    $startupInstalled = Test-Path -LiteralPath $StartupVbs
    Write-Host ("后台自动同步守护: {0} | 开机自启: {1}" -f ($(if ($watchers.Count -gt 0) { "运行中 (PID: $($watchers.ProcessId -join ','))" } else { '未运行' }), $(if ($startupInstalled) { '已启用' } else { '未启用' })))
    Write-Host '=======================================================' -ForegroundColor Cyan
    Write-Host ''
}

function Sync-DialupProxy {
    param(
        [switch]$Quiet,
        [switch]$CreateBackup
    )

    $dialups = Get-DialupEntryNames
    if ($dialups.Count -eq 0) {
        if (-not $Quiet) { Write-Host '未在 rasphone.pbk 中找到拨号连接，跳过同步。' -ForegroundColor Yellow }
        return $false
    }

    $key = Get-Item -Path $ConnRegPath -ErrorAction SilentlyContinue
    if (-not $key) {
        if (-not $Quiet) { Write-Host '未找到 Internet Settings\Connections 注册表项。' -ForegroundColor Red }
        return $false
    }

    $defBytes = $key.GetValue('DefaultConnectionSettings')
    if (-not $defBytes) {
        if (-not $Quiet) { Write-Host 'DefaultConnectionSettings 为空，无法同步。' -ForegroundColor Yellow }
        return $false
    }

    $mojibakeSet = Get-MojibakeVariants $dialups
    $needWrite = $false
    $garbageToRemove = @()

    foreach ($d in $dialups) {
        $cur = $key.GetValue($d)
        if (-not (Compare-ByteArrays $defBytes $cur)) {
            $needWrite = $true
        }
    }
    foreach ($valName in $key.GetValueNames()) {
        if ($valName -in @('DefaultConnectionSettings', 'SavedLegacySettings')) { continue }
        if ($valName -in $dialups) { continue }
        if ($mojibakeSet.Contains($valName) -or $valName -match '锟斤拷') {
            $garbageToRemove += $valName
        }
    }

    if (-not $needWrite -and $garbageToRemove.Count -eq 0) {
        if (-not $Quiet) { Write-Host '拨号连接代理已与 LAN 完全一致，无需修改。' -ForegroundColor Green }
        return $false
    }

    if ($CreateBackup) {
        $bk = Backup-ConnectionsRegistry
        if (-not $Quiet) { Write-Host "已备份原注册表到: $bk" -ForegroundColor DarkGray }
    }

    foreach ($d in $dialups) {
        Set-ItemProperty -Path $ConnRegPath -Name $d -Value ([byte[]]$defBytes) -Type Binary
        if (-not $Quiet) {
            Write-Host ("已同步代理设置 -> 拨号连接 [{0}] ({1})" -f $d, (Get-ProxySummary $defBytes)) -ForegroundColor Green
        }
    }

    foreach ($g in $garbageToRemove) {
        Remove-ItemProperty -Path $ConnRegPath -Name $g -ErrorAction SilentlyContinue
        if (-not $Quiet) {
            Write-Host ("已清理乱码残留项: {0}" -f $g) -ForegroundColor DarkYellow
        }
    }

    [DialupPatchNative]::RefreshWinInet()
    if (-not $Quiet) {
        Write-Host '已通知 Windows (WinINET) 立即刷新代理设置！' -ForegroundColor Cyan
    }
    return $true
}

function Start-ProxyWatcher {
    # 首次启动先同步一次
    [void](Sync-DialupProxy -Quiet)
    while ($true) {
        $rc = [DialupPatchNative]::WaitForRegChange($ConnSubKey)
        if ($rc -ne 0) {
            Start-Sleep -Seconds 3
            continue
        }
        Start-Sleep -Milliseconds 350
        try {
            [void](Sync-DialupProxy -Quiet)
        } catch {
            Start-Sleep -Seconds 1
        }
    }
}

function Install-StartupGuard {
    # 先停掉旧的守护进程
    Get-WatcherProcesses | ForEach-Object {
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
    }

    $scriptPath = $PSCommandPath.Replace('"', '""')
    $vbsContent = @"
Set WshShell = CreateObject("WScript.Shell")
WshShell.Run "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File ""$scriptPath"" -Action Watch", 0, False
"@
    [System.IO.File]::WriteAllText($StartupVbs, $vbsContent, [System.Text.Encoding]::Default)

    # 立即先执行一次带备份的同步
    [void](Sync-DialupProxy -CreateBackup)

    # 启动后台隐藏守护进程
    Start-Process -FilePath 'wscript.exe' -ArgumentList "`"$StartupVbs`"" -WindowStyle Hidden
    Start-Sleep -Milliseconds 800

    Write-Host ''
    Write-Host '后台自动同步守护已安装并启动！' -ForegroundColor Green
    Write-Host "开机自启脚本: $StartupVbs" -ForegroundColor DarkGray
    Write-Host '此后无论何时开关 VPN，拨号连接都会在 1 秒内自动同步代理，几乎零 CPU 占用。' -ForegroundColor Cyan
}

function Uninstall-StartupGuard {
    $procs = @(Get-WatcherProcesses)
    foreach ($p in $procs) {
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $StartupVbs) {
        Remove-Item -LiteralPath $StartupVbs -Force
    }
    Write-Host ("已停止后台守护 ({0} 个进程) 并移除开机自启。" -f $procs.Count) -ForegroundColor Yellow
}

function Rename-DialupToAscii {
    if (-not (Test-Path -LiteralPath $UserPbk)) {
        Write-Host "未找到用户拨号配置: $UserPbk" -ForegroundColor Red
        return
    }
    $dialups = Get-DialupEntryNames
    $nonAscii = @($dialups | Where-Object { $_ -match '[^\x20-\x7E]' })
    if ($nonAscii.Count -eq 0) {
        Write-Host '所有拨号连接名称均已是纯英文，无需重命名。' -ForegroundColor Green
        return
    }
    if (-not (Test-Path -LiteralPath $BackupDir)) {
        New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
    }
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $pbkBackup = Join-Path $BackupDir "rasphone_$stamp.pbk"
    Copy-Item -LiteralPath $UserPbk -Destination $pbkBackup -Force
    Write-Host "已备份 rasphone.pbk 到: $pbkBackup" -ForegroundColor DarkGray

    $text = [System.IO.File]::ReadAllText($UserPbk, [System.Text.Encoding]::UTF8)
    $idx = 1
    foreach ($oldName in $nonAscii) {
        $newName = if ($idx -eq 1) { 'Broadband' } else { "Broadband$idx" }
        $idx++
        $text = $text -replace ("(?m)^\[" + [regex]::Escape($oldName) + "\](\r?)$"), "[$newName]`$1"
        Write-Host ("已重命名拨号连接: [{0}] -> [{1}]" -f $oldName, $newName) -ForegroundColor Green
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($UserPbk, $text, $utf8NoBom)
    [void](Sync-DialupProxy -CreateBackup)
    Write-Host '提示：若当前已拨号，请断开重连一次使新名称生效。' -ForegroundColor Cyan
}

switch ($Action) {
    'Status'           { Show-Status }
    'Sync'             { [void](Sync-DialupProxy -CreateBackup); Show-Status }
    'Watch'            { Start-ProxyWatcher }
    'InstallStartup'   { Install-StartupGuard; Show-Status }
    'UninstallStartup' { Uninstall-StartupGuard; Show-Status }
    'RenameAscii'      { Rename-DialupToAscii; Show-Status }
    'Menu' {
        while ($true) {
            Show-Status
            Write-Host '请选择操作:' -ForegroundColor White
            Write-Host '  [1] 立即修复并同步一次 (同步当前代理到拨号连接 + 清理乱码)'
            Write-Host '  [2] 安装后台自动同步守护 (推荐：开关 VPN 时自动同步，开机自启)'
            Write-Host '  [3] 卸载后台自动同步守护'
            Write-Host '  [4] 可选治本：将中文拨号名改为纯英文 Broadband (自动备份)'
            Write-Host '  [5] 刷新状态'
            Write-Host '  [0] 退出'
            Write-Host ''
            $choice = Read-Host '输入编号'
            switch ($choice) {
                '1' { [void](Sync-DialupProxy -CreateBackup) }
                '2' { Install-StartupGuard }
                '3' { Uninstall-StartupGuard }
                '4' { Rename-DialupToAscii }
                '5' { }
                '0' { break }
                default { Write-Host '无效选项，请重新输入。' -ForegroundColor Yellow }
            }
            if ($choice -eq '0') { break }
        }
    }
}
