# 停止在背景執行的資料共享
$procs = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object { $_.CommandLine -like '*DataShare.ps1*' -and $_.ProcessId -ne $PID }
if ($procs) {
    $procs | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Write-Host '資料共享已停止。' -ForegroundColor Green
} else {
    Write-Host '資料共享目前沒有在執行。'
}
Start-Sleep -Seconds 2
