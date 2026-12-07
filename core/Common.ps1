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
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($script:SettingsPath, $json, $utf8NoBom)
}

function Apply-ProxyEnvironment {
    param(
        [Parameter(Mandatory = $true)]$Settings,
        [switch]$ForceDisable
    )
    if (-not $ForceDisable -and $Settings.proxy.enabled -and $Settings.proxy.url) {
        $env:HTTP_PROXY = $Settings.proxy.url
        $env:HTTPS_PROXY = $Settings.proxy.url
    } else {
        Remove-Item Env:HTTP_PROXY -ErrorAction SilentlyContinue
        Remove-Item Env:HTTPS_PROXY -ErrorAction SilentlyContinue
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