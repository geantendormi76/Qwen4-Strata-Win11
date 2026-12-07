# core\Launcher.ps1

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

    # 双重结果机制：返回值 [bool] + 脚本变量（调用方可不捕获输出流，避免吞掉 strata 日志）
    $script:StartModelLastResult = $false

    if (-not (Test-StrataInstalled)) {
        Write-Host "[错误] 未检测到 strata 命令，请先在主菜单选择 [4] 安装 Strata 引擎。" -ForegroundColor Red
        return $false
    }

    # 1. 校验模型文件是否完整
    $fileStatus = Get-ModelFilesStatus -Plugin $Plugin
    if (-not $fileStatus.IsReady) {
        Write-Host "[警告] 检测到模型目录缺少文件或文件不完整：$($Plugin.localDir)" -ForegroundColor Yellow
        $fileStatus.Details | Format-Table FileName, SizeGB, IsValid -AutoSize
        $ans = Read-Host "是否立即通过 [$($Settings.download.preferredSource)] 下载补全？(Y/n)"
        if ($ans -notmatch "^[nN]$") {
            $ok = Invoke-ModelDownload -Plugin $Plugin -Settings $Settings
            if (-not $ok) { return $false }
        } else {
            return $false
        }
    }

    # 2. 清理可能冲突的旧进程（对齐 qwen4.ps1，并等待内存完全回收）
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

    # 3. 开机前物理内存门禁检测（防止差 1-2GB 悄悄退化成 33 tok/s 读盘模式）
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
            return $false
        }
    }

    # 4. 组装完全对齐 qwen4.ps1 的 Strata 启动参数
    $s = $Plugin.strata
    $launchArgs = @(
        "launch",
        "--family", $s.family,
        "--model", $s.model,
        "--model-path", $Plugin.localDir,
        "--context", $s.context,
        "--kv", $s.kv,
        "--vision", $s.vision,
        "--parallel", "$($s.parallel)",
        "--mtp", $s.mtp,
        "--effort", $s.effort,
        "--pool-cores", $s.poolCores
    )

    foreach ($kvPair in $s.sets) {
        $launchArgs += @("--set", $kvPair)
    }

    $launchArgs += @(
        "--access", $s.access,
        "--port", "$($s.port)"
    )

    if ($s.noApiKey) {
        $launchArgs += "--no-api-key"
    }

    $launchArgs += @(
        "--save-preset", $s.presetName,
        "--yes"
    )

    if ($s.extraArgs -and $s.extraArgs.Count -gt 0) {
        $launchArgs += $s.extraArgs
    }

    Write-Host "`n[启动] 正在以稳态调优参数启动 Strata..." -ForegroundColor Green
    Write-Host ("strata " + ($launchArgs -join " ")) -ForegroundColor DarkGray
    Write-Host ""

    Show-ClientIntegrationGuide -Plugin $Plugin
    Write-Host ""

    & strata @launchArgs
    $script:StartModelLastResult = $true
    return $true
}