# core\ModelDownloader.ps1
# 下载核心：国内网络自适应选源 + 断点续传 + 签名 URL 过期自动重解析

function Test-IsManagedByStrata {
    param([Parameter(Mandatory = $true)]$Plugin)
    return (($Plugin.PSObject.Properties.Name -contains "managedByStrata") -and ($Plugin.managedByStrata -eq $true))
}

function Get-DownloadTuning {
    param([Parameter(Mandatory = $true)]$Settings)

    $conn = 16
    $chunk = "16M"
    $autoSpeedTest = $true
    $minAcceptMBps = 2.0

    if ($Settings.download) {
        $props = $Settings.download.PSObject.Properties.Name
        if (($props -contains "connections") -and $Settings.download.connections) {
            $conn = [int]$Settings.download.connections
        }
        if (($props -contains "chunkSize") -and -not [string]::IsNullOrWhiteSpace($Settings.download.chunkSize)) {
            $chunk = [string]$Settings.download.chunkSize
        }
        if (($props -contains "autoSpeedTest") -and ($null -ne $Settings.download.autoSpeedTest)) {
            $autoSpeedTest = [bool]$Settings.download.autoSpeedTest
        }
        if (($props -contains "minAcceptMBps") -and $Settings.download.minAcceptMBps) {
            $minAcceptMBps = [double]$Settings.download.minAcceptMBps
        }
    }

    if ($conn -lt 1) { $conn = 1 }
    if ($conn -gt 32) { $conn = 32 }

    return [PSCustomObject]@{
        Connections  = $conn
        ChunkSize    = $chunk
        AutoSpeedTest = $autoSpeedTest
        MinAcceptMBps = $minAcceptMBps
    }
}

function Get-ModelFilesStatus {
    param([Parameter(Mandatory = $true)]$Plugin)

    if (Test-IsManagedByStrata -Plugin $Plugin) {
        return [PSCustomObject]@{
            IsReady    = $true
            IsManaged  = $true
            ReadyCount = 1
            TotalCount = 1
            Details    = @()
        }
    }

    $readyCount = 0
    $totalCount = @($Plugin.files).Count
    $details = @()

    foreach ($f in $Plugin.files) {
        $targetPath = Join-Path $Plugin.localDir $f.localName
        $exists = Test-Path $targetPath
        $size = if ($exists) { (Get-Item $targetPath).Length } else { 0 }
        $ok = $exists -and ($size -ge [int64]$f.minSizeBytes)
        if ($ok) { $readyCount++ }

        $details += [PSCustomObject]@{
            FileName   = $f.localName
            RemotePath = $f.remotePath
            LocalPath  = $targetPath
            Exists     = $exists
            SizeGB     = [math]::Round($size / 1GB, 2)
            IsValid    = $ok
        }
    }

    return [PSCustomObject]@{
        IsReady    = ($readyCount -eq $totalCount -and $totalCount -gt 0)
        IsManaged  = $false
        ReadyCount = $readyCount
        TotalCount = $totalCount
        Details    = $details
    }
}

function Build-DownloadUrl {
    param(
        [string]$SourceKey,
        $Settings,
        [string]$Repo,
        [string]$RemotePath
    )
    switch ($SourceKey) {
        "hf-mirror"   { return "$($Settings.download.sources.'hf-mirror')/$Repo/resolve/main/$RemotePath" }
        "modelscope"  { return "$($Settings.download.sources.modelscope)/$Repo/resolve/master/$RemotePath" }
        "huggingface" { return "$($Settings.download.sources.huggingface)/$Repo/resolve/main/$RemotePath" }
        default       { return "$($Settings.download.sources.modelscope)/$Repo/resolve/master/$RemotePath" }
    }
}

