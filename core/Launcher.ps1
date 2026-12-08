# core\Launcher.ps1

$script:StartModelLastResult = $false

function Show-ClientIntegrationGuide {
    param([Parameter(Mandatory = $true)]$Plugin)
    $port = $Plugin.strata.port
    Write-Host ""
    Write-Host "================ 本地 API 与客户端对接信息 ================" -ForegroundColor Cyan
    Write-Host ("  模型标识 : {0}" -f $Plugin.strata.presetName)
    Write-Host ("  API 地址 : http://127.0.0.1:{0}/v1" -f $port)
    Write-Host "  API Key  : 无需密钥 (--no-api-key，客户端可填任意字符如 sk-local)"
    Write-Host "  兼容协议 : OpenAI Compatible / Anthropic Compatible (Strata)"
    Write-Host "==========================================================" -ForegroundColor Cyan
}

function Start-ModelWithStrata {
    param(
        [Parameter(Mandatory = $true)]$Plugin,
        [Parameter(Mandatory = $true)]$Settings
    )

    $script:StartModelLastResult = $false

    if (-not (Test-StrataInstalled)) {
        Write-Host "[错误] 未检测到 strata 命令，请先在主菜单选择 [4] 安装 Strata 引擎。" -ForegroundColor Red
        return
    }

    $isManaged = Test-IsManagedByStrata -Plugin $Plugin

    # 1. 校验本地模型文件（Strata 托管模型由 Strata 自己拉取，仅检查系统盘空间）
    if ($isManaged) {
        $sysDriveLetter = $env:SystemDrive.TrimEnd(":")
        $sysDrive = Get-PSDrive -Name $sysDriveLetter -ErrorAction SilentlyContinue
        if ($sysDrive) {
            $freeDiskGB = [math]::Round($sysDrive.Free / 1GB, 2)
            Write-Host ("[磁盘检查] {0} 盘可用空间: {1:N2} GB (建议至少 {2} GB)" -f $sysDriveLetter, $freeDiskGB, $Plugin.guardrails.minDiskFreeGB) -ForegroundColor Cyan
        }
        Write-Host "[模式] 该模型由 Strata 内置托管（首次启动将自动下载并准备约 27GB 模型数据）。" -ForegroundColor Cyan
    } else {
        $fileStatus = Get-ModelFilesStatus -Plugin $Plugin
        if (-not $fileStatus.IsReady) {
            Write-Host "[警告] 检测到模型目录缺少文件或文件不完整：$($Plugin.localDir)" -ForegroundColor Yellow
            $fileStatus.Details | Format-Table FileName, SizeGB, IsValid -AutoSize
            $ans = Read-Host "是否立即通过 [$($Settings.download.preferredSource)] 下载补全？(Y/n)"
            if ($ans -notmatch "^[nN]$") {
                $ok = Invoke-ModelDownload -Plugin $Plugin -Settings $Settings
                if (-not $ok) { return }
            } else {
                return
            }
        }
    }

    # 2. 清理可能冲突的旧进程，并等待内存完全回收
    $port = [int]$Plugin.strata.port
    $wasRunning = (Get-LocalServiceStatus -Port $port).IsRunning
    Stop-ConflictingServices -PresetName $Plugin.strata.presetName -Port $port
    if ($wasRunning) {
        Write-Host "[等待] 正在等待 Windows 回收已释放的显存与物理内存..." -ForegroundColor DarkGray
        for ($w = 0; $w -lt 8; $w++) {
            Start-Sleep -Milliseconds 500
            if (-not (Get-LocalServiceStatus -Port $port).IsRunning) { break }
        }
        Start-Sleep -Seconds 1
    }

    # 3. 开机前物理内存门禁检测
    $freeGB = Get-SystemFreeRamGB
    $minRam = [double]$Plugin.guardrails.minFreeRamGB
    Write-Host ("[检查] 当前系统可用物理内存: {0:N2} GB (门槛: {1:N1} GB)" -f $freeGB, $minRam) -ForegroundColor Cyan

    if ($freeGB -lt $minRam) {
        Write-Host ("[警告] {0}" -f $Plugin.guardrails.warningMessage) -ForegroundColor Yellow
        Write-Host "       当前内存占用 Top 5 进程参考：" -ForegroundColor DarkYellow
        Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 5 |
            ForEach-Object {
                Write-Host ("         - {0,-24} {1,6:N2} GB" -f $_.ProcessName, ($_.WorkingSet64 / 1GB)) -ForegroundColor DarkGray
            }
        Write-Host ""
        $choice = Read-Host "建议先关掉多余 Chrome 标签页或高占用软件，再按回车继续（输入 q 取消）"
        if ($choice -match "^[qQ]$") {
            Write-Host "[取消] 已放弃本次启动。" -ForegroundColor Yellow
            return
        }
    }

    # 4. 组装 Strata 启动参数（兼容原版自定义路径 & 新版托管参数）
    $s = $Plugin.strata
    $sProps = $s.PSObject.Properties.Name

    $launchArgs = @(
        "launch",
        "--family", $s.family,
        "--model", $s.model
    )

    if (-not $isManaged -and -not [string]::IsNullOrWhiteSpace($Plugin.localDir)) {
        $launchArgs += @("--model-path", $Plugin.localDir)
    }

    $launchArgs += @(
        "--context", $s.context,
        "--kv", $s.kv,
        "--vision", $s.vision
    )

    if ($sProps -contains "parallel" -and $null -ne $s.parallel) {
        $launchArgs += @("--parallel", "$($s.parallel)")
    }
    if ($sProps -contains "mtp" -and -not [string]::IsNullOrWhiteSpace($s.mtp)) {
        $launchArgs += @("--mtp", $s.mtp)
    }
    if ($sProps -contains "effort" -and -not [string]::IsNullOrWhiteSpace($s.effort)) {
        $launchArgs += @("--effort", $s.effort)
    }
    if ($sProps -contains "poolCores" -and -not [string]::IsNullOrWhiteSpace($s.poolCores)) {
        $launchArgs += @("--pool-cores", $s.poolCores)
    }
    if ($sProps -contains "tune" -and -not [string]::IsNullOrWhiteSpace($s.tune)) {
        $launchArgs += @("--tune", $s.tune)
    }

    if ($sProps -contains "sets" -and $s.sets) {
        foreach ($kvPair in $s.sets) {
            $launchArgs += @("--set", $kvPair)
        }
    }

    $launchArgs += @(
        "--access", $s.access,
        "--port", "$($s.port)"
    )

    if (($sProps -contains "noApiKey") -and $s.noApiKey) {
        $launchArgs += "--no-api-key"
    }

    $launchArgs += @(
        "--save-preset", $s.presetName,
        "--yes"
    )

    if (($sProps -contains "extraArgs") -and $s.extraArgs -and $s.extraArgs.Count -gt 0) {
        $launchArgs += $s.extraArgs
    }

    # 5. 设置国内镜像或代理环境（让 Strata 托管拉取直接吃全局设置）
    $oldHfEndpoint = $env:HF_ENDPOINT
    if ($Settings.download.preferredSource -eq "hf-mirror") {
        $env:HF_ENDPOINT = "https://hf-mirror.com"
        Apply-ProxyEnvironment -Settings $Settings -ForceDisable
        Write-Host "[网络] 已为 Strata 挂载 hf-mirror 国内镜像（直连）。" -ForegroundColor DarkCyan
    } else {
        Remove-Item Env:HF_ENDPOINT -ErrorAction SilentlyContinue
        Apply-ProxyEnvironment -Settings $Settings
    }

    Write-Host "`n[启动] 正在以稳态调优参数启动 Strata..." -ForegroundColor Green
    Write-Host ("strata " + ($launchArgs -join " ")) -ForegroundColor DarkGray
    Write-Host ""

    Show-ClientIntegrationGuide -Plugin $Plugin
    Write-Host ""

    try {
        & strata @launchArgs
        $script:StartModelLastResult = ($LASTEXITCODE -eq 0)
    } finally {
        if ($null -ne $oldHfEndpoint) {
            $env:HF_ENDPOINT = $oldHfEndpoint
        } else {
            Remove-Item Env:HF_ENDPOINT -ErrorAction SilentlyContinue
        }
        Apply-ProxyEnvironment -Settings $Settings
    }
}