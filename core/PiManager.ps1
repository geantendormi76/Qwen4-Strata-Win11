# core\PiManager.ps1
# Pi-Agent 一键部署集成模块（100% Windows PowerShell 5.1 兼容，不使用任何 PS7 专有语法）

function Get-PiAgentDir {
    return (Join-Path $env:USERPROFILE ".pi\agent")
}

function Get-PiStatus {
    $result = [PSCustomObject]@{
        PiInstalled   = $false
        PiVersionText = "未安装"
        NodeInstalled = $false
        NodeVersion   = ""
        GitInstalled  = $false
        ConfigDir     = (Get-PiAgentDir)
        ModelsJson    = $false
        SettingsJson  = $false
        McpJson       = $false
    }

    if ($null -ne (Get-Command "pi" -ErrorAction SilentlyContinue)) {
        $result.PiInstalled = $true
        try {
            # PS 5.1 + ErrorActionPreference=Stop 下原生命令 stderr 会抛 NativeCommandError，临时降级
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $v = (& pi --version 2>$null | Select-Object -First 1)
            $ErrorActionPreference = $prevEap
            if (-not [string]::IsNullOrWhiteSpace("$v")) {
                $result.PiVersionText = ([string]$v).Trim()
            } else {
                $result.PiVersionText = "已安装"
            }
        } catch {
            $ErrorActionPreference = $prevEap
            $result.PiVersionText = "已安装"
        }
    }

    if ($null -ne (Get-Command "node" -ErrorAction SilentlyContinue)) {
        $result.NodeInstalled = $true
        try {
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $nv = (& node --version 2>$null | Select-Object -First 1)
            $ErrorActionPreference = $prevEap
            if (-not [string]::IsNullOrWhiteSpace("$nv")) { $result.NodeVersion = ([string]$nv).Trim() }
        } catch {
            $ErrorActionPreference = $prevEap
        }
    }

    $result.GitInstalled = ($null -ne (Get-Command "git" -ErrorAction SilentlyContinue))

    $cfgDir = $result.ConfigDir
    $result.ModelsJson   = Test-Path (Join-Path $cfgDir "models.json")
    $result.SettingsJson = Test-Path (Join-Path $cfgDir "settings.json")
    $result.McpJson      = Test-Path (Join-Path $cfgDir "mcp.json")

    return $result
}

function Install-OrUpdatePi {
    Write-Host ""
    Write-Host "  安装 / 更新 Pi-Agent 本体：" -ForegroundColor Cyan
    Write-Host "  [1] 官方安装脚本 (pi.dev，自动带 Node.js，需要能访问外网/GitHub)"
    Write-Host "  [2] npm 国内镜像安装 (需本机已有 Node.js/npm，走 npmmirror 高速源)"
    $c = Read-Host "请选择 (0 返回)"

    if ($c -eq "1") {
        Write-Host "[提示] 若 GitHub 直连超时，请先回主菜单按 [8] 开启代理后重试。" -ForegroundColor Yellow
        try {
            $installScript = Invoke-RestMethod -Uri "https://pi.dev/install.ps1" -TimeoutSec 120
            Invoke-Expression $installScript
        } catch {
            Write-Host "[错误] 官方安装脚本下载或执行失败: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host "       可尝试：回主菜单按 [8] 开启代理后重试，或改用方式 [2]。" -ForegroundColor Yellow
            return
        }
    } elseif ($c -eq "2") {
        if ($null -eq (Get-Command "npm" -ErrorAction SilentlyContinue)) {
            Write-Host "[错误] 本机未检测到 npm (Node.js)。请改用方式 [1] 官方脚本安装（会自动带 Node.js）。" -ForegroundColor Red
            return
        }
        Write-Host "[安装] 正在通过 npmmirror 国内镜像全局安装 pi-coding-agent ..." -ForegroundColor Cyan
        & npm install -g --ignore-scripts "@earendil-works/pi-coding-agent" --registry=https://registry.npmmirror.com
        if ($LASTEXITCODE -ne 0) {
            Write-Host "[错误] npm 安装失败 (退出码 $LASTEXITCODE)，请检查网络后重试。" -ForegroundColor Red
            return
        }
    } else {
        return
    }

    # 安装器/npm 全局目录可能写注册表 PATH，当前进程不会自动感知，主动刷新
    $env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')

    $status = Get-PiStatus
    if ($status.PiInstalled) {
        Write-Host "[完成] Pi-Agent 已就绪: $($status.PiVersionText)" -ForegroundColor Green
    } else {
        Write-Host "[警告] 安装流程已结束，但当前会话仍未找到 pi 命令。" -ForegroundColor Yellow
        Write-Host "       请关闭本窗口，重新双击 Start.bat 后再试。" -ForegroundColor Yellow
    }
}

