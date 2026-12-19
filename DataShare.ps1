# 區網資料共享 DataShare
# 每台電腦執行一份。把檔案丟進「共享資料夾」，其他電腦在網頁上就看得到、點一下就下載到「收到的檔案」。
# 相容 Windows PowerShell 5.1（Windows 10/11 內建），不需安裝任何東西。

param(
    [switch]$NoBrowser,          # 開機自動執行時使用：不自動開網頁
    [string]$Root = $PSScriptRoot # 程式所在資料夾
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

# 工作列圖示需要 Windows Forms（只在 Windows 上有）
$HasGui = $false
try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    Add-Type -AssemblyName Microsoft.VisualBasic
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $HasGui = $true
} catch {}
function Show-Error([string]$msg) {
    Write-Host $msg -ForegroundColor Red
    if ($HasGui) { [void][System.Windows.Forms.MessageBox]::Show($msg, '資料共享', 'OK', 'Error') }
}

$Version = '1.1'
$ConfigPath = Join-Path $Root 'config.json'

# ---------- 設定 ----------
if (-not (Test-Path $ConfigPath)) {
    $pw = ''
    if ($HasGui) {
        $pw = [Microsoft.VisualBasic.Interaction]::InputBox("第一次使用，只需要設定一件事：`n`n請輸入「房間密碼」。三台電腦要輸入一樣的密碼，才能互相看到檔案。", '資料共享：第一次設定', '')
        if ([string]::IsNullOrWhiteSpace($pw)) { Show-Error '沒有輸入房間密碼，資料共享沒有啟動。下次啟動時會再問一次。'; return }
    } else {
        while ([string]::IsNullOrWhiteSpace($pw)) { $pw = Read-Host '房間密碼' }
    }
    $cfg = [ordered]@{
        name          = ''   # 空白 = 自動使用電腦名稱
        password      = $pw.Trim()
        port          = 8765
        discoveryPort = 8766
        sharedFolder  = '共享資料夾'
        receiveFolder = '收到的檔案'
        manualPeers   = @()
        autoDownload  = $true
    }
    ($cfg | ConvertTo-Json) | Set-Content -Path $ConfigPath -Encoding UTF8
}
$cfg = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$myName = [string]$cfg.name
if ([string]::IsNullOrWhiteSpace($myName)) { $myName = $env:COMPUTERNAME }
if ([string]::IsNullOrWhiteSpace($myName)) { $myName = [System.Net.Dns]::GetHostName() }

function Resolve-Dir([string]$p) {
    if ([System.IO.Path]::IsPathRooted($p)) { $d = $p } else { $d = Join-Path $Root $p }
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d | Out-Null }
    return (Resolve-Path $d).ProviderPath
}

function Get-Sha256Hex([string]$s) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $b = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($s))
    return (($b | ForEach-Object { $_.ToString('x2') }) -join '')
}

$state = [hashtable]::Synchronized(@{})
$state.version    = $Version
$state.id         = [guid]::NewGuid().ToString('N').Substring(0, 12)
$state.name       = $myName
$state.port       = [int]$cfg.port
$state.discPort   = [int]$cfg.discoveryPort
$state.shared     = Resolve-Dir ([string]$cfg.sharedFolder)
$state.received   = Resolve-Dir ([string]$cfg.receiveFolder)
$state.keyHash    = Get-Sha256Hex ('DataShare-key:' + [string]$cfg.password)
$state.room       = (Get-Sha256Hex ('DataShare-room:' + $state.keyHash)).Substring(0, 10)
$state.peers      = [hashtable]::Synchronized(@{})
$state.jobs       = [hashtable]::Synchronized(@{})
$state.bg         = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$state.manual     = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$state.configPath = $ConfigPath
# 自動下載：預設開啟。已下載過的檔案記在 downloaded.json，刪掉收到的檔案也不會再抓一次
$state.auto       = $true
if ($cfg.PSObject.Properties['autoDownload'] -and $cfg.autoDownload -eq $false) { $state.auto = $false }
$state.indexPath  = Join-Path $Root ('downloaded-' + $env:COMPUTERNAME + '.json')   # 每台各自一份，複製資料夾到別台也不會互相影響
$state.index      = [hashtable]::Synchronized(@{})
$state.indexDirty = $false
$state.stable     = [hashtable]::Synchronized(@{})
$state.failed     = [hashtable]::Synchronized(@{})
if (Test-Path $state.indexPath) {
    try { foreach ($k in @(Get-Content $state.indexPath -Raw -Encoding UTF8 | ConvertFrom-Json)) { if ($k) { $state.index[[string]$k] = $true } } } catch {}
}
foreach ($m in @($cfg.manualPeers)) { if ($m) { [void]$state.manual.Add([string]$m) } }

$LocalUrl = "http://127.0.0.1:$($state.port)/"

# ---------- 啟動伺服器（只允許一份在執行） ----------
$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $state.port)
try { $listener.Start() } catch {
    Write-Host "資料共享已經在執行中（或連接埠 $($state.port) 被占用），直接打開網頁。" -ForegroundColor Yellow
    if (-not $NoBrowser) { Start-Process $LocalUrl }
    return
}

$udp = New-Object System.Net.Sockets.UdpClient
$udp.Client.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::Socket, [System.Net.Sockets.SocketOptionName]::ReuseAddress, $true)
try { $udp.Client.Bind((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, $state.discPort))) } catch {
    $listener.Stop()
    Show-Error "資料共享無法啟動：連接埠 $($state.discPort) 被其他程式占用。"
    return
}
$udp.EnableBroadcast = $true

