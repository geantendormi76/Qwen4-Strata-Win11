# main.ps1
param(
    [string]$Run = ""
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot\core\Common.ps1"
. "$PSScriptRoot\core\StrataManager.ps1"
. "$PSScriptRoot\core\ModelDownloader.ps1"
. "$PSScriptRoot\core\Launcher.ps1"
. "$PSScriptRoot\core\PiManager.ps1"

$settings = Get-Settings
Apply-ProxyEnvironment -Settings $settings

# 支持命令行直启：Start.bat -Run qwen4-ud-iq4xs
if (-not [string]::IsNullOrWhiteSpace($Run)) {
    $plugins = @(Get-ModelPlugins)
    $target = $plugins | Where-Object { $_.id -eq $Run } | Select-Object -First 1
    if ($null -eq $target) {
        Write-Host "[错误] 未找到模型插件 ID: $Run" -ForegroundColor Red
        exit 1
    }
    Start-ModelWithStrata -Plugin $target -Settings $settings
    if (-not $script:StartModelLastResult) { exit 1 }
    exit 0
}

function Show-Header {
    param($Settings, $DefaultPlugin)
    Clear-Host
    $freeRam = Get-SystemFreeRamGB
    $totalRam = Get-SystemTotalRamGB
    $strataVer = (Get-StrataVersionText) -replace "\s*\(build.*$", ""
    $proxyTag = if ($Settings.proxy.enabled) { "开启 ($($Settings.proxy.url))" } else { "关闭 (国内镜像直连)" }

    $checkPort = if ($null -ne $DefaultPlugin) { [int]$DefaultPlugin.strata.port } else { 8080 }
    $svc = Get-LocalServiceStatus -Port $checkPort
    $svcTag = if ($svc.IsRunning) { "运行中 (端口 $($svc.Port) | $($svc.Process) PID:$($svc.Pid))" } else { "未启动 (端口 $($svc.Port) 空闲)" }
    $svcColor = if ($svc.IsRunning) { "Green" } else { "Yellow" }

    $pi = Get-PiStatus
    $piTag = if ($pi.PiInstalled) { "已安装 ($($pi.PiVersionText))" } else { "未安装 (菜单 [10] 可一键安装)" }
    $piColor = if ($pi.PiInstalled) { "Green" } else { "DarkGray" }

    $readyTag = "未知"
    if ($null -ne $DefaultPlugin) {
        $st = Get-ModelFilesStatus -Plugin $DefaultPlugin
        $readyTag = if ($st.IsReady) { "已就绪 ($($st.ReadyCount)/$($st.TotalCount))" } else { "未完整 ($($st.ReadyCount)/$($st.TotalCount))" }
    }

    Write-Host "======================================================================" -ForegroundColor Cyan
    Write-Host "   Qwen4-Strata-Win11 一键部署与管理控制台 (对齐 Qwen4Local)" -ForegroundColor Cyan
    Write-Host "======================================================================" -ForegroundColor Cyan
    Write-Host ("   硬件基准 : {0} | {1:N0}G 内存 (当前可用 {2:N2}G) | RTX 3060 12G" -f $Settings.hardware.cpu, $totalRam, $freeRam)
    Write-Host ("   Strata   : {0}" -f $strataVer)
    Write-Host ("   服务状态 : {0}" -f $svcTag) -ForegroundColor $svcColor
    Write-Host ("   Pi-Agent : {0}" -f $piTag) -ForegroundColor $piColor
    $tuning = Get-DownloadTuning -Settings $Settings
    $autoTag = if ($tuning.AutoSpeedTest) { "开" } else { "关" }
    Write-Host ("   下载源   : {0} | 并发 {1} | 自动测速: {2} | 代理: {3}" -f $Settings.download.preferredSource, $tuning.Connections, $autoTag, $proxyTag)
    if ($null -ne $DefaultPlugin) {
        Write-Host ("   默认模型 : {0} [{1}]" -f $DefaultPlugin.displayName, $readyTag) -ForegroundColor Green
    }
    Write-Host "======================================================================" -ForegroundColor Cyan
}

while ($true) {
    $settings = Get-Settings
    $defaultPlugin = Get-DefaultModelPlugin -Settings $settings
    Show-Header -Settings $settings -DefaultPlugin $defaultPlugin

    Write-Host ""
    Write-Host "  [1] 一键启动默认模型 ($($defaultPlugin.id))" -ForegroundColor Green
    Write-Host "  [2] 选择模型插件并启动 (支持未来扩展更多 Qwen4 量化)"
    Write-Host "  [3] 下载 / 校验模型文件 (自动测速选集优镜像) (当前源: $($settings.download.preferredSource))"
    Write-Host "  [4] 安装 / 更新 Strata 引擎"
    Write-Host "  [5] 环境与模型目录自检 (strata / nvidia-smi / RAM / 文件)"
    Write-Host "  [6] 停止当前 Strata / llama-server 服务"
    Write-Host "  [7] 切换模型下载镜像源 + 实测带宽 (ModelScope / HF-Mirror / HuggingFace)"
    Write-Host "  [8] 开关本地代理 (当前: $(if($settings.proxy.enabled){'开启'}else{'关闭'}))"
    Write-Host "  [9] 查看 API 与客户端对接参数"
    Write-Host "  [10] Pi-Agent 管理中心 (安装 / 同步配置与插件 / 启动)"
    Write-Host "  [0] 退出"
    Write-Host ""

    $choice = Read-Host "请输入操作编号"

    switch ($choice) {
        "1" {
            if ($null -eq $defaultPlugin) {
                Write-Host "[错误] plugins\models\ 下没有可用插件。" -ForegroundColor Red
            } else {
                Start-ModelWithStrata -Plugin $defaultPlugin -Settings $settings
            }
            Wait-KeyReturn
        }
        "2" {
            $plugins = @(Get-ModelPlugins)
            if ($plugins.Count -eq 0) {
                Write-Host "[错误] 未找到任何模型插件。" -ForegroundColor Red
                Wait-KeyReturn
                continue
            }
            Write-Host "`n可用模型插件列表：" -ForegroundColor Cyan
            for ($i = 0; $i -lt $plugins.Count; $i++) {
                $st = Get-ModelFilesStatus -Plugin $plugins[$i]
                $tag = if ($st.IsReady) { "就绪" } else { "缺文件" }
                Write-Host ("  [{0}] {1} | {2} [{3}]" -f ($i + 1), $plugins[$i].id, $plugins[$i].displayName, $tag)
            }
            $sel = Read-Host "请选择序号 (回车取消)"
            if ($sel -match "^\d+$") {
                $idx = [int]$sel - 1
                if ($idx -ge 0 -and $idx -lt $plugins.Count) {
                    Start-ModelWithStrata -Plugin $plugins[$idx] -Settings $settings
                }
            }
            Wait-KeyReturn
        }
        "3" {
            $plugins = @(Get-ModelPlugins)
            $target = $defaultPlugin
            if ($plugins.Count -gt 1) {
                Write-Host "`n选择要下载/校验的模型插件：" -ForegroundColor Cyan
                for ($i = 0; $i -lt $plugins.Count; $i++) {
                    Write-Host ("  [{0}] {1}" -f ($i + 1), $plugins[$i].displayName)
                }
                $sel = Read-Host "输入序号 (直接回车默认 $($defaultPlugin.id))"
                if ($sel -match "^\d+$") {
                    $idx = [int]$sel - 1
                    if ($idx -ge 0 -and $idx -lt $plugins.Count) { $target = $plugins[$idx] }
                }
            }
            if ($null -ne $target) {
                Invoke-ModelDownload -Plugin $target -Settings $settings | Out-Null
            } else {
                Write-Host "[错误] 未找到任何可用的模型插件 (plugins\models\ 目录为空)，无法下载。" -ForegroundColor Red
            }
            Wait-KeyReturn
        }
        "4" {
            Invoke-StrataInstallOrUpdate -Settings $settings
            Wait-KeyReturn
        }
        "5" {
            Invoke-EnvironmentSelfCheck -Settings $settings
            Wait-KeyReturn
        }
        "6" {
            $preset = if ($null -ne $defaultPlugin) { $defaultPlugin.strata.presetName } else { "qwen4-iq4xs" }
            $port = if ($null -ne $defaultPlugin) { [int]$defaultPlugin.strata.port } else { 8080 }
            Stop-ConflictingServices -PresetName $preset -Port $port
            Write-Host "[完成] 清理操作执行完毕。" -ForegroundColor Green
            Wait-KeyReturn
        }
        "7" {
            Write-Host "`n选择默认下载源：" -ForegroundColor Cyan
            Write-Host "  [1] modelscope  (https://modelscope.cn，魔搭国内 CDN，中国大陆推荐)"
            Write-Host "  [2] hf-mirror  (https://hf-mirror.com，HF 镜像，现已回源到境外，国内通常很慢)"
            Write-Host "  [3] huggingface (https://huggingface.co，官方源，需开代理)"
            Write-Host "  [4] 不切源，只现在实测一次各源真实带宽"
            Write-Host "  [5] 切换自动测速选源开关 (当前: $(if((Get-DownloadTuning -Settings $settings).AutoSpeedTest){'开'}else{'关'}))"
            $srcChoice = Read-Host "请选择"
            if (@("1", "2", "3", "4", "5") -notcontains $srcChoice) {
                Write-Host "[取消] 未修改。" -ForegroundColor Yellow
                Wait-KeyReturn
            } else {
                switch ($srcChoice) {
                    "1" { $settings.download.preferredSource = "modelscope" }
                    "2" { $settings.download.preferredSource = "hf-mirror" }
                    "3" { $settings.download.preferredSource = "huggingface" }
                    "5" {
                        $cur = (Get-DownloadTuning -Settings $settings).AutoSpeedTest
                        $settings.download | Add-Member -NotePropertyName autoSpeedTest -NotePropertyValue (-not $cur) -Force
                    }
                }
                Save-Settings -Settings $settings
                Write-Host "[完成] 下载源: $($settings.download.preferredSource) | 自动测速: $(if((Get-DownloadTuning -Settings $settings).AutoSpeedTest){'开'}else{'关'})" -ForegroundColor Green

                if ($srcChoice -ne "5" -and $null -ne $defaultPlugin -and -not (Test-IsManagedByStrata -Plugin $defaultPlugin)) {
                    $probeFile = @($defaultPlugin.files)[0]
                    if ($null -ne $probeFile) {
                        Write-Host ""
                        $sel = Select-BestDownloadSource -Settings $settings -Repo $defaultPlugin.repo `
                            -RemotePath $probeFile.remotePath -PreferredKey $settings.download.preferredSource -Force
                        if ($sel.Switched) {
                            Write-Host "[建议] 把默认源改成实测最快的 $($sel.BestKey) 可省很多时间" -ForegroundColor Yellow
                        }
                    }
                }
                Wait-KeyReturn
            }
        }
        "8" {
            $settings.proxy.enabled = -not $settings.proxy.enabled
            Save-Settings -Settings $settings
            Apply-ProxyEnvironment -Settings $settings
            Write-Host "[完成] 代理状态已切换为: $(if($settings.proxy.enabled){'开启 (' + $settings.proxy.url + ')'}else{'关闭'})" -ForegroundColor Green
            Wait-KeyReturn
        }
        "9" {
            if ($null -ne $defaultPlugin) {
                Show-ClientIntegrationGuide -Plugin $defaultPlugin
            }
            Wait-KeyReturn
        }
        "10" {
            Show-PiMenu -Settings $settings
        }
        "0" {
            exit 0
        }
    }
}