# 只询问远端头部，拿真实文件字节数。
# 注意：ModelScope 的 HEAD 不带 content-length，所以用 Range 0-0 探针看 Content-Range；
# 且 404 错误页也有 content-length，绝不能拿它当文件大小。
function Get-RemoteFileSize {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [int]$TimeoutSec = 20,
        [int64]$MinPlausibleBytes = 1048576
    )

    $hasCurl = ($null -ne (Get-Command "curl.exe" -ErrorAction SilentlyContinue))
    if ($hasCurl) {
        $headers = & curl.exe -sSL -D- -o NUL --max-time $TimeoutSec -r 0-0 "$Url" 2>$null
        if (-not $headers) { return [int64]0 }

        $total = [int64]0
        $status = 0
        $len = [int64]0
        foreach ($line in ($headers -split "`r?`n")) {
            if ($line -match '(?i)^HTTP/\d') {
                $status = if ($line -match '\s(\d{3})\s*$') { [int]($Matches[1]) } else { 0 }
                $len = [int64]0
            } elseif ($line -match '(?i)^content-range:\s*bytes\s+\d+-\d+/(\d+)') {
                $total = [int64]$Matches[1]
            } elseif ($line -match '(?i)^content-length:\s*(\d+)') {
                $len = [int64]$Matches[1]
            }
        }

        if ($total -gt 0) { return $total }
        # 没返回 Content-Range 时，只接受 200 且长度看起来像模型文件的响应
        if (($status -eq 200) -and ($len -ge $MinPlausibleBytes)) { return $len }
        return [int64]0
    }

    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = "GET"
        $req.AddRange(0, 0)
        $req.Timeout = $TimeoutSec * 1000
        $req.AllowAutoRedirect = $true
        $resp = $req.GetResponse()
        $code = [int]$resp.StatusCode
        $range = $resp.Headers["Content-Range"]
        $len = [int64]$resp.ContentLength
        $resp.Close()
        if ($range -and ($range -match '/(\d+)')) { return [int64]$Matches[1] }
        if (($code -eq 200) -and ($len -ge $MinPlausibleBytes)) { return $len }
        return [int64]0
    } catch {
        return [int64]0
    }
}

