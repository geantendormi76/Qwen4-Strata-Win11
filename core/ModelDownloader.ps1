# core\ModelDownloader.ps1

function Get-ModelFilesStatus {
    param([Parameter(Mandatory = $true)]$Plugin)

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
            FileName    = $f.localName
            RemotePath  = $f.remotePath
            LocalPath   = $targetPath
            Exists      = $exists
            SizeGB      = [math]::Round($size / 1GB, 2)
            IsValid     = $ok
        }
    }

    return [PSCustomObject]@{
        IsReady    = ($readyCount -eq $totalCount -and $totalCount -gt 0)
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
        default       { return "$($Settings.download.sources.'hf-mirror')/$Repo/resolve/main/$RemotePath" }
    }
}

function Invoke-ModelDownload {
    param(
        [Parameter(Mandatory = $true)]$Plugin,
        [Parameter(Mandatory = $true)]$Settings
    )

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
        $status.Details | Format-Table FileName, SizeGB, IsValid -AutoSize
        return $true
    }

    $sourceKey = $Settings.download.preferredSource
    if ($sourceKey -eq "hf-mirror" -or $sourceKey -eq "modelscope") {
        # 国内镜像源默认直连，避免代理绕行拖慢或失败
        Apply-ProxyEnvironment -Settings $Settings -ForceDisable
    } else {
        Apply-ProxyEnvironment -Settings $Settings
    }

    $hasAria2 = ($null -ne (Get-Command "aria2c" -ErrorAction SilentlyContinue))
    $hasCurl = ($null -ne (Get-Command "curl.exe" -ErrorAction SilentlyContinue))

    Write-Host ("[下载] 镜像源: {0} | 仓库: {1}" -f $sourceKey, $Plugin.repo) -ForegroundColor Cyan

    foreach ($item in $status.Details) {
        if ($item.IsValid) {
            Write-Host ("[跳过] 已存在完整文件: {0} ({1:N2} GB)" -f $item.FileName, $item.SizeGB) -ForegroundColor Green
            continue
        }

        $url = Build-DownloadUrl -SourceKey $sourceKey -Settings $Settings -Repo $Plugin.repo -RemotePath $item.RemotePath
        $partPath = "$($item.LocalPath).downloading"

        Write-Host ("`n[开始下载] {0}" -f $item.FileName) -ForegroundColor Yellow
        Write-Host ("  URL : {0}" -f $url) -ForegroundColor DarkGray
        Write-Host ("  保存: {0}" -f $item.LocalPath) -ForegroundColor DarkGray

        # 分别捕获各下载器的真实退出码，避免 $LASTEXITCODE 串扰误判
        $dlExit = -1
        if ($hasAria2) {
            $dir = Split-Path -Parent $partPath
            $name = Split-Path -Leaf $partPath
            & aria2c -x 8 -s 8 -k 16M -c --file-allocation=none --console-log-level=warn -d "$dir" -o "$name" "$url"
            $dlExit = $LASTEXITCODE
        } elseif ($hasCurl) {
            & curl.exe -L -C - --retry 5 --retry-delay 3 --fail -o "$partPath" "$url"
            $dlExit = $LASTEXITCODE
        } else {
            try {
                Invoke-WebRequest -Uri $url -OutFile $partPath -UseBasicParsing
                $dlExit = 0
            } catch {
                Write-Host "[错误] 下载失败: $($item.FileName) - $($_.Exception.Message)" -ForegroundColor Red
                # Invoke-WebRequest 无法断点续传，清掉半截临时文件避免干扰下次
                if (Test-Path $partPath) { Remove-Item $partPath -Force -ErrorAction SilentlyContinue }
                Apply-ProxyEnvironment -Settings $Settings
                return $false
            }
        }

        # 退出码非 0：保留 .downloading 供下次断点续传，绝不重命名为正式文件
        if ($dlExit -ne 0) {
            Write-Host "[错误] 下载中断或失败: $($item.FileName)，.downloading 临时文件已保留，下次运行将自动断点续传。" -ForegroundColor Red
            Apply-ProxyEnvironment -Settings $Settings
            return $false
        }

        # 下载器报成功但临时文件不存在也视为失败，同样不重命名
        if (-not (Test-Path $partPath)) {
            Write-Host "[错误] 下载器未生成文件: $($item.FileName)" -ForegroundColor Red
            Apply-ProxyEnvironment -Settings $Settings
            return $false
        }

        Move-Item -Path $partPath -Destination $item.LocalPath -Force
        Write-Host ("[完成] {0}" -f $item.FileName) -ForegroundColor Green
    }

    Apply-ProxyEnvironment -Settings $Settings
    $finalStatus = Get-ModelFilesStatus -Plugin $Plugin
    return $finalStatus.IsReady
}