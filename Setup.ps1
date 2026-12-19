# 資料共享：首次設定（每台電腦做一次）
param([switch]$FirewallOnly)

$Root = $PSScriptRoot
$ConfigPath = Join-Path $Root 'config.json'
$port = 8765; $disc = 8766
if (Test-Path $ConfigPath) {
    try {
        $c = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($c.port) { $port = [int]$c.port }
        if ($c.discoveryPort) { $disc = [int]$c.discoveryPort }
    } catch {}
}

if ($FirewallOnly) {
    # 以系統管理員身分執行：開放區域網路內的連線
    Write-Host '正在設定 Windows 防火牆…'
    Get-NetFirewallRule -DisplayName 'DataShare*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    New-NetFirewallRule -DisplayName 'DataShare 資料共享 (TCP)' -Direction Inbound -Protocol TCP -LocalPort $port -Action Allow -Profile Any -RemoteAddress LocalSubnet | Out-Null
    New-NetFirewallRule -DisplayName 'DataShare 資料共享 (UDP)' -Direction Inbound -Protocol UDP -LocalPort $disc -Action Allow -Profile Any -RemoteAddress LocalSubnet | Out-Null
    # 如果以前在防火牆提示中按了「取消」，Windows 會建立封鎖 PowerShell 的規則，這裡把它移除
    $blocks = Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue |
        Where-Object { $_.Program -like '*\powershell.exe' } |
        Get-NetFirewallRule -ErrorAction SilentlyContinue |
        Where-Object { $_.Direction -eq 'Inbound' -and $_.Action -eq 'Block' }
    if ($blocks) { $blocks | Remove-NetFirewallRule; Write-Host '已移除封鎖 PowerShell 的舊防火牆規則。' }
    Write-Host '防火牆設定完成（只允許同一個區域網路的電腦連線）。' -ForegroundColor Green
    Start-Sleep -Seconds 2
    return
}

Write-Host '=== 資料共享：首次設定 ===' -ForegroundColor Cyan
Write-Host ''

# 1. 防火牆（需要系統管理員，會跳出 Windows 確認視窗）
Write-Host '[1/3] 設定防火牆，讓其他電腦連得進來（會跳出「是否允許變更」視窗，請按「是」）'
try {
    $p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'), '-FirewallOnly')
    Write-Host '      完成' -ForegroundColor Green
} catch {
    Write-Host '      略過了防火牆設定。其他電腦可能連不到這台；之後可以再執行一次首次設定。' -ForegroundColor Yellow
}

# 不會開黑色視窗的啟動方式：conhost --headless 執行 PowerShell
$ps1 = Join-Path $Root 'DataShare.ps1'
$conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$baseArgs = '--headless "' + $psExe + '" -NoProfile -STA -ExecutionPolicy Bypass -File "' + $ps1 + '"'
$sh = New-Object -ComObject WScript.Shell
function New-Shortcut([string]$path, [string]$extraArgs) {
    $lnk = $sh.CreateShortcut($path)
    $lnk.TargetPath = $conhost
    $lnk.Arguments = $baseArgs + $extraArgs
    $lnk.WorkingDirectory = $Root
    $lnk.IconLocation = (Join-Path $env:SystemRoot 'System32\shell32.dll') + ',4'
    $lnk.Description = '資料共享'
    $lnk.Save()
}

# 2. 桌面捷徑
Write-Host '[2/3] 在桌面建立「資料共享」捷徑（點它就會啟動，已啟動時會打開網頁）'
$desktop = [Environment]::GetFolderPath('Desktop')
$oldUrl = Join-Path $desktop '資料共享.url'
if (Test-Path $oldUrl) { Remove-Item $oldUrl -Force }
New-Shortcut (Join-Path $desktop '資料共享.lnk') ''
Write-Host '      完成' -ForegroundColor Green

# 3. 開機自動執行
$startup = [Environment]::GetFolderPath('Startup')
$lnkPath = Join-Path $startup '資料共享.lnk'
$ans = Read-Host '[3/3] 要不要開機時自動執行資料共享？(Y/N，建議 Y)'
if ($ans -match '^[Yy]') {
    New-Shortcut $lnkPath ' -NoBrowser'
    Write-Host '      已設定：開機後會常駐在右下角工作列。' -ForegroundColor Green
} else {
    if (Test-Path $lnkPath) { Remove-Item $lnkPath -Force }
    Write-Host '      不自動執行。要用時請點桌面的「資料共享」。'
}

Write-Host ''
Write-Host '設定完成！資料共享會在右下角工作列常駐，這個視窗可以關掉了。' -ForegroundColor Cyan
Start-Process -FilePath $conhost -ArgumentList $baseArgs -WorkingDirectory $Root
Start-Sleep -Seconds 3
