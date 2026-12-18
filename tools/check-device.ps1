<#
.SYNOPSIS
    鸿蒙真机连接诊断。

.DESCRIPTION
    排查 "hdc list targets 看不到真机" 的常见原因，逐项给出结论和下一步动作。

    检查顺序（从最基础到最细）：
      1. hdc 工具本身可用吗
      2. 当前能看到哪些目标（模拟器/真机）
      3. Windows 有没有枚举到 USB 设备（这是关键分水岭）
      4. 有没有华为/Android 的 VID
      5. 设备驱动装没装好
      6. 最近有没有 USB 插入事件

    用法：
      pwsh -File tools/check-device.ps1
      插拔一次设备后再跑，对比第 6 项
#>

$ErrorActionPreference = 'Continue'

function Section($t) {
    Write-Host ""
    Write-Host "=== $t ===" -ForegroundColor Cyan
}

function Ok($t)   { Write-Host "  [OK]   $t" -ForegroundColor Green }
function Bad($t)  { Write-Host "  [FAIL] $t" -ForegroundColor Red }
function Warn($t) { Write-Host "  [WARN] $t" -ForegroundColor Yellow }
function Info($t) { Write-Host "         $t" -ForegroundColor Gray }

# ---------------------------------------------------------------- 1. hdc
Section "1. hdc 工具"

$hdcCandidates = @()
if ($env:DEVECO_SDK_HOME) {
    $hdcCandidates += (Join-Path $env:DEVECO_SDK_HOME "default\openharmony\toolchains\hdc.exe")
    $hdcCandidates += (Join-Path $env:DEVECO_SDK_HOME "toolchains\hdc.exe")
}
if ($env:DEVECO_HOME) {
    $hdcCandidates += (Join-Path $env:DEVECO_HOME "sdk\default\openharmony\toolchains\hdc.exe")
}
$hdcCandidates += @(
    "$env:LOCALAPPDATA\Huawei\Sdk\harmonyos\toolchains\hdc.exe",
    "$env:ProgramFiles\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe",
    "$env:ProgramFiles\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe"
)
$hdc = $null
foreach ($p in $hdcCandidates) {
    if (Test-Path $p) { $hdc = $p; break }
}
if ($null -eq $hdc) {
    $cmd = Get-Command hdc -ErrorAction SilentlyContinue
    if ($cmd) { $hdc = $cmd.Source }
}

if ($null -eq $hdc) {
    Bad "没找到 hdc.exe"
    Info "装 DevEco Studio 或在 SDK Manager 里勾 OpenHarmony SDK"
    exit 1
}
Ok "hdc = $hdc"

# ---------------------------------------------------------------- 2. targets
Section "2. hdc list targets"

$targets = & $hdc list targets 2>&1
$targetLines = @($targets | Where-Object { $_ -and $_.Trim() -ne '' -and $_ -notmatch 'Empty' })

if ($targetLines.Count -eq 0) {
    Bad "没有任何目标（连模拟器都没起）"
} else {
    foreach ($t in $targetLines) {
        if ($t -match '127\.0\.0\.1|emulator') {
            Ok "模拟器: $t"
        } else {
            Ok "真机: $t"
        }
    }
}

$hasRealDevice = @($targetLines | Where-Object { $_ -notmatch '127\.0\.0\.1|emulator' }).Count -gt 0
if ($hasRealDevice) {
    Write-Host ""
    Ok "真机已连接，后面不用看了。可以直接跑："
    Info "devecocli run --module entry"
    exit 0
}

# ---------------------------------------------------------------- 3. USB 枚举
Section "3. Windows 有没有枚举到设备"

$usbDevices = @()
try {
    $usbDevices = @(Get-PnpDevice -PresentOnly -ErrorAction Stop |
        Where-Object { $_.InstanceId -like 'USB\VID_*' })
} catch {
    Warn "Get-PnpDevice 失败: $($_.Exception.Message)"
}

if ($usbDevices.Count -eq 0) {
    Bad "一个 USB 设备都没枚举到"
    Info "如果插着设备却这样，说明是线/口/供电问题，不是驱动问题"
} else {
    Ok "枚举到 $($usbDevices.Count) 个 USB 设备"
}

# ---------------------------------------------------------------- 4. VID
Section "4. 有没有华为 / Android 设备"

# VID_12D1 = 华为, VID_18D1 = Google(通用Android调试), VID_2717 = 小米, VID_22D9 = OPPO
$knownVids = @{
    'VID_12D1' = '华为'
    'VID_18D1' = '通用 Android'
    'VID_2717' = '小米'
    'VID_22D9' = 'OPPO'
    'VID_2D95' = 'vivo'
    'VID_04E8' = '三星'
}