# ---------- 網頁 ----------
$state.html = @'
<!DOCTYPE html>
<html lang="zh-Hant"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>資料共享</title>
<style>
:root{--bg:#f6f7f9;--card:#fff;--line:#e3e6ea;--text:#1d2329;--muted:#6b7480;--accent:#2563eb;--ok:#15803d;--warn:#b45309}
*{box-sizing:border-box}body{margin:0;font-family:"Microsoft JhengHei","PingFang TC",system-ui,sans-serif;background:var(--bg);color:var(--text)}
header{background:var(--card);border-bottom:1px solid var(--line);padding:14px 22px;display:flex;align-items:center;gap:14px;flex-wrap:wrap}
h1{font-size:20px;margin:0}.me{color:var(--muted);font-size:14px}
.btn{border:1px solid var(--line);background:var(--card);border-radius:8px;padding:7px 12px;font-size:14px;cursor:pointer;color:var(--text)}
.btn:hover{border-color:var(--accent);color:var(--accent)}.btn.primary{background:var(--accent);color:#fff;border-color:var(--accent)}
.btn.small{padding:4px 10px;font-size:13px}.btn:disabled{opacity:.5;cursor:default}
main{max-width:980px;margin:20px auto;padding:0 16px}
.card{background:var(--card);border:1px solid var(--line);border-radius:12px;margin-bottom:18px;overflow:hidden}
.card h2{font-size:16px;margin:0;padding:12px 16px;border-bottom:1px solid var(--line);display:flex;align-items:center;gap:10px}
.dot{width:10px;height:10px;border-radius:50%;background:var(--ok);display:inline-block}.dot.off{background:#c0c6cf}.dot.bad{background:var(--warn)}
.sub{color:var(--muted);font-weight:normal;font-size:13px}.grow{flex:1}
table{width:100%;border-collapse:collapse;font-size:14px}td{padding:8px 16px;border-bottom:1px solid var(--line)}tr:last-child td{border-bottom:0}
td.size,td.time{color:var(--muted);white-space:nowrap;width:1%}td.act{width:1%;white-space:nowrap;text-align:right}
.empty{padding:14px 16px;color:var(--muted);font-size:14px}
.tag{font-size:12px;border-radius:6px;padding:2px 7px;margin-left:6px}.tag.new{background:#dbeafe;color:var(--accent)}.tag.have{background:#dcfce7;color:var(--ok)}
.bar{height:6px;background:var(--line);border-radius:3px;overflow:hidden;width:120px;display:inline-block;vertical-align:middle}.bar i{display:block;height:100%;background:var(--accent)}
.auto{font-size:14px;display:flex;align-items:center;gap:6px;cursor:pointer;user-select:none}.auto input{width:18px;height:18px}
.hint{color:var(--muted);font-size:13px;padding:0 4px 10px}
#jobs td{font-size:13px}input{border:1px solid var(--line);border-radius:8px;padding:7px 10px;font-size:14px}
</style></head><body>
<header><h1>📂 資料共享</h1><span class="me" id="me"></span><span class="grow"></span>
<label class="auto"><input type="checkbox" id="auto"> 自動下載新檔案</label>
<button class="btn" id="openShared">打開我的共享資料夾</button><button class="btn" id="openRecv">打開收到的檔案</button></header>
<main>
<div class="hint" id="hint"></div>
<div id="jobsCard" class="card" style="display:none"><h2>下載中</h2><table id="jobs"></table></div>
<div id="peers"></div>
<div class="card"><h2>我的共享資料夾 <span class="sub" id="mycount"></span></h2><div id="mine"></div></div>
<div class="card"><h2>資料夾位置</h2><table>
<tr><td>共享資料夾</td><td class="sub" id="pShared"></td><td class="act"><button class="btn small" id="chShared">更換…</button></td></tr>
<tr><td>收到的檔案</td><td class="sub" id="pRecv"></td><td class="act"><button class="btn small" id="chRecv">更換…</button></td></tr>
</table><div class="empty" id="chMsg" style="display:none"></div></div>
<div class="card"><h2>找不到其他電腦？</h2>
<div class="empty">三台要連同一台路由器／Wi-Fi，房間密碼要一樣，並執行過一次「首次設定」。也可以直接輸入對方的 IP：
<input id="ip" placeholder="例如 192.168.1.23"> <button class="btn small" id="addIp">加入</button>
<div id="myips" style="margin-top:6px"></div></div></div>
</main>
<script>
const $=id=>document.getElementById(id);
const seen=new Map(); let first=true;
function fmtSize(n){if(n<1024)return n+' B';const u=['KB','MB','GB','TB'];let i=-1;do{n/=1024;i++}while(n>=1024&&i<3);return n.toFixed(n<10?1:0)+' '+u[i]}
function fmtTime(t){const d=new Date(t);return d.toLocaleDateString()+' '+d.toLocaleTimeString([], {hour:'2-digit',minute:'2-digit'})}
function el(tag,cls,text){const e=document.createElement(tag);if(cls)e.className=cls;if(text!=null)e.textContent=text;return e}
function fileTable(files,peer){
  if(!files.length)return el('div','empty','（目前沒有檔案）');
  const t=el('table');
  for(const f of files){
    const tr=el('tr');const td=el('td',null,f.path);
    if(peer){const key=peer.id+'|'+f.path+'|'+f.size+'|'+f.mtime;
      if(f.have)td.appendChild(el('span','tag have','已下載'));
      else if(!first&&!seen.has(key))td.appendChild(el('span','tag new','新'));
      seen.set(key,1);}
    tr.appendChild(td);tr.appendChild(el('td','size',fmtSize(f.size)));tr.appendChild(el('td','time',fmtTime(f.mtime)));
    const a=el('td','act');
    if(peer){const b=el('button','btn small'+(f.have?'':' primary'),f.have?'再下載':'下載');
      b.addEventListener('click',()=>download(peer.id,f,b));a.appendChild(b);}
    tr.appendChild(a);t.appendChild(tr);}
  return t;}
async function download(peer,f,b){b.disabled=true;
  await fetch('/api/download?peer='+encodeURIComponent(peer)+'&path='+encodeURIComponent(f.path)+'&size='+f.size+'&mtime='+f.mtime,{method:'POST'});
  pollJobs();}
async function refresh(){
  try{const r=await fetch('/api/all');const d=await r.json();
  $('me').textContent='這台：'+d.self.name+'　IP：'+d.self.ips.join('、');
  $('myips').textContent='這台電腦的 IP：'+d.self.ips.join('、');
  $('mycount').textContent=d.self.files.length+' 個檔案';
  $('auto').checked=d.self.auto;
  $('hint').textContent=d.self.auto?'把檔案丟進「共享資料夾」，其他電腦會自動下載到它們的「收到的檔案」。':'把檔案丟進「共享資料夾」，其他電腦就會在這裡看到。點「下載」會存到你的「收到的檔案」。';
  if(d.self.auto&&d.peers.some(p=>p.status==='ok'&&p.files.some(f=>!f.have)))setTimeout(pollJobs,1500);
  $('pShared').textContent=d.self.shared;$('pRecv').textContent=d.self.received;
  $('mine').replaceChildren(fileTable(d.self.files,null));
  const box=el('div');
  if(!d.peers.length){const c=el('div','card');const h=el('h2');h.append(el('span','dot off'),'還沒找到其他電腦');c.append(h,el('div','empty','其他電腦開啟資料共享後，幾秒內會自動出現在這裡。'));box.append(c);}
  for(const p of d.peers){const c=el('div','card');const h=el('h2');
    const dot=el('span','dot'+(p.status==='ok'?'':(p.status==='wrongkey'?' bad':' off')));
    h.append(dot,p.name,el('span','sub',p.ip));
    if(p.status==='ok')h.append(el('span','sub',p.files.length+' 個檔案'));
    c.append(h);
    if(p.status==='ok')c.append(fileTable(p.files,p));
    else if(p.status==='wrongkey')c.append(el('div','empty','這台的房間密碼和你不一樣，請把兩台的密碼改成相同（config.json）。'));
    else c.append(el('div','empty','連不上：'+(p.error||'離線')));
    box.append(c);}
  $('peers').replaceChildren(box);first=false;}catch(e){$('me').textContent='（程式沒有在執行）';}
}
let jobTimer=null;
async function pollJobs(){
  const r=await fetch('/api/jobs');const jobs=await r.json();
  const t=$('jobs');t.replaceChildren();let active=false;
  for(const j of jobs){const tr=el('tr');tr.append(el('td',null,j.path),el('td','sub',j.peer+(j.auto?'（自動）':'')));
    const s=el('td','act');
    if(j.state==='running'){active=true;const bar=el('span','bar');const i=el('i');i.style.width=(j.total>0?Math.floor(j.done*100/j.total):0)+'%';bar.append(i);s.append(bar,' '+fmtSize(j.done)+(j.total>0?' / '+fmtSize(j.total):''));}
    else if(j.state==='done')s.textContent='✅ 完成';else s.textContent='❌ '+(j.error||'失敗');
    tr.append(s);t.append(tr);}
  $('jobsCard').style.display=jobs.length?'':'none';
  clearTimeout(jobTimer);
  if(active)jobTimer=setTimeout(pollJobs,700);else refresh();
}
$('openShared').addEventListener('click',()=>fetch('/api/open?which=shared',{method:'POST'}));
$('openRecv').addEventListener('click',()=>fetch('/api/open?which=received',{method:'POST'}));
async function choose(which,b){b.disabled=true;const m=$('chMsg');m.style.display='';m.textContent='請在跳出的視窗中選擇資料夾（如果沒看到，看看工作列）…';
  try{const r=await fetch('/api/choose?which='+which,{method:'POST'});const d=await r.json();
  m.textContent=d.ok?'✅ 已更換為：'+d.path:(d.cancelled?'已取消，沒有更換。':'❌ '+d.error);}catch(e){m.textContent='❌ 更換失敗';}
  b.disabled=false;refresh();}
$('chShared').addEventListener('click',e=>choose('shared',e.target));
$('chRecv').addEventListener('click',e=>choose('received',e.target));
$('auto').addEventListener('change',async e=>{await fetch('/api/auto?on='+(e.target.checked?1:0),{method:'POST'});refresh();});
$('addIp').addEventListener('click',async()=>{const ip=$('ip').value.trim();if(!ip)return;
  await fetch('/api/addpeer?ip='+encodeURIComponent(ip),{method:'POST'});$('ip').value='';setTimeout(refresh,1500);});
refresh();pollJobs();setInterval(refresh,4000);
</script></body></html>
'@

# ---------- 處理每個連線（在背景執行緒） ----------
$state.downloadScript = {
    param($state, $jobId, $peer, $rel, $key)
    $job = $state.jobs[$jobId]
    $tmp = $null
    try {
        $url = 'http://' + $peer.ip + ':' + $peer.port + '/api/file?path=' + [Uri]::EscapeDataString($rel)
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Headers.Add('X-Room-Key', $state.keyHash)
        $req.Timeout = 15000
        $req.ReadWriteTimeout = 120000
        $req.Proxy = $null
        $resp = $req.GetResponse()
        $job.total = [long]$resp.ContentLength
        $relLocal = $rel -replace '/', [string][System.IO.Path]::DirectorySeparatorChar
        $dest = [System.IO.Path]::GetFullPath((Join-Path $state.received $relLocal))
        if (-not $dest.StartsWith($state.received + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw '路徑不合法' }
        $dir = [System.IO.Path]::GetDirectoryName($dest)
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
        # 同名不覆蓋：自動改名為「檔名 (2).ext」
        if (Test-Path -LiteralPath $dest) {
            $base = [System.IO.Path]::GetFileNameWithoutExtension($dest)
            $ext = [System.IO.Path]::GetExtension($dest)
            $n = 2
            do { $cand = Join-Path $dir ($base + ' (' + $n + ')' + $ext); $n++ } while (Test-Path -LiteralPath $cand)
            $dest = $cand
        }
        $tmp = $dest + '.part'
        $in = $resp.GetResponseStream()
        $out = [System.IO.File]::Create($tmp)
        try {
            $buf = New-Object byte[] (1024 * 1024)
            while (($r = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                $out.Write($buf, 0, $r)
                $job.done = [long]$job.done + $r
            }
        } finally { $out.Close(); $in.Close(); $resp.Close() }
        if ($job.total -ge 0 -and $job.done -ne $job.total) { throw '傳輸中斷' }
        [System.IO.File]::Move($tmp, $dest)
        $tmp = $null
        $job.dest = $dest
        $job.state = 'done'
        if ($key) { $state.index[$key] = $true; $state.indexDirty = $true; $state.failed.Remove($key) }
    } catch {
        $job.state = 'error'
        $job.error = $_.Exception.Message
        if ($key) { $state.failed[$key] = [DateTime]::UtcNow }
        if ($tmp -and (Test-Path -LiteralPath $tmp)) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}.ToString()

# ---------- 自動下載：定期檢查其他電腦有沒有新檔案 ----------
$state.scanScript = {
    param($state)
    $now = [DateTime]::UtcNow
    $running = 0
    foreach ($j in @($state.jobs.Values)) { if ($j.state -eq 'running' -and $j.auto) { $running++ } }
    $busy = @{}
    foreach ($j in @($state.jobs.Values)) { if ($j.state -eq 'running' -and $j.key) { $busy[$j.key] = $true } }
    foreach ($p in @($state.peers.Values)) {
        if ($p.room -ne $state.room -or ($now - $p.lastSeen).TotalSeconds -gt 30) { continue }
        try {
            $req = [System.Net.HttpWebRequest]::Create('http://' + $p.ip + ':' + $p.port + '/api/files')
            $req.Headers.Add('X-Room-Key', $state.keyHash)
            $req.Timeout = 4000; $req.ReadWriteTimeout = 4000; $req.Proxy = $null
            $resp = $req.GetResponse()
            try { $res = (New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)).ReadToEnd() | ConvertFrom-Json } finally { $resp.Close() }
        } catch { continue }
        $rf = $res.files
        if ($rf -and $rf.PSObject.Properties['value'] -and -not ($rf -is [array])) { $rf = $rf.value }
        foreach ($f in @($rf)) {
            if ($null -eq $f) { continue }
            $rel = [string]$f.path
            $key = $p.name + '|' + $rel + '|' + $f.size + '|' + $f.mtime
            if ($state.index.ContainsKey($key) -or $busy.ContainsKey($key)) { continue }
            # 已經有一樣大小的同名檔（例如之前手動下載過）就記下來，不重抓
            $local = Join-Path $state.received ($rel -replace '/', [string][System.IO.Path]::DirectorySeparatorChar)
            if ((Test-Path -LiteralPath $local -PathType Leaf) -and ((Get-Item -LiteralPath $local).Length -eq [long]$f.size)) {
                $state.index[$key] = $true; $state.indexDirty = $true; continue
            }
            # 檔案還在複製進共享資料夾時大小會一直變：要連續看到一樣的狀態 4 秒以上才下載
            if (-not $state.stable.ContainsKey($key)) { $state.stable[$key] = $now; continue }
            if (($now - $state.stable[$key]).TotalSeconds -lt 4) { continue }
            # 失敗過的檔案，1 分鐘後再試
            if ($state.failed.ContainsKey($key) -and ($now - $state.failed[$key]).TotalSeconds -lt 60) { continue }
            if ($running -ge 2) { return }
            $jobId = [guid]::NewGuid().ToString('N')
            $state.jobs[$jobId] = [hashtable]::Synchronized(@{ id = $jobId; key = $key; auto = $true; peer = $p.name; path = $rel; total = -1; done = [long]0; state = 'running'; error = ''; started = [DateTime]::UtcNow })
            $busy[$key] = $true
            $running++
            $ps = [powershell]::Create()
            $ps.RunspacePool = $state.pool
            [void]$ps.AddScript($state.downloadScript).AddArgument($state).AddArgument($jobId).AddArgument($p).AddArgument($rel).AddArgument($key)
            [void]$state.bg.Add(@{ ps = $ps; handle = $ps.BeginInvoke() })
        }
    }
}.ToString()

$handler = {
    param($client, $state)
    # Windows PowerShell 5.1 的 JSON 陣列問題修正
    Remove-TypeData -TypeName System.Array -ErrorAction SilentlyContinue

    function Send-Bytes($stream, [int]$code, [string]$ctype, [byte[]]$body) {
        $reason = @{ 200 = 'OK'; 400 = 'Bad Request'; 403 = 'Forbidden'; 404 = 'Not Found'; 500 = 'Server Error' }[$code]
        $h = "HTTP/1.1 $code $reason`r`nContent-Type: $ctype`r`nContent-Length: $($body.Length)`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
        $hb = [System.Text.Encoding]::ASCII.GetBytes($h)
        $stream.Write($hb, 0, $hb.Length)
        if ($body.Length) { $stream.Write($body, 0, $body.Length) }
    }
    function Send-Text($stream, [int]$code, [string]$ctype, [string]$text) {
        Send-Bytes $stream $code ($ctype + '; charset=utf-8') ([System.Text.Encoding]::UTF8.GetBytes($text))
    }
    function Send-Json($stream, $obj) {
        Send-Text $stream 200 'application/json' (ConvertTo-Json -InputObject $obj -Depth 6 -Compress)
    }
    function Get-Files([string]$rootDir) {
        $list = New-Object System.Collections.ArrayList
        if (Test-Path -LiteralPath $rootDir) {
            foreach ($f in (Get-ChildItem -LiteralPath $rootDir -Recurse -File -Force -ErrorAction SilentlyContinue)) {
                if ($f.Name -like '*.part' -or $f.Name -eq 'desktop.ini' -or $f.Name -eq 'Thumbs.db' -or $f.Name.StartsWith('~$')) { continue }
                $rel = $f.FullName.Substring($rootDir.Length).TrimStart('\', '/') -replace '\\', '/'
                [void]$list.Add([ordered]@{
                    path  = $rel
                    size  = [long]$f.Length
                    mtime = [long]([DateTimeOffset]$f.LastWriteTimeUtc).ToUnixTimeMilliseconds()
                })
            }
        }
        return , @($list | Sort-Object { $_.path })
    }
    function Get-MyIps {
        $ips = @()
        try {
            foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
                if ($ni.OperationalStatus -ne 'Up' -or $ni.NetworkInterfaceType -eq 'Loopback') { continue }
                foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
                    if ($ua.Address.AddressFamily -eq 'InterNetwork' -and -not $ua.Address.ToString().StartsWith('169.254.')) { $ips += $ua.Address.ToString() }
                }
            }
        } catch {}
        return , $ips
    }
    function Invoke-Peer($peer, [string]$path, [int]$timeout) {
        $req = [System.Net.HttpWebRequest]::Create('http://' + $peer.ip + ':' + $peer.port + $path)
        $req.Headers.Add('X-Room-Key', $state.keyHash)
        $req.Timeout = $timeout
        $req.ReadWriteTimeout = $timeout
        $req.Proxy = $null
        $resp = $req.GetResponse()
        try {
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            return ($sr.ReadToEnd() | ConvertFrom-Json)
        } finally { $resp.Close() }
    }

    $stream = $null
    try {
        $client.ReceiveTimeout = 15000
        $client.SendTimeout = 120000
        $stream = $client.GetStream()
        # 讀取 HTTP 標頭
        $ms = New-Object System.IO.MemoryStream
        $one = New-Object byte[] 1
        $last4 = 0
        while ($ms.Length -lt 16384) {
            $n = $stream.Read($one, 0, 1)
            if ($n -le 0) { break }
            $ms.WriteByte($one[0])
            $last4 = (($last4 -shl 8) -bor $one[0]) -band 0xFFFFFFFF
            if ($last4 -eq 0x0D0A0D0A) { break }
        }
        $head = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
        $lines = $head -split "`r`n"
        $parts = $lines[0] -split ' '
        if ($parts.Count -lt 2) { return }
        $method = $parts[0]
        $target = $parts[1]
        $headers = @{}
        foreach ($l in $lines[1..($lines.Count - 1)]) {
            $i = $l.IndexOf(':')
            if ($i -gt 0) { $headers[$l.Substring(0, $i).Trim().ToLower()] = $l.Substring($i + 1).Trim() }
        }
        $path = $target; $query = @{}
        $qi = $target.IndexOf('?')
        if ($qi -ge 0) {
            $path = $target.Substring(0, $qi)
            foreach ($kv in $target.Substring($qi + 1) -split '&') {
                if (-not $kv) { continue }
                $e = $kv.IndexOf('=')
                if ($e -lt 0) { $query[[Uri]::UnescapeDataString($kv)] = '' }
                else { $query[[Uri]::UnescapeDataString($kv.Substring(0, $e))] = [Uri]::UnescapeDataString($kv.Substring($e + 1).Replace('+', ' ')) }
            }
        }
        $remote = $client.Client.RemoteEndPoint.Address
        $isLocal = [System.Net.IPAddress]::IsLoopback($remote) -or ($remote.IsIPv4MappedToIPv6 -and [System.Net.IPAddress]::IsLoopback($remote.MapToIPv4()))
        $authed = ($headers['x-room-key'] -eq $state.keyHash)

        # ---- 給其他電腦用的 API（需要房間密碼） ----
        if ($path -eq '/api/files') {
            if (-not $authed) { Send-Text $stream 403 'text/plain' 'wrong key'; return }
            Send-Json $stream @{ name = $state.name; id = $state.id; files = (Get-Files $state.shared) }
            return
        }
        if ($path -eq '/api/file') {
            if (-not $authed) { Send-Text $stream 403 'text/plain' 'wrong key'; return }
            $rel = [string]$query['path']
            $full = [System.IO.Path]::GetFullPath((Join-Path $state.shared ($rel -replace '/', [string][System.IO.Path]::DirectorySeparatorChar)))
            if (-not $rel -or -not $full.StartsWith($state.shared + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -LiteralPath $full -PathType Leaf)) {
                Send-Text $stream 404 'text/plain' 'not found'; return
            }
            $fs = [System.IO.File]::Open($full, 'Open', 'Read', 'ReadWrite')
            try {
                $h = "HTTP/1.1 200 OK`r`nContent-Type: application/octet-stream`r`nContent-Length: $($fs.Length)`r`nConnection: close`r`n`r`n"
                $hb = [System.Text.Encoding]::ASCII.GetBytes($h)
                $stream.Write($hb, 0, $hb.Length)
                $fs.CopyTo($stream, 1024 * 1024)
            } finally { $fs.Close() }
            return
        }

        # ---- 以下只給本機的網頁用 ----
        if (-not $isLocal) { Send-Text $stream 403 'text/plain' 'local only'; return }

        if ($path -eq '/' -or $path -eq '/index.html') { Send-Text $stream 200 'text/html' $state.html; return }

        if ($path -eq '/api/all') {
            $peersOut = New-Object System.Collections.ArrayList
            $now = [DateTime]::UtcNow
            foreach ($p in @($state.peers.Values | Sort-Object { $_.name })) {
                $entry = [ordered]@{ id = $p.id; name = $p.name; ip = $p.ip; status = 'offline'; error = ''; files = @() }
                if (($now - $p.lastSeen).TotalSeconds -gt 30) { $entry.error = '超過 30 秒沒有回應'; [void]$peersOut.Add($entry); continue }
                if ($p.room -ne $state.room) { $entry.status = 'wrongkey'; [void]$peersOut.Add($entry); continue }
                try {
                    $res = Invoke-Peer $p '/api/files' 4000
                    $files = @()
                    $rf = $res.files
                    if ($rf -and $rf.PSObject.Properties['value'] -and -not ($rf -is [array])) { $rf = $rf.value }
                    foreach ($f in @($rf)) {
                        if ($null -eq $f) { continue }
                        $local = Join-Path $state.received (([string]$f.path) -replace '/', [string][System.IO.Path]::DirectorySeparatorChar)
                        $have = $false
                        if ($state.index.ContainsKey(($p.name + '|' + $f.path + '|' + $f.size + '|' + $f.mtime))) { $have = $true }
                        elseif (Test-Path -LiteralPath $local -PathType Leaf) { $have = ((Get-Item -LiteralPath $local).Length -eq [long]$f.size) }
                        $files += [ordered]@{ path = [string]$f.path; size = [long]$f.size; mtime = [long]$f.mtime; have = $have }
                    }
                    $entry.files = $files
                    $entry.status = 'ok'
                } catch {
                    $entry.error = $_.Exception.Message
                    if ($entry.error -match '403') { $entry.status = 'wrongkey' }
                }
                [void]$peersOut.Add($entry)
            }
            Send-Json $stream @{
                self  = @{ auto = $state.auto; name = $state.name; ips = (Get-MyIps); files = (Get-Files $state.shared); shared = $state.shared; received = $state.received }
                peers = @($peersOut)
            }
            return
        }

        if ($path -eq '/api/download' -and $method -eq 'POST') {
            $p = $state.peers[[string]$query['peer']]
            $rel = [string]$query['path']
            if (-not $p -or -not $rel) { Send-Text $stream 400 'text/plain' 'bad request'; return }
            $key = $p.name + '|' + $rel + '|' + [string]$query['size'] + '|' + [string]$query['mtime']
            $jobId = [guid]::NewGuid().ToString('N')
            $state.jobs[$jobId] = [hashtable]::Synchronized(@{ id = $jobId; key = $key; auto = $false; peer = $p.name; path = $rel; total = -1; done = [long]0; state = 'running'; error = ''; started = [DateTime]::UtcNow })
            $ps = [powershell]::Create()
            $ps.RunspacePool = $state.pool
            [void]$ps.AddScript($state.downloadScript).AddArgument($state).AddArgument($jobId).AddArgument($p).AddArgument($rel).AddArgument($key)
            [void]$state.bg.Add(@{ ps = $ps; handle = $ps.BeginInvoke() })
            Send-Json $stream @{ ok = $true; id = $jobId }
            return
        }

        if ($path -eq '/api/jobs') {
            $list = @()
            foreach ($j in @($state.jobs.Values | Sort-Object { $_.started })) {
                $list += [ordered]@{ auto = [bool]$j.auto; path = $j.path; peer = $j.peer; state = $j.state; total = [long]$j.total; done = [long]$j.done; error = $j.error }
            }
            Send-Json $stream @($list)
            return
        }

        if ($path -eq '/api/open' -and $method -eq 'POST') {
            $dir = $state.shared
            if ($query['which'] -eq 'received') { $dir = $state.received }
            try { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $dir + '"') } catch {}
            Send-Json $stream @{ ok = $true }
            return
        }

        if ($path -eq '/api/auto' -and $method -eq 'POST') {
            $state.auto = ($query['on'] -eq '1')
            try {
                $c = Get-Content -LiteralPath $state.configPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($c.PSObject.Properties['autoDownload']) { $c.autoDownload = $state.auto } else { $c | Add-Member -NotePropertyName autoDownload -NotePropertyValue $state.auto }
                ($c | ConvertTo-Json) | Set-Content -LiteralPath $state.configPath -Encoding UTF8
            } catch {}
            Send-Json $stream @{ ok = $true; auto = $state.auto }
            return
        }

        if ($path -eq '/api/choose' -and $method -eq 'POST') {
            $which = 'shared'; if ($query['which'] -eq 'received') { $which = 'received' }
            try {
                Add-Type -AssemblyName System.Windows.Forms
                $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
                if ($which -eq 'shared') { $dlg.Description = '選擇要分享給其他電腦的資料夾' } else { $dlg.Description = '選擇從其他電腦下載的檔案要存到哪裡' }
                $dlg.SelectedPath = $state[$which]
                $dlg.ShowNewFolderButton = $true
                $owner = New-Object System.Windows.Forms.Form
                $owner.TopMost = $true; $owner.ShowInTaskbar = $false
                $res = $dlg.ShowDialog($owner)
                $owner.Dispose()
                if ($res -ne [System.Windows.Forms.DialogResult]::OK -or -not $dlg.SelectedPath) { Send-Json $stream @{ ok = $false; cancelled = $true }; return }
                $new = [System.IO.Path]::GetFullPath($dlg.SelectedPath).TrimEnd('\')
                $other = 'received'; if ($which -eq 'received') { $other = 'shared' }
                $o = $state[$other]
                if ($new -eq $o -or $new.StartsWith($o + '\', [StringComparison]::OrdinalIgnoreCase) -or $o.StartsWith($new + '\', [StringComparison]::OrdinalIgnoreCase)) {
                    Send-Json $stream @{ ok = $false; error = '共享資料夾和收到的檔案不能是同一個，也不能放在彼此裡面。' }; return
                }
                if ($new.Length -le 3) { Send-Json $stream @{ ok = $false; error = '不能選整個磁碟（例如 C:\），請選一個資料夾。' }; return }
                $state[$which] = $new
                $c = Get-Content -LiteralPath $state.configPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($which -eq 'shared') { $c.sharedFolder = $new } else { $c.receiveFolder = $new }
                ($c | ConvertTo-Json) | Set-Content -LiteralPath $state.configPath -Encoding UTF8
                Send-Json $stream @{ ok = $true; path = $new }
            } catch {
                Send-Json $stream @{ ok = $false; error = $_.Exception.Message }
            }
            return
        }

        if ($path -eq '/api/addpeer' -and $method -eq 'POST') {
            $ip = ([string]$query['ip']).Trim()
            $addr = $null
            if (-not [System.Net.IPAddress]::TryParse($ip, [ref]$addr)) { Send-Text $stream 400 'text/plain' 'bad ip'; return }
            if (-not $state.manual.Contains($ip)) {
                [void]$state.manual.Add($ip)
                try {
                    $c = Get-Content -LiteralPath $state.configPath -Raw -Encoding UTF8 | ConvertFrom-Json
                    $c.manualPeers = @($state.manual)
                    ($c | ConvertTo-Json) | Set-Content -LiteralPath $state.configPath -Encoding UTF8
                } catch {}
            }
            $state.beaconNow = $true
            Send-Json $stream @{ ok = $true }
            return
        }

        Send-Text $stream 404 'text/plain' 'not found'
    } catch {
        try { if ($stream) { Send-Text $stream 500 'text/plain' $_.Exception.Message } } catch {}
    } finally {
        try { if ($stream) { $stream.Flush() } } catch {}
        $client.Close()
    }
}.ToString()

$pool = [runspacefactory]::CreateRunspacePool(1, 24)
$pool.ApartmentState = [System.Threading.ApartmentState]::STA   # 選資料夾視窗需要 STA
$pool.Open()
$state.pool = $pool

# ---------- 自動尋找其他電腦（UDP 廣播） ----------
function Get-BroadcastTargets {
    $targets = @('255.255.255.255')
    try {
        foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($ni.OperationalStatus -ne 'Up' -or $ni.NetworkInterfaceType -eq 'Loopback') { continue }
            foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
                if ($ua.Address.AddressFamily -ne 'InterNetwork' -or -not $ua.IPv4Mask) { continue }
                $a = $ua.Address.GetAddressBytes(); $m = $ua.IPv4Mask.GetAddressBytes()
                $b = New-Object byte[] 4
                for ($i = 0; $i -lt 4; $i++) { $b[$i] = $a[$i] -bor (255 -bxor $m[$i]) }
                $targets += (New-Object System.Net.IPAddress (, $b)).ToString()
            }
        }
    } catch {}
    return ($targets | Select-Object -Unique)
}
function Send-Beacon([string[]]$to) {
    $msg = ConvertTo-Json -Compress -InputObject @{ app = 'DataShare'; v = 1; id = $state.id; name = $state.name; port = $state.port; room = $state.room }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($msg)
    foreach ($t in $to) {
        try { [void]$udp.Send($bytes, $bytes.Length, (New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($t), $state.discPort))) } catch {}
    }
}

Write-Host ''
Write-Host "=== 資料共享 v$Version 執行中 ===" -ForegroundColor Cyan
Write-Host "這台名稱：$($state.name)"
Write-Host "共享資料夾：$($state.shared)"
Write-Host "收到的檔案：$($state.received)"
Write-Host "網頁：$LocalUrl"
if (-not $NoBrowser) { try { Start-Process $LocalUrl } catch {} }

# ---------- 工作列圖示（右下角） ----------
function Save-ConfigValue([string]$key, $value) {
    try {
        $c = Get-Content -LiteralPath $state.configPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($c.PSObject.Properties[$key]) { $c.$key = $value } else { $c | Add-Member -NotePropertyName $key -NotePropertyValue $value }
        ($c | ConvertTo-Json) | Set-Content -LiteralPath $state.configPath -Encoding UTF8
    } catch {}
}
$script:quit = $false
$tray = $null
if ($HasGui) {
    # 畫一個資料夾圖示
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.FillRectangle((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(230, 160, 30))), 2, 6, 13, 6)
    $g.FillRectangle((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(250, 190, 50))), 2, 9, 28, 20)
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(37, 99, 235)), 3
    $g.DrawLine($pen, 9, 16, 23, 16); $g.DrawLine($pen, 18, 12, 23, 16); $g.DrawLine($pen, 18, 20, 23, 16)
    $g.DrawLine($pen, 9, 23, 23, 23); $g.DrawLine($pen, 9, 23, 14, 19); $g.DrawLine($pen, 9, 23, 14, 27)
    $g.Dispose()
    $trayIcon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())

    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $miOpen = $menu.Items.Add('打開資料共享網頁')
    $miOpen.Font = New-Object System.Drawing.Font($miOpen.Font, [System.Drawing.FontStyle]::Bold)
    $miOpen.Add_Click({ Start-Process $LocalUrl })
    $miShared = $menu.Items.Add('打開共享資料夾')
    $miShared.Add_Click({ Start-Process explorer.exe ('"' + $state.shared + '"') })
    $miRecv = $menu.Items.Add('打開收到的檔案')
    $miRecv.Add_Click({ Start-Process explorer.exe ('"' + $state.received + '"') })
    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $miAuto = New-Object System.Windows.Forms.ToolStripMenuItem '自動下載新檔案'
    $miAuto.CheckOnClick = $true
    $miAuto.Checked = $state.auto
    $miAuto.Add_Click({ $state.auto = $miAuto.Checked; Save-ConfigValue 'autoDownload' $state.auto })
    [void]$menu.Items.Add($miAuto)
    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $miQuit = $menu.Items.Add('結束資料共享')
    $miQuit.Add_Click({ $script:quit = $true })

    $tray = New-Object System.Windows.Forms.NotifyIcon
    $tray.Icon = $trayIcon
    $tray.Text = '資料共享：' + $state.name
    $tray.ContextMenuStrip = $menu
    $tray.Add_DoubleClick({ Start-Process $LocalUrl })
    $tray.Add_BalloonTipClicked({ Start-Process explorer.exe ('"' + $state.received + '"') })
    $tray.Visible = $true
    $tray.ShowBalloonTip(3000, '資料共享已啟動', '圖示在右下角工作列。雙擊打開網頁，按右鍵有更多選項。', 'Info')
}

