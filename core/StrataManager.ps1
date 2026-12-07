# core\StrataManager.ps1

function Test-StrataInstalled {
    return ($null -ne (Get-Command "strata" -ErrorAction SilentlyContinue))
}

function Get-StrataVersionText {
    if (-not (Test-StrataInstalled)) {
        return "未安装"
    }
    try {
        # PS 5.1 + ErrorActionPreference=Stop 下，原生命令 stderr 会抛 NativeCommandError，临时降级
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $ver = (& strata --version 2>$null | Select-Object -First 1)
        $ErrorActionPreference = $prevEap
        if ([string]::IsNullOrWhiteSpace($ver)) { return "已安装" }
        return ([string]$ver).Trim()
    } catch {
        $ErrorActionPreference = $prevEap
        return "已安装"
    }
}

function Get-LocalServiceStatus {
    param([int]$Port = 8080)
    $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($conn) {
        $proc = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
        $name = if ($proc) { $proc.ProcessName } else { "unknown" }
        return [PSCustomObject]@{
            IsRunning = $true
            Port      = $Port
            Pid       = $conn.OwningProcess
            Process   = $name
        }
    }
    return [PSCustomObject]@{
        IsRunning = $false
        Port      = $Port
        Pid       = $null
        Process   = ""
    }
}

function Stop-ConflictingServices {
    param(
        [string]$PresetName = "qwen4-iq4xs",
        [int]$Port = 8080
    )
    Write-Host "[清理] 正在停止可能冲突的旧推理进程..." -ForegroundColor Cyan
    Stop-Process -Name "llama-server" -Force -ErrorAction SilentlyContinue

    if (Test-StrataInstalled) {
        try {
            & strata launch --stop --preset $PresetName 2>$null | Out-Null
        } catch {}
    }

    $listening = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    if ($listening) {
        foreach ($conn in $listening) {
            $proc = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
            if ($proc) {
                Write-Host "[警告] 端口 $Port 当前被进程 [$($proc.ProcessName) PID:$($proc.Id)] 占用。" -ForegroundColor Yellow
                $ans = Read-Host "是否强制结束该占用进程？(y/N)"
                if ($ans -match "^[yY]$") {
                    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Milliseconds 500
                }
            }
        }
    }
}

function Invoke-StrataInstallOrUpdate {
    param([Parameter(Mandatory = $true)]$Settings)

    $useProxy = $Settings.proxy.enabled
    if (-not $useProxy) {
        Write-Host "[提示] Strata 安装/更新脚本托管在 GitHub。" -ForegroundColor Yellow
        Write-Host "       当前代理处于【关闭】状态，若直连 GitHub 超时可临时挂载 $($Settings.proxy.url)。" -ForegroundColor Yellow
        $ans = Read-Host "是否本次临时开启代理 ($($Settings.proxy.url)) 访问 GitHub？(y/N)"
        if ($ans -match "^[yY]$") {
            $env:HTTP_PROXY = $Settings.proxy.url
            $env:HTTPS_PROXY = $Settings.proxy.url
        } else {
            Apply-ProxyEnvironment -Settings $Settings -ForceDisable
        }
    } else {
        Apply-ProxyEnvironment -Settings $Settings
    }

    try {
        if (-not (Test-StrataInstalled)) {
            Write-Host "[安装] 正在从 GitHub 下载并安装 Strata..." -ForegroundColor Cyan
            $scriptText = Invoke-RestMethod -Uri $Settings.strata.installUrl -TimeoutSec 120
            Invoke-Expression $scriptText
        } else {
            Write-Host "[更新] 检测到 Strata 已安装，正在执行 strata update..." -ForegroundColor Cyan
            & strata update
        }
    } catch {
        Write-Host "[错误] 安装或更新 Strata 失败: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "       建议检查网络连通性，或在主菜单开启 7890 代理后重试。" -ForegroundColor Yellow
    } finally {
        Apply-ProxyEnvironment -Settings $Settings
    }

    # 安装器通常只写注册表 PATH，当前进程不会自动感知，这里主动刷新并回验
    $env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')
    if (Test-StrataInstalled) {
        $strataCmd = Get-Command "strata" -ErrorAction SilentlyContinue
        Write-Host "[完成] 已检测到 strata 命令: $($strataCmd.Source)" -ForegroundColor Green
        Write-Host ("       版本: {0}" -f (Get-StrataVersionText)) -ForegroundColor Green
    } else {
        Write-Host "[警告] 安装流程已结束，但当前会话仍未找到 strata 命令。" -ForegroundColor Yellow
        Write-Host "       请关闭本窗口，重新双击 Start.bat 后再试。" -ForegroundColor Yellow
    }
}