# 真实带宽测速：并发拉几个小分片，统计聚合吞吐（单线程会严重低估镜像速度）
function Test-DownloadSourceSpeed {
    param(
        [Parameter(Mandatory = $true)][string]$SourceKey,
        [Parameter(Mandatory = $true)]$Settings,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$RemotePath,
        [int]$Connections = 4,
        [int64]$BytesPerConn = 8388608,
        [int]$TimeoutSec = 12
    )

    $url = Build-DownloadUrl -SourceKey $SourceKey -Settings $Settings -Repo $Repo -RemotePath $RemotePath
    $hasCurl = ($null -ne (Get-Command "curl.exe" -ErrorAction SilentlyContinue))

    if (-not $hasCurl) {
        # 兜底：单线程 Invoke-WebRequest
        try {
            $sw0 = [System.Diagnostics.Stopwatch]::StartNew()
            $req = [System.Net.HttpWebRequest]::Create($url)
            $req.AddRange(0, $BytesPerConn - 1)
            $req.Timeout = $TimeoutSec * 1000
            $resp = $req.GetResponse()
            $stream = $resp.GetResponseStream()
            $buf = New-Object byte[] 262144
            $read = 0
            while (($n = $stream.Read($buf, 0, $buf.Length)) -gt 0) { $read += $n; if ($sw0.Elapsed.TotalSeconds -gt $TimeoutSec) { break } }
            $stream.Close(); $resp.Close(); $sw0.Stop()
            $mbps = if ($sw0.Elapsed.TotalSeconds -gt 0) { $read / 1MB / $sw0.Elapsed.TotalSeconds } else { 0 }
            return [PSCustomObject]@{ SourceKey = $SourceKey; Bytes = [int64]$read; Seconds = [math]::Round($sw0.Elapsed.TotalSeconds, 2); MBps = [math]::Round($mbps, 2); Ok = ($read -gt 0) }
        } catch {
            return [PSCustomObject]@{ SourceKey = $SourceKey; Bytes = [int64]0; Seconds = 0; MBps = 0; Ok = $false }
        }
    }

    $tmp = Join-Path $env:TEMP ("qwen4-speed-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    $procs = @()
    try {
        for ($i = 0; $i -lt $Connections; $i++) {
            $s = [int64]$i * $BytesPerConn
            $e = $s + $BytesPerConn - 1
            $outFile = Join-Path $tmp "c$i.out"
            $argList = @(
                "-sSL", "-o", "NUL",
                "--max-time", "$TimeoutSec",
                "-r", "$s-$e",
                "-w", "%{size_download}",
                "$url"
            )
            $p = Start-Process -FilePath "curl.exe" -ArgumentList $argList -NoNewWindow -PassThru `
                -RedirectStandardOutput $outFile -RedirectStandardError (Join-Path $tmp "c$i.err")
            $procs += [PSCustomObject]@{ Proc = $p; Out = $outFile }
        }

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        foreach ($x in $procs) {
            $null = $x.Proc.WaitForExit(($TimeoutSec + 20) * 1000)
        }
        $sw.Stop()

        $total = [int64]0
        foreach ($x in $procs) {
            if (Test-Path $x.Out) {
                $txt = (Get-Content -Path $x.Out -Raw -ErrorAction SilentlyContinue)
                if ($txt -and ($txt.Trim() -match '^(\d+)')) { $total += [int64]$Matches[1] }
            }
        }

        $sec = [math]::Max($sw.Elapsed.TotalSeconds, 0.001)
        return [PSCustomObject]@{
            SourceKey = $SourceKey
            Bytes     = $total
            Seconds   = [math]::Round($sec, 2)
            MBps      = [math]::Round($total / 1MB / $sec, 2)
            Ok        = ($total -gt 0)
        }
    } finally {
        Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 测速并选出最快的可用源
function Select-BestDownloadSource {
    param(
        [Parameter(Mandatory = $true)]$Settings,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$RemotePath,
        [Parameter(Mandatory = $true)][string]$PreferredKey,
        [switch]$SkipTest,
        [switch]$Force
    )

    $tuning = Get-DownloadTuning -Settings $Settings
    $order = @($PreferredKey, "modelscope", "hf-mirror") | Select-Object -Unique
    if ($Settings.proxy.enabled) { $order += "huggingface" }

    if ((-not $Force) -and ($SkipTest -or (-not $tuning.AutoSpeedTest))) {
        return [PSCustomObject]@{ BestKey = $PreferredKey; Results = @(); Switched = $false }
    }

    Write-Host "[测速] 正在实测各下载源的真实带宽（约 10 秒）..." -ForegroundColor Cyan
    $results = @()
    foreach ($key in $order) {
        $r = Test-DownloadSourceSpeed -SourceKey $key -Settings $Settings -Repo $Repo -RemotePath $RemotePath
        $results += $r
        $color = if ($r.MBps -ge 20) { "Green" } elseif ($r.MBps -ge 3) { "Yellow" } else { "Red" }
        Write-Host ("       {0,-12} {1,8:N2} MB/s" -f $key, $r.MBps) -ForegroundColor $color
    }

    $best = $results | Where-Object { $_.Ok -and $_.MBps -gt 0 } | Sort-Object -Property MBps -Descending | Select-Object -First 1
    if ($null -eq $best) {
        Write-Host "       [警告] 所有源测速都失败，将按默认源尝试。" -ForegroundColor Yellow
        return [PSCustomObject]@{ BestKey = $PreferredKey; Results = $results; Switched = $false }
    }

    $prefResult = $results | Where-Object { $_.SourceKey -eq $PreferredKey } | Select-Object -First 1
    $switched = $false
    if ($best.SourceKey -ne $PreferredKey) {
        $ratio = if ($prefResult -and $prefResult.MBps -gt 0) { $best.MBps / $prefResult.MBps } else { 999 }
        if (($prefResult -and $prefResult.MBps -lt $tuning.MinAcceptMBps) -or ($ratio -ge 2)) {
            $switched = $true
            Write-Host ("[自动选源] {0} 只有 {1:N2} MB/s，已自动切到 {2}（{3:N2} MB/s）" -f `
                    $PreferredKey, $prefResult.MBps, $best.SourceKey, $best.MBps) -ForegroundColor Green
        }
    } else {
        Write-Host ("[测速] 当前源 {0} 已是最快（{1:N2} MB/s）" -f $best.SourceKey, $best.MBps) -ForegroundColor Green
    }

    return [PSCustomObject]@{ BestKey = $best.SourceKey; Results = $results; Switched = $switched }
}