function Sync-PiConfigAndPackages {
    param([Parameter(Mandatory = $true)]$Settings)

    $piDir = Get-PiAgentDir
    $tplDir = Join-Path (Split-Path -Parent $PSScriptRoot) "plugins\pi"

    if (-not (Test-Path $tplDir)) {
        Write-Host "[错误] 模板目录不存在: $tplDir" -ForegroundColor Red
        return $false
    }

    if (-not (Test-Path $piDir)) {
        New-Item -ItemType Directory -Path $piDir -Force | Out-Null
    }

    # 1) 已有配置先备份（绝不触碰 auth.json 等其它文件）
    $existing = @("models.json", "settings.json", "mcp.json") | Where-Object { Test-Path (Join-Path $piDir $_) }
    if (@($existing).Count -gt 0) {
        $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
        $backupDir = Join-Path $piDir "backup_$stamp"
        New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
        foreach ($f in $existing) {
            Copy-Item -Path (Join-Path $piDir $f) -Destination (Join-Path $backupDir $f) -Force
        }
        Write-Host "[备份] 原有配置已备份到: $backupDir" -ForegroundColor Green
    }

    # 2) 写入配置，models.json 的端口与当前默认模型插件对齐
    $defaultPlugin = Get-DefaultModelPlugin -Settings $Settings
    $port = if ($null -ne $defaultPlugin) { [int]$defaultPlugin.strata.port } else { 8080 }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    $modelsTplPath = Join-Path $tplDir "models.json"
    if (Test-Path $modelsTplPath) {
        $models = Get-Content -Path $modelsTplPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($providerName in $models.providers.PSObject.Properties.Name) {
            $provider = $models.providers.$providerName
            if ($provider.baseUrl -and $provider.baseUrl -match "://([^:/]+):\d+/") {
                $provider.baseUrl = $provider.baseUrl -replace "://([^:/]+):\d+/", "://`$1:$port/"
            }
        }
        [System.IO.File]::WriteAllText((Join-Path $piDir "models.json"), ($models | ConvertTo-Json -Depth 20), $utf8NoBom)
        Write-Host "[写入] models.json (baseUrl 端口已对齐为 $port)" -ForegroundColor Green
    }

    foreach ($f in @("settings.json", "mcp.json")) {
        $tplPath = Join-Path $tplDir $f
        if (Test-Path $tplPath) {
            Copy-Item -Path $tplPath -Destination (Join-Path $piDir $f) -Force
            Write-Host "[写入] $f" -ForegroundColor Green
        }
    }

    # 3) 安装推荐插件包
    $settingsTplPath = Join-Path $tplDir "settings.json"
    $packages = @()
    if (Test-Path $settingsTplPath) {
        $settingsJson = Get-Content -Path $settingsTplPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $packages = @($settingsJson.packages)
    }
    if ($packages.Count -eq 0) {
        Write-Host "[提示] 模板中没有 packages 列表，跳过插件安装。" -ForegroundColor Yellow
        return $true
    }

    # 刷新 PATH 后再检测 pi（刚装完的场景）
    $env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')
    if ($null -eq (Get-Command "pi" -ErrorAction SilentlyContinue)) {
        Write-Host "[提示] 当前会话未检测到 pi 命令，已跳过插件安装。" -ForegroundColor Yellow
        Write-Host "       请关闭本窗口重新打开 Start.bat，再回到这里执行一次 [2] 即可补装插件。" -ForegroundColor Yellow
        return $true
    }

    foreach ($pkg in $packages) {
        if ([string]::IsNullOrWhiteSpace("$pkg")) { continue }
        if ($pkg -like "git:*") {
            if (-not (Get-Command "git" -ErrorAction SilentlyContinue)) {
                Write-Host "[跳过] 包 $pkg 需要 git，但本机未安装 git。" -ForegroundColor Yellow
                continue
            }
            Write-Host "[提示] git: 包需要从 GitHub 拉取，若超时请先回主菜单按 [8] 开启代理。" -ForegroundColor Yellow
        }
        Write-Host "[插件] 正在安装: $pkg ..." -ForegroundColor Cyan
        & pi install $pkg
        if ($LASTEXITCODE -ne 0) {
            Write-Host "[警告] 插件安装失败 (退出码 $LASTEXITCODE): $pkg，可稍后重试。" -ForegroundColor Yellow
        }
    }

    Write-Host "[完成] 配置同步与插件安装流程结束。" -ForegroundColor Green
    return $true
}