function Invoke-EnvironmentSelfCheck {
    param([Parameter(Mandatory = $true)]$Settings)

    Write-Host "==================== 系统与 Strata 环境自检 ====================" -ForegroundColor Cyan
    Write-Host "[1] Strata 版本:" -ForegroundColor Green
    if (Test-StrataInstalled) {
        & strata --version
    } else {
        Write-Host "    未检测到 strata 命令，请先执行菜单 [4] 安装 Strata。" -ForegroundColor Red
    }

    Write-Host "`n[2] GPU 显卡状态 (nvidia-smi):" -ForegroundColor Green
    if (Get-Command "nvidia-smi" -ErrorAction SilentlyContinue) {
        $gpuRaw = (& nvidia-smi --query-gpu=name,driver_version,memory.total,memory.free --format=csv,noheader | Select-Object -First 1)
        if ($gpuRaw) {
            $parts = $gpuRaw -split ",\s*"
            Write-Host ("    型号: {0} | 驱动: {1} | 总显存: {2} | 当前剩余: {3}" -f $parts[0], $parts[1], $parts[2], $parts[3])
        }
    } else {
        Write-Host "    未找到 nvidia-smi，请确认 NVIDIA 驱动已正确安装。" -ForegroundColor Yellow
    }

    Write-Host "`n[3] 物理内存与处理器:" -ForegroundColor Green
    $totalRam = Get-SystemTotalRamGB
    $freeRam = Get-SystemFreeRamGB
    $cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name
    Write-Host ("    CPU : {0}" -f $cpu)
    Write-Host ("    RAM : 总计 {0:N2} GB | 当前可用 {1:N2} GB" -f $totalRam, $freeRam)

    Write-Host "`n[4] 已注册模型插件与本地文件状态:" -ForegroundColor Green
    $plugins = @(Get-ModelPlugins)
    foreach ($p in $plugins) {
        $status = Get-ModelFilesStatus -Plugin $p
        $prepDir = Join-Path $p.localDir "prepared"
        $prepTag = if (Test-Path $prepDir) { "含 prepared 缓存" } else { "首次启动将自动生成 prepared" }
        Write-Host ("    - [{0}] {1}" -f $p.id, $p.localDir)
        Write-Host ("      就绪: {0} ({1}/{2} 文件完整 | {3})" -f $status.IsReady, $status.ReadyCount, $status.TotalCount, $prepTag)
    }

    Write-Host "`n[5] 本地推理服务运行状态:" -ForegroundColor Green
    $defaultPlugin = Get-DefaultModelPlugin -Settings $Settings
    $checkPort = if ($null -ne $defaultPlugin) { [int]$defaultPlugin.strata.port } else { 8080 }
    $svc = Get-LocalServiceStatus -Port $checkPort
    if ($svc.IsRunning) {
        Write-Host ("    运行中 | 端口: {0} | 进程: {1} (PID: {2})" -f $svc.Port, $svc.Process, $svc.Pid) -ForegroundColor Green
    } else {
        Write-Host ("    未启动 (端口 {0} 空闲)" -f $svc.Port) -ForegroundColor DarkGray
    }
    Write-Host "================================================================" -ForegroundColor Cyan
}