# 单文件下载前确认多线程引擎（aria2c 比 curl 单线程快约 40%）
function Ensure-Aria2Downloader {
    if ($null -ne (Get-Command "aria2c" -ErrorAction SilentlyContinue)) { return $true }

    $winget = Get-Command "winget" -ErrorAction SilentlyContinue
    if ($null -eq $winget) { return $false }

    Write-Host "[提示] 未检测到 aria2 多线程下载器，当前只能用 curl 单线程（速度约慢 40%）。" -ForegroundColor Yellow
    $ans = Read-Host "       是否现在用 winget 自动安装 aria2？(Y/n)"
    if ($ans -match "^[nN]$") { return $false }

    Write-Host "[安装] winget install aria2 （约 5 MB，自动确认）..." -ForegroundColor Cyan
    try {
        & winget install --id aria2.aria2 -e --accept-source-agreements --accept-package-agreements --disable-interactivity 2>&1 | Out-Null
    } catch {
        Write-Host ("       [警告] winget 调用失败: {0}" -f $_.Exception.Message) -ForegroundColor DarkYellow
    }

    # 刷新当前会话 PATH（winget 装完不会自动生效）
    $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")

    if ($null -ne (Get-Command "aria2c" -ErrorAction SilentlyContinue)) {
        Write-Host "[完成] aria2 已安装，将启用多线程下载。" -ForegroundColor Green
        return $true
    }

    Write-Host "[警告] aria2 没能装好，将退回 curl 单线程（不影响最终完成，只是慢些）。" -ForegroundColor Yellow
    return $false
}