function Show-PiMenu {
    param([Parameter(Mandatory = $true)]$Settings)

    while ($true) {
        $status = Get-PiStatus
        Write-Host ""
        Write-Host "==================== Pi-Agent 管理中心 ====================" -ForegroundColor Cyan
        Write-Host ("  Pi 本体 : {0}" -f $(if ($status.PiInstalled) { $status.PiVersionText } else { "未安装" })) -ForegroundColor $(if ($status.PiInstalled) { "Green" } else { "Yellow" })
        Write-Host ("  Node   : {0}" -f $(if ($status.NodeInstalled) { $status.NodeVersion } else { "未安装 (官方脚本会自动携带)" })) -ForegroundColor $(if ($status.NodeInstalled) { "Green" } else { "DarkGray" })
        Write-Host ("  Git    : {0}" -f $(if ($status.GitInstalled) { "可用" } else { "未安装" })) -ForegroundColor $(if ($status.GitInstalled) { "Green" } else { "Yellow" })
        Write-Host ("  配置目录: {0}" -f $status.ConfigDir) -ForegroundColor DarkGray
        Write-Host ("  已写入配置: models.json={1} settings.json={2} mcp.json={3}" -f $(if ($status.ModelsJson) { "有" } else { "无" }), $(if ($status.SettingsJson) { "有" } else { "无" }), $(if ($status.McpJson) { "有" } else { "无" })) -ForegroundColor DarkGray
        Write-Host "============================================================" -ForegroundColor Cyan
        Write-Host ""
        Write-Host "  [1] 安装 / 更新 Pi-Agent 本体"
        Write-Host "  [2] 一键写入 Pi 本地模型配置并安装 4 个推荐插件"
        Write-Host "  [3] 启动 Pi-Agent 对话 (需先启动本地模型服务)"
        Write-Host "  [0] 返回主菜单"
        Write-Host ""
        $c = Read-Host "请输入操作编号"

        switch ($c) {
            "1" {
                Install-OrUpdatePi
                Wait-KeyReturn
            }
            "2" {
                Sync-PiConfigAndPackages -Settings $Settings
                Wait-KeyReturn
            }
            "3" {
                $defaultPlugin = Get-DefaultModelPlugin -Settings $Settings
                $port = if ($null -ne $defaultPlugin) { [int]$defaultPlugin.strata.port } else { 8080 }
                $svc = Get-LocalServiceStatus -Port $port
                if (-not $svc.IsRunning) {
                    Write-Host "[提示] 本地模型服务 (端口 $port) 尚未启动。" -ForegroundColor Yellow
                    Write-Host "       请先回主菜单按 [1] 启动模型，再来这里启动 Pi-Agent。" -ForegroundColor Yellow
                    Wait-KeyReturn
                    continue
                }
                $env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')
                if ($null -eq (Get-Command "pi" -ErrorAction SilentlyContinue)) {
                    Write-Host "[提示] 尚未安装 Pi-Agent，请先选 [1] 安装。" -ForegroundColor Yellow
                    Wait-KeyReturn
                    continue
                }
                $workDir = Read-Host "请输入 Pi 工作目录 (直接回车使用当前目录)"
                if ([string]::IsNullOrWhiteSpace($workDir)) { $workDir = (Get-Location).Path }
                if (-not (Test-Path $workDir)) {
                    New-Item -ItemType Directory -Path $workDir -Force | Out-Null
                }
                Write-Host "[启动] 在 $workDir 启动 Pi-Agent ... (Ctrl+C 退出)" -ForegroundColor Green
                Push-Location $workDir
                try {
                    pi
                } finally {
                    Pop-Location
                }
                Wait-KeyReturn
            }
            "0" {
                return
            }
        }
    }
}