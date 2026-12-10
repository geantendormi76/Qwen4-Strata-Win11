# core\Common.ps1
[Console]::InputEncoding = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

$script:ProjectRoot = Split-Path -Parent $PSScriptRoot
$script:SettingsPath = Join-Path $script:ProjectRoot "config\settings.json"
$script:PluginsDir = Join-Path $script:ProjectRoot "plugins\models"

function Get-Settings {
    if (-not (Test-Path $script:SettingsPath)) {
        throw "未找到全局配置文件: $script:SettingsPath"
    }
    return (Get-Content -Path $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Save-Settings {
    param([Parameter(Mandatory = $true)]$Settings)
    $json = $Settings | ConvertTo-Json -Depth 10
    $json = Format-JsonText -Json $json
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($script:SettingsPath, $json, $utf8NoBom)
}

# Windows PowerShell 5.1 的 ConvertTo-Json 会输出奇怪的 4 空格缩进和 '":  '
# 这里重新缩排成 2 空格，让用户能用记事本直接手改配置文件
function Format-JsonText {
    param([string]$Json)
    if ([string]::IsNullOrWhiteSpace($Json)) { return $Json }

    $lines = $Json -split "`r?`n"
    $out = New-Object System.Collections.Generic.List[string]
    $depth = 0
    foreach ($line in $lines) {
        $t = $line.Trim()
        if ($t.Length -eq 0) { continue }
        if ($t -match '^[}\]]') { $depth-- }
        if ($depth -lt 0) { $depth = 0 }
        $t = [regex]::Replace($t, '":\s+', '": ')
        $out.Add((' ' * ($depth * 2)) + $t)
        if ($t -match '[{\[]$') { $depth++ }
    }
    return ($out -join "`r`n")
}

function Apply-ProxyEnvironment {
    param(
        [Parameter(Mandatory = $true)]$Settings,
        [switch]$ForceDisable
    )
    if (-not $ForceDisable -and $Settings.proxy.enabled -and $Settings.proxy.url) {
        # 大小写都设置：aria2c / curl 等工具在部分环境下优先读取小写变量
        $env:HTTP_PROXY  = $Settings.proxy.url
        $env:HTTPS_PROXY = $Settings.proxy.url
        $env:http_proxy  = $Settings.proxy.url
        $env:https_proxy = $Settings.proxy.url
    } else {
        foreach ($v in @("HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy")) {
            Remove-Item "Env:$v" -ErrorAction SilentlyContinue
        }
    }
}

function Get-ModelPlugins {
    if (-not (Test-Path $script:PluginsDir)) {
        return @()
    }
    $files = Get-ChildItem -Path $script:PluginsDir -Filter "*.json" -File |
        Where-Object { -not $_.Name.StartsWith("_") }

    $plugins = @()
    foreach ($f in $files) {
        try {
            $obj = Get-Content -Path $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($obj.enabled -eq $true) {
                $plugins += $obj
            }
        } catch {
            Write-Host "[警告] 模型插件解析失败: $($f.Name) - $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    return ($plugins | Sort-Object -Property sortOrder, id)
}

function Get-DefaultModelPlugin {
    param([Parameter(Mandatory = $true)]$Settings)
    $plugins = @(Get-ModelPlugins)
    if ($plugins.Count -eq 0) { return $null }
    $match = $plugins | Where-Object { $_.id -eq $Settings.defaultModelPluginId } | Select-Object -First 1
    if ($null -ne $match) { return $match }
    return $plugins[0]
}

function Get-SystemFreeRamGB {
    $os = Get-CimInstance Win32_OperatingSystem
    return [math]::Round($os.FreePhysicalMemory / 1MB, 2)
}

function Get-SystemTotalRamGB {
    $os = Get-CimInstance Win32_OperatingSystem
    return [math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
}

function Wait-KeyReturn {
    Write-Host ""
    Read-Host "按回车键返回主菜单" | Out-Null
}