# 单文件下载：每次重试都重新解析地址（ModelScope 的 CDN 签名 URL 约 5 分钟过期，
# 大文件一次拉不完，必须重解析后用 -c 续传）
function Invoke-FileDownload {
    param(
        [Parameter(Mandatory = $true)][string]$SourceKey,
        [Parameter(Mandatory = $true)]$Settings,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$RemotePath,
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [int64]$ExpectedBytes = 0,
        [int]$MaxAttempts = 8
    )

    $tuning = Get-DownloadTuning -Settings $Settings
    $partPath = "$TargetPath.downloading"
    $dir = Split-Path -Parent $partPath
    $name = Split-Path -Leaf $partPath

    $hasAria2 = ($null -ne (Get-Command "aria2c" -ErrorAction SilentlyContinue))
    $hasCurl = ($null -ne (Get-Command "curl.exe" -ErrorAction SilentlyContinue))

    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $url = Build-DownloadUrl -SourceKey $SourceKey -Settings $Settings -Repo $Repo -RemotePath $RemotePath

        if ($attempt -eq 1) {
            Write-Host ("  引擎 : {0} | 并发: {1} | 分片: {2}" -f $(if ($hasAria2) { "aria2c 多线程" } elseif ($hasCurl) { "curl 单线程" } else { "Invoke-WebRequest" }), $tuning.Connections, $tuning.ChunkSize) -ForegroundColor DarkGray
        } else {
            Write-Host ("  [重试 {0}/{1}] 上一次连接被断开（多半是镜像签名地址过期），已重新解析地址并续传..." -f $attempt, $MaxAttempts) -ForegroundColor Yellow
        }

        $exitOk = $false
        if ($hasAria2) {
            # 管道到 Out-Host：aria2 的进度行照常显示，但不会污染本函数的返回值
            & aria2c -x $tuning.Connections -s $tuning.Connections -k $tuning.ChunkSize -c `
                --file-allocation=none `
                --console-log-level=warn --summary-interval=0 --show-console-readout=true `
                --max-tries=3 --retry-wait=3 --connect-timeout=15 --timeout=60 `
                --auto-file-renaming=false --allow-overwrite=true `
                -d "$dir" -o "$name" "$url" 2>&1 | Out-Host
            $exitOk = ($LASTEXITCODE -eq 0)
        } elseif ($hasCurl) {
            & curl.exe -L -C - --retry 5 --retry-delay 3 --retry-all-errors --fail `
                --connect-timeout 15 --speed-time 60 --speed-limit 10240 `
                -o "$partPath" "$url" 2>&1 | Out-Host
            $exitOk = ($LASTEXITCODE -eq 0)
        } else {
            try {
                Invoke-WebRequest -Uri $url -OutFile $partPath -UseBasicParsing
                $exitOk = $true
            } catch {
                Write-Host ("  [错误] Invoke-WebRequest 失败: {0}" -f $_.Exception.Message) -ForegroundColor Red
                $exitOk = $false
            }
        }

        if ($exitOk -and (Test-Path $partPath)) {
            $actual = (Get-Item $partPath).Length
            $target = if ($ExpectedBytes -gt 0) { $ExpectedBytes } else { [int64]0 }
            if ($target -gt 0 -and $actual -lt $target) {
                Write-Host ("  [异常] 下载结束但大小不足: {0:N2} GB / 应为 {1:N2} GB，继续续传..." -f ($actual / 1GB), ($target / 1GB)) -ForegroundColor Yellow
                $exitOk = $false
            } else {
                Move-Item -Path $partPath -Destination $TargetPath -Force
                return $true
            }
        }

        Start-Sleep -Seconds 3
    }

    Write-Host ("  [失败] 已达最大重试次数。未完成的文件保留在: {0}" -f $partPath) -ForegroundColor Red
    Write-Host "        下次按 [3] 会从这里继续断点续传。" -ForegroundColor Yellow
    return $false
}

function Invoke-ModelDownload {
    param(
        [Parameter(Mandatory = $true)]$Plugin,
        [Parameter(Mandatory = $true)]$Settings
    )

    if (Test-IsManagedByStrata -Plugin $Plugin) {
        $sysDriveLetter = $env:SystemDrive.TrimEnd(":")
        $sysDrive = Get-PSDrive -Name $sysDriveLetter -ErrorAction SilentlyContinue
        if ($sysDrive) {
            $freeDiskGB = [math]::Round($sysDrive.Free / 1GB, 2)
            Write-Host ("[磁盘检查] {0} 盘剩余空间: {1:N2} GB (建议至少 {2} GB)" -f $sysDriveLetter, $freeDiskGB, $Plugin.guardrails.minDiskFreeGB) -ForegroundColor Cyan
        }
        Write-Host "[说明] 该模型由 Strata 0.2.29 内置托管下载与校验。" -ForegroundColor Green
        Write-Host "       请直接回主菜单按 [2] 选择它启动，Strata 会自动按当前镜像/代理配置拉取并运行。" -ForegroundColor Green
        return $true
    }

    if (-not (Test-Path $Plugin.localDir)) {
        New-Item -ItemType Directory -Path $Plugin.localDir -Force | Out-Null
    }

    $driveLetter = (Split-Path -Qualifier $Plugin.localDir).TrimEnd(":")
    $drive = Get-PSDrive -Name $driveLetter -ErrorAction SilentlyContinue
    if ($drive) {
        $freeDiskGB = [math]::Round($drive.Free / 1GB, 2)
        Write-Host ("[磁盘检查] {0} 盘剩余空间: {1:N2} GB (建议至少 {2} GB)" -f $driveLetter, $freeDiskGB, $Plugin.guardrails.minDiskFreeGB) -ForegroundColor Cyan
        if ($freeDiskGB -lt $Plugin.guardrails.minDiskFreeGB) {
            Write-Host "[警告] 磁盘剩余空间低于建议阈值！" -ForegroundColor Yellow
        }
    }

    $status = Get-ModelFilesStatus -Plugin $Plugin
    if ($status.IsReady) {
        Write-Host "[检查] 模型文件已全部就绪，无需重复下载：$($Plugin.localDir)" -ForegroundColor Green
        $status.Details | Format-Table FileName, SizeGB, IsValid -AutoSize | Out-Host
        return $true
    }

    $sourceKey = $Settings.download.preferredSource
    if ($sourceKey -eq "hf-mirror" -or $sourceKey -eq "modelscope") {
        Apply-ProxyEnvironment -Settings $Settings -ForceDisable
    } else {
        Apply-ProxyEnvironment -Settings $Settings
    }

    # 待下载清单
    $pending = @($status.Details | Where-Object { -not $_.IsValid })
    if ($pending.Count -gt 0) { $null = Ensure-Aria2Downloader }
    Write-Host ""
    Write-Host ("[清单] 需要下载 {0} 个文件：" -f $pending.Count) -ForegroundColor Cyan
    foreach ($item in $pending) { Write-Host ("       - {0}" -f $item.FileName) -ForegroundColor DarkGray }

    # 1) 预检：先确认「远端文件是否存在 + 真实大小」，防止插件写错文件名白下几十 GB
    Write-Host ""
    Write-Host "[预检] 核对远端文件（当前源: $sourceKey）..." -ForegroundColor Cyan
    $expected = @{}
    $missing = @()
    foreach ($item in $pending) {
        $remoteUrl = Build-DownloadUrl -SourceKey $sourceKey -Settings $Settings -Repo $Plugin.repo -RemotePath $item.RemotePath
        $size = Get-RemoteFileSize -Url $remoteUrl
        if ($size -le 0) {
            $missing += $item
            Write-Host ("  [不存在] {0}" -f $item.RemotePath) -ForegroundColor Red
            Write-Host ("           {0}" -f $remoteUrl) -ForegroundColor DarkGray
        } else {
            $expected[$item.RemotePath] = $size
            Write-Host ("  [OK] {0}  ({1:N2} GB)" -f $item.FileName, ($size / 1GB)) -ForegroundColor Green
        }
    }
    if ($missing.Count -gt 0) {
        Write-Host ""
        Write-Host "[错误] 有远端文件在当前镜像源上找不到，已中止下载（避免下到一半才失败）。" -ForegroundColor Red
        Write-Host "       请先用菜单 [7] 换一个镜像源再试；或检查该模型插件 JSON 里的 remotePath 是否写错。" -ForegroundColor Yellow
        Apply-ProxyEnvironment -Settings $Settings
        return $false
    }

    # 2) 选源测速（用第一个待下载文件探测）
    $probe = $pending[0]
    $selection = Select-BestDownloadSource -Settings $Settings -Repo $Plugin.repo `
        -RemotePath $probe.RemotePath -PreferredKey $sourceKey
    if ($selection.BestKey -ne $sourceKey) {
        $verify = Get-RemoteFileSize -Url (Build-DownloadUrl -SourceKey $selection.BestKey -Settings $Settings -Repo $Plugin.repo -RemotePath $probe.RemotePath)
        if ($verify -le 0) {
            Write-Host "[提示] 最快的源 $($selection.BestKey) 上找不到该文件，继续用 $sourceKey" -ForegroundColor Yellow
        } else {
            $sourceKey = $selection.BestKey
        }
    }

    if ($sourceKey -eq "hf-mirror" -or $sourceKey -eq "modelscope") {
        Apply-ProxyEnvironment -Settings $Settings -ForceDisable
    } else {
        Apply-ProxyEnvironment -Settings $Settings
    }

    $totalGB = ($expected.Values | Measure-Object -Sum).Sum / 1GB
    Write-Host ""
    Write-Host ("[下载] 镜像源: {0} | 仓库: {1}" -f $sourceKey, $Plugin.repo) -ForegroundColor Cyan
    Write-Host ("[合计] 本次需下载约 {0:N2} GB" -f $totalGB) -ForegroundColor Cyan
    Write-Host ""

    foreach ($item in $pending) {
        $exp = [int64]$expected[$item.RemotePath]
        Write-Host ("[开始下载] {0}  ({1:N2} GB)" -f $item.FileName, ($exp / 1GB)) -ForegroundColor Yellow
        Write-Host ("  保存: {0}" -f $item.LocalPath) -ForegroundColor DarkGray

        $ok = Invoke-FileDownload -SourceKey $sourceKey -Settings $Settings -Repo $Plugin.repo `
            -RemotePath $item.RemotePath -TargetPath $item.LocalPath -ExpectedBytes $exp
        if (-not $ok) {
            Apply-ProxyEnvironment -Settings $Settings
            return $false
        }
        Write-Host ("[完成] {0}" -f $item.FileName) -ForegroundColor Green
        Write-Host ""
    }

    Apply-ProxyEnvironment -Settings $Settings
    $finalStatus = Get-ModelFilesStatus -Plugin $Plugin
    if ($finalStatus.IsReady) {
        Write-Host "[全部完成] 模型文件已就绪，回主菜单按 [1] 或 [2] 即可启动。" -ForegroundColor Green
    }
    return $finalStatus.IsReady
}