$hits = @()
foreach ($d in $usbDevices) {
    foreach ($vid in $knownVids.Keys) {
        if ($d.InstanceId -like "*$vid*") {
            $hits += [pscustomobject]@{
                Vendor   = $knownVids[$vid]
                Name     = $d.FriendlyName
                Status   = $d.Status
                Problem  = $d.Problem
                Instance = $d.InstanceId
            }
        }
    }
}

if ($hits.Count -eq 0) {
    Bad "没找到任何手机厂商的 USB 设备"
    Info "可能性（按概率排序）："
    Info "  1. 手机没插、线松了、或用的是纯充电线（没有数据线芯）"
    Info "  2. 手机端没弹『允许 USB 调试』对话框（解锁屏幕再看一眼）"
    Info "  3. 手机的 USB 模式是『仅充电』，要切到『传输文件』"
} else {
    foreach ($h in $hits) {
        if ($h.Status -eq 'OK' -and $h.Problem -eq 0) {
            Ok "$($h.Vendor) | $($h.Name) | 驱动正常"
        } else {
            Bad "$($h.Vendor) | $($h.Name) | Status=$($h.Status) Problem=$($h.Problem)"
            Info "InstanceId: $($h.Instance)"
        }
    }
}

# ---------------------------------------------------------------- 5. 驱动
Section "5. 驱动状态"

if ($hits.Count -gt 0) {
    $problematic = @($hits | Where-Object { $_.Status -ne 'OK' -or $_.Problem -ne 0 })
    if ($problematic.Count -eq 0) {
        Ok "所有手机的驱动都正常"
        Info "如果 hdc 还是看不到，问题在手机端：开发者选项里的『USB 调试』没开"
    } else {
        Bad "有 $($problematic.Count) 个设备驱动异常"
        Info "常见 Problem 码："
        Info "  28 = 没装驱动 → 装 HiSuite 或华为 USB 驱动"
        Info "  43 = 设备被系统停用（前面有故障）"
        Info "  10 = 设备无法启动"
    }
}

# ---------------------------------------------------------------- 6. 插入事件
Section "6. 最近 15 分钟的 USB 插入事件"

try {
    $events = @(Get-WinEvent -FilterHashtable @{
        LogName      = 'Microsoft-Windows-Kernel-PnP/Configuration'
        StartTime    = (Get-Date).AddMinutes(-15)
    } -ErrorAction SilentlyContinue)
    if ($events.Count -eq 0) {
        Warn "15 分钟内没有 PnP 配置事件"
        Info "插拔一次设备再跑本脚本，这里应该出现新事件"
    } else {
        Ok "15 分钟内有 $($events.Count) 条 PnP 事件"
        $events | Select-Object -First 5 | ForEach-Object {
            Info "$($_.TimeCreated.ToString('HH:mm:ss'))  $($_.Id)"
        }
    }
} catch {
    Warn "读事件日志失败（可能权限不足）"
}

# ---------------------------------------------------------------- 结论
Section "结论与下一步"

if ($hits.Count -eq 0) {
    Write-Host "  Windows 根本没看到手机。" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  请按顺序试：" -ForegroundColor White
    Write-Host "    1. 换一根确定能传数据的线（拿它连 U 盘试试）"
    Write-Host "    2. 换一个 USB 口（优先主板后置口，别用前面板/扩展坞）"
    Write-Host "    3. 手机解锁 → 下拉通知栏 → 看有没有『正在通过 USB 充电』"
    Write-Host "       有的话点它 → 选『传输文件』"
    Write-Host "    4. 设置 → 关于手机 → 连点版本号 7 次 → 开发者选项"
    Write-Host "       → 打开『USB 调试』→ 再插一次，手机会弹授权框"
    Write-Host ""
} elseif (@($hits | Where-Object { $_.Status -ne 'OK' }).Count -gt 0) {
    Write-Host "  手机被识别了，但驱动有问题。" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  装华为 HiSuite（自带驱动），或去设备管理器手动指定驱动。" -ForegroundColor White
    Write-Host ""
} else {
    Write-Host "  USB 层面一切正常，但 hdc 看不到设备。" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  最可能：手机开发者选项里『USB 调试』没打开。" -ForegroundColor White
    Write-Host "  其次：hdc 服务卡了，执行 hdc kill && hdc start 再试。" -ForegroundColor White
    Write-Host ""
    & $hdc kill 2>&1 | Out-Null
    & $hdc start 2>&1 | Out-Null
    Write-Host "  已自动重启 hdc 服务，重新跑一次本脚本看结果。" -ForegroundColor Gray
}

Write-Host ""