$targets = Get-BroadcastTargets
$nextBeacon = [DateTime]::MinValue
$nextTargets = [DateTime]::UtcNow.AddSeconds(60)
$state.beaconNow = $false
$nextScan = [DateTime]::UtcNow.AddSeconds(3)
$scanRun = $null
$running = New-Object System.Collections.ArrayList

try {
    while (-not $script:quit) {
        $idle = $true
        if ($tray) {
            [System.Windows.Forms.Application]::DoEvents()
            if ($miAuto.Checked -ne $state.auto) { $miAuto.Checked = $state.auto }
            # 收到檔案時跳通知
            $got = @()
            foreach ($j in @($state.jobs.Values)) {
                if ($j.state -eq 'done' -and -not $j.notified) { $j.notified = $true; $got += $j }
            }
            if ($got.Count -eq 1) { $tray.ShowBalloonTip(4000, '收到檔案', ($got[0].path + '（來自 ' + $got[0].peer + '）'), 'Info') }
            elseif ($got.Count -gt 1) { $tray.ShowBalloonTip(4000, '收到檔案', ('收到 ' + $got.Count + ' 個檔案，點這裡打開「收到的檔案」'), 'Info') }
        }
        while ($listener.Pending()) {
            $idle = $false
            $c = $listener.AcceptTcpClient()
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($handler).AddArgument($c).AddArgument($state)
            [void]$running.Add(@{ ps = $ps; handle = $ps.BeginInvoke() })
        }

        while ($udp.Available -gt 0) {
            $idle = $false
            $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
            try {
                $data = $udp.Receive([ref]$ep)
                $m = [System.Text.Encoding]::UTF8.GetString($data) | ConvertFrom-Json
                if ($m.app -eq 'DataShare' -and $m.id -and $m.id -ne $state.id) {
                    $isNew = -not $state.peers.ContainsKey([string]$m.id)
                    # 同一個 IP+連接埠 只保留最新的一個（對方重開程式時）
                    foreach ($k in @($state.peers.Keys)) {
                        $o = $state.peers[$k]
                        if ($k -ne $m.id -and $o.ip -eq $ep.Address.ToString() -and $o.port -eq [int]$m.port) { $state.peers.Remove($k) }
                    }
                    $state.peers[[string]$m.id] = @{ id = [string]$m.id; name = [string]$m.name; ip = $ep.Address.ToString(); port = [int]$m.port; room = [string]$m.room; lastSeen = [DateTime]::UtcNow }
                    if ($isNew) {
                        Write-Host ("[{0:HH:mm:ss}] 找到電腦：{1} ({2})" -f (Get-Date), $m.name, $ep.Address)
                        Send-Beacon @($ep.Address.ToString())
                    }
                }
            } catch {}
        }

        $now = [DateTime]::UtcNow
        if ($now -ge $nextTargets) { $targets = Get-BroadcastTargets; $nextTargets = $now.AddSeconds(60) }
        if ($now -ge $nextBeacon -or $state.beaconNow) {
            $state.beaconNow = $false
            Send-Beacon (@($targets) + @($state.manual))
            $nextBeacon = $now.AddSeconds(5)
            foreach ($k in @($state.peers.Keys)) {
                if (($now - $state.peers[$k].lastSeen).TotalMinutes -gt 10) { $state.peers.Remove($k) }
            }
            foreach ($k in @($state.jobs.Keys)) {
                $j = $state.jobs[$k]
                if ($j.state -ne 'running' -and ($now - $j.started).TotalMinutes -gt 10) { $state.jobs.Remove($k) }
            }
        }

        if ($state.auto -and $now -ge $nextScan -and ($null -eq $scanRun -or $scanRun.handle.IsCompleted)) {
            if ($scanRun) { try { [void]$scanRun.ps.EndInvoke($scanRun.handle) } catch {}; $scanRun.ps.Dispose() }
            $sps = [powershell]::Create(); $sps.RunspacePool = $pool
            [void]$sps.AddScript($state.scanScript).AddArgument($state)
            $scanRun = @{ ps = $sps; handle = $sps.BeginInvoke() }
            $nextScan = $now.AddSeconds(3)
        }
        if ($state.indexDirty) {
            $state.indexDirty = $false
            try { (ConvertTo-Json -InputObject @($state.index.Keys) -Compress) | Set-Content -LiteralPath $state.indexPath -Encoding UTF8 } catch {}
        }
        foreach ($k in @($state.stable.Keys)) { if (($now - $state.stable[$k]).TotalMinutes -gt 30) { $state.stable.Remove($k) } }

        foreach ($list in @($running, $state.bg)) {
            for ($i = $list.Count - 1; $i -ge 0; $i--) {
                $r = $list[$i]
                if ($r.handle.IsCompleted) {
                    try { [void]$r.ps.EndInvoke($r.handle) } catch {}
                    $r.ps.Dispose()
                    $list.RemoveAt($i)
                }
            }
        }

        if ($idle) { Start-Sleep -Milliseconds 40 }
    }
} catch {
    Show-Error ('資料共享發生錯誤，已停止：' + $_.Exception.Message)
} finally {
    if ($tray) { $tray.Visible = $false; $tray.Dispose() }
    $listener.Stop()
    $udp.Close()
    $pool.Close()
}
