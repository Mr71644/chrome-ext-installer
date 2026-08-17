#Requires -Version 5.1
# =============================================================================
# ui-install-review-extension.ps1
# 通过 UI 自动化"模拟用户手动操作"安装 Chrome 扩展:
#   1. 解压 zip 到固定目录 %LOCALAPPDATA%\{{EXT_FOLDER}}\extension\current(路径恒定 -> 扩展 ID 恒定)
#   2. 打开 chrome://extensions/(若目标实例已在运行则不重复启动)
#   3. 定位"开发者模式"开关,未开启则点击开启(处理确认对话框)
#   4. 点击"加载已解压的扩展程序"
#   5. 在文件夹选择对话框中输入扩展目录并确认
#   6. 验证:页面上出现扩展卡片
# 失败时自动 dump UIA 树 + 截图到脚本目录 _uia_debug_dump.txt / _uia_debug_shot.png
# 无需管理员权限;不触碰 Chrome 完整性保护;所有数据由 Chrome 自己写入
# =============================================================================
param(
    [Parameter(Mandatory = $true)][string]$ZipPath,   # 扩展 zip 路径
    [string]$ExtraChromeArgs = '',                    # 测试用:如 --user-data-dir=...
    [int]$TimeoutSec = 150
)
$ErrorActionPreference = 'Stop'

# 关键:NSIS 从临时目录(nsr*.tmp)启动本脚本时,当前工作目录也是那里,
# Add-Type 的 C# 编译器会错误地从当前目录解析 System.dll 等引用程序集导致编译失败。
# 必须先切到稳定目录。
Set-Location -Path $env:TEMP

# ===== 持久化日志(NSIS 的 $PLUGINSDIR 退出后会被删除,错误信息必须落到 %TEMP%)=====
$script:LogFile = Join-Path $env:TEMP 'ChromeExtInstall.log'
$script:Stage = 'start'
function Write-Log {
    param([string]$Msg)
    try { Add-Content -Path $script:LogFile -Value ('[' + (Get-Date -Format 'HH:mm:ss') + '] ' + $Msg) -Encoding UTF8 } catch { }
}
Write-Log '=== 安装开始 ==='

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
# Win32 P/Invoke 辅助类:加载预编译程序集(NSIS 的 System 插件同名 System.dll
# 会让现场 C# 编译失败,故构建期用 _build_win32input.ps1 预编译成 DLL 随 exe 分发)
Add-Type -Path (Join-Path $PSScriptRoot 'Win32Input.dll')
# DPI 感知:确保 UIA 坐标与物理鼠标坐标一致(125%/150% 缩放下否则会点偏)
try { [Win32Input]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null } catch { }
try { [Win32Input]::SetProcessDPIAware() | Out-Null } catch { }
# 输出 UTF-8,避免中文乱码
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$script:DbgDump = Join-Path $env:TEMP 'chrome-ext-uia-dump.txt'
$script:DbgShot = Join-Path $env:TEMP 'chrome-ext-uia-shot.png'

function Find-ChromeExe {
    $p = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe' -ErrorAction SilentlyContinue).'(default)'
    if ($p -and (Test-Path $p)) { return $p }
    $cand = @(
        'C:\Program Files\Google\Chrome\Application\chrome.exe',
        'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe',
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
    )
    foreach ($c in $cand) { if (Test-Path $c) { return $c } }
    return $null
}

function Wait-UIAElement {
    # 两轮查找:先按 AutomationId 精确匹配,再按 Name 通配;ControlTypeName='Any' 不限类型
    param([System.Windows.Automation.AutomationElement]$Root, [string]$ControlTypeName,
        [string]$NamePattern, [string]$AutomationId, [int]$TimeoutSec = 30)
    $deadline = [DateTime]::Now.AddSeconds($TimeoutSec)
    do {
        $fe = [System.Windows.Automation.AutomationElement]::FocusedElement
        $els = $Root.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        # 第一轮:AutomationId 精确匹配(避免误命中同名文本 label)
        if ($AutomationId) {
            foreach ($el in $els) {
                if ($el.Current.AutomationId -eq $AutomationId) {
                    if ($ControlTypeName -eq 'Any') { return $el }
                    if ($el.Current.ControlType -eq [System.Windows.Automation.ControlType]::$ControlTypeName) { return $el }
                }
            }
        }
        # 第二轮:Name 通配
        if ($NamePattern) {
            foreach ($el in $els) {
                if ($el.Current.Name -and $el.Current.Name -like $NamePattern) {
                    if ($ControlTypeName -eq 'Any') { return $el }
                    if ($el.Current.ControlType -eq [System.Windows.Automation.ControlType]::$ControlTypeName) { return $el }
                }
            }
        }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::Now -lt $deadline)
    return $null
}

function Wait-WindowByClass {
    param([string]$ClassName, [string]$TitlePattern, [int]$TimeoutSec = 20)
    $deadline = [DateTime]::Now.AddSeconds($TimeoutSec)
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ClassNameProperty, $ClassName)
    do {
        $wins = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)
        foreach ($w in $wins) {
            if ($TitlePattern) {
                if ($w.Current.Name -like $TitlePattern) { return $w }
            } elseif ($w.Current.IsEnabled) {
                return $w
            }
        }
        Start-Sleep -Milliseconds 400
    } while ([DateTime]::Now -lt $deadline)
    return $null
}

function Get-LegacyPatternSafe {
    param($Element)
    try { return $Element.GetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern) } catch { return $null }
}

function Invoke-Click {
    param($Element)
    if (-not $Element) { return $false }
    # 通道 1:InvokePattern
    try {
        $inv = $Element.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        if ($inv) { $inv.Invoke(); return $true }
    } catch { }
    # 通道 2:LegacyIAccessible 默认动作
    try {
        $lap = $Element.GetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern)
        if ($lap) { $lap.DoDefaultAction(); return $true }
    } catch { }
    # 通道 3:物理鼠标点击(坐标 + mouse_event)
    try {
        $r = $Element.Current.BoundingRectangle
        if ($r.Width -gt 0 -and $r.Height -gt 0) {
            $cx = [int]($r.X + $r.Width / 2)
            $cy = [int]($r.Y + $r.Height / 2)
            [Win32Input]::SetCursorPos($cx, $cy) | Out-Null
            Start-Sleep -Milliseconds 150
            [Win32Input]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)   # LEFT DOWN
            Start-Sleep -Milliseconds 80
            [Win32Input]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)   # LEFT UP
            return $true
        }
    } catch { }
    return $false
}

function Get-TogglePatternSafe {
    param($Element)
    try { return $Element.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern) } catch { return $null }
}

function Get-ValuePatternSafe {
    param($Element)
    try { return $Element.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern) } catch { return $null }
}

function Dump-UiaDebug {
    param([System.Windows.Automation.AutomationElement]$Win, [string]$Note)
    try {
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine(('note: ' + $Note))
        [void]$sb.AppendLine(('window: ' + $Win.Current.Name))
        $els = $Win.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        $n = 0
        foreach ($el in $els) {
            $nm = $el.Current.Name; $aid = $el.Current.AutomationId
            if (-not $nm -and -not $aid) { continue }
            [void]$sb.AppendLine(('{0} | id={1} | name={2}' -f $el.Current.ControlType.ProgrammaticName, $aid, $nm))
            $n++
            if ($n -gt 800) { [void]$sb.AppendLine('...(truncated)'); break }
        }
        [void]$sb.AppendLine(('total named elements: ' + $n))
        [IO.File]::WriteAllText($script:DbgDump, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
        Add-Type -AssemblyName System.Drawing
        Add-Type -AssemblyName System.Windows.Forms
        # 截全屏(比窗口矩形可靠),缩小到宽 1600 内、JPEG 质量 80(便于诊断)
        $vs = [System.Windows.Forms.Screen]::PrimaryScreen
        $bmp = New-Object System.Drawing.Bitmap ([int]$vs.Bounds.Width), ([int]$vs.Bounds.Height)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen($vs.Bounds.X, $vs.Bounds.Y, 0, 0, $bmp.Size)
        $g.Dispose()
        $scale = [Math]::Min(1.0, 1600.0 / $bmp.Width)
        if ($scale -lt 1.0) {
            $nb = New-Object System.Drawing.Bitmap ([int]($bmp.Width * $scale)), ([int]($bmp.Height * $scale))
            $ng = [System.Drawing.Graphics]::FromImage($nb)
            $ng.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $ng.DrawImage($bmp, 0, 0, $nb.Width, $nb.Height)
            $ng.Dispose(); $bmp.Dispose(); $bmp = $nb
        }
        $jpgPath = [IO.Path]::ChangeExtension($script:DbgShot, '.jpg')
        $bmp.Save($jpgPath, [System.Drawing.Imaging.ImageFormat]::Jpeg)
        $bmp.Dispose()
        Write-Output ('[DEBUG] 已保存诊断: ' + $script:DbgDump + ' / ' + $jpgPath)
    } catch {
        Write-Output ('[DEBUG] dump 失败: ' + $_.Exception.Message)
    }
}

function Dismiss-StrayDialogs {
    # 有原生对话框时按 Esc 尝试关闭(记录名称);返回是否处理过
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ClassNameProperty, '#32770')
    $dlgs = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)
    $handled = $false
    foreach ($dlg in $dlgs) {
        Write-Output ('[..] 发现对话框: ' + $dlg.Current.Name)
        $ws = New-Object -ComObject WScript.Shell
        [Win32Input]::SetForegroundWindow($dlg.Current.NativeWindowHandle) | Out-Null
        Start-Sleep -Milliseconds 300
        $ws.SendKeys('{ESC}')
        Start-Sleep -Milliseconds 500
        $handled = $true
    }
    return $handled
}

function Close-ConfirmDialogIfAny {
    # 处理开启开发者模式后可能出现的确认框:原生对话框 + 页面内按钮
    Start-Sleep -Milliseconds 800
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ClassNameProperty, '#32770')
    $dlgs = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)
    foreach ($dlg in $dlgs) {
        Write-Output ('[..] 确认对话框: ' + $dlg.Current.Name)
        $buttons = $dlg.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($b in $buttons) {
            if ($b.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and
                $b.Current.Name -match '确认|继续|启用|确定|是|打开|OK|Yes') {
                Invoke-Click $b | Out-Null
                Write-Output ('[..] 已点击对话框按钮: ' + $b.Current.Name)
                return
            }
        }
    }
}

function Open-ExtensionsViaOmnibox {
    # 模拟用户在地址栏输入 chrome://extensions/ 并回车:
    # 点击地址栏 -> UIA ValuePattern 直接设值(不依赖键盘)-> 强制前台 -> 回车
    param([System.Windows.Automation.AutomationElement]$Win)
    $omnibox = Wait-UIAElement -Root $Win -ControlTypeName 'Edit' -NamePattern '地址和搜索栏' -AutomationId 'view_1012' -TimeoutSec 10
    if (-not $omnibox) { $omnibox = Wait-UIAElement -Root $Win -ControlTypeName 'Edit' -NamePattern '地址*' -AutomationId '' -TimeoutSec 5 }
    if (-not $omnibox) { return $false }
    Invoke-Click $omnibox | Out-Null
    Start-Sleep -Milliseconds 500
    $setOk = $false
    $vp = Get-ValuePatternSafe $omnibox
    if ($vp) {
        try { $vp.SetValue('chrome://extensions/'); $setOk = $true } catch { $setOk = $false }
    }
    $h = $Win.Current.NativeWindowHandle
    $ws = New-Object -ComObject WScript.Shell
    if (-not $setOk) {
        # 键盘兜底:必须前台,循环激活直到成功
        for ($i = 0; $i -lt 10; $i++) {
            [Win32Input]::ShowWindow($h, 9) | Out-Null
            [Win32Input]::SetForegroundWindow($h) | Out-Null
            Start-Sleep -Milliseconds 300
            if ([Win32Input]::GetForegroundWindow() -eq $h) { break }
        }
        $ws.AppActivate($Win.Current.ProcessId) | Out-Null
        Start-Sleep -Milliseconds 300
        $ws.SendKeys('^a')
        Start-Sleep -Milliseconds 150
        $ws.SendKeys('chrome://extensions/')
        Start-Sleep -Milliseconds 200
        $ws.SendKeys('{ENTER}')
        return $true
    }
    # 值已设置,只需回车:确保前台
    for ($i = 0; $i -lt 10; $i++) {
        [Win32Input]::SetForegroundWindow($h) | Out-Null
        Start-Sleep -Milliseconds 300
        if ([Win32Input]::GetForegroundWindow() -eq $h) { break }
    }
    $ws.AppActivate($Win.Current.ProcessId) | Out-Null
    Start-Sleep -Milliseconds 300
    $ws.SendKeys('{ENTER}')
    return $true
}

# ===== 主流程 =====
try {
$chrome = Find-ChromeExe
if (-not $chrome) { throw '未检测到 Google Chrome,请先安装 Chrome(120+)' }
Write-Output ("[OK] Chrome: " + $chrome)

# ===== 1) 解压安装文件 =====
$script:Stage = 'unzip'
$extRoot = Join-Path $env:LOCALAPPDATA '{{EXT_FOLDER}}\extension\current'
$extParent = Split-Path $extRoot   # 对话框导航到父目录,再在列表中选中 current(用户指引)
if (Test-Path $extRoot) { Remove-Item -Recurse -Force $extRoot }
New-Item -ItemType Directory -Force -Path $extRoot | Out-Null
Expand-Archive -Path $ZipPath -DestinationPath $extRoot -Force
$manifest = [IO.File]::ReadAllText((Join-Path $extRoot 'manifest.json')) | ConvertFrom-Json
Write-Output ("[OK] 扩展已解压: " + $manifest.name + " v" + $manifest.version)
Write-Output ("     目录: " + $extRoot + " (路径固定,保证扩展 ID 稳定)")

# ===== 2) 打开 chrome://extensions/ =====
$uddPattern = $null
if ($ExtraChromeArgs) {
    $m = [regex]::Match($ExtraChromeArgs, '--user-data-dir=(.+?)(?:\s|$)')
    if ($m.Success) { $uddPattern = [regex]::Escape($m.Groups[1].Value) }
}
$uddRunning = $false
if ($uddPattern) {
    $uddRunning = @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match $uddPattern }).Count -gt 0
}
if ($uddRunning) {
    Write-Output '[..] 目标 Chrome 实例已在运行,直接使用'
} else {
    if ($uddPattern) {
        $chromeArgs = ($ExtraChromeArgs.Split(' ') | Where-Object { $_ })
        Start-Process $chrome -ArgumentList $chromeArgs | Out-Null
        Write-Output '[..] 已启动测试 Chrome 实例,等待就绪 ...'
    } elseif (Get-Process chrome -ErrorAction SilentlyContinue) {
        Write-Output '[..] Chrome 已在运行,直接使用现有窗口'
    } else {
        Start-Process $chrome | Out-Null
        Write-Output '[..] 已启动 Chrome,等待就绪 ...'
    }
    Start-Sleep -Seconds 5
}

# ===== 3) 收集候选窗口(优先带地址栏 view_1012 的窗口;PWA/弹窗没有地址栏)=====
$script:Stage = 'select-window'
$root = [System.Windows.Automation.AutomationElement]::RootElement
$condWin = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::ClassNameProperty, 'Chrome_WidgetWin_1')
$uddPids = @()
if ($uddPattern) {
    $uddPids = @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match $uddPattern } |
        ForEach-Object { $_.ProcessId })
}
function Test-HasOmnibox {
    param([System.Windows.Automation.AutomationElement]$W)
    try {
        $els = $W.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($el in $els) {
            if ($el.Current.AutomationId -eq 'view_1012') { return $true }
        }
    } catch { }
    return $false
}
$withOmni = @()
$withoutOmni = @()
$wins = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $condWin)
foreach ($w in $wins) {
    if ($uddPids.Count -gt 0) {
        if ($uddPids -contains $w.Current.ProcessId) {
            if (Test-HasOmnibox $w) { $withOmni += $w } else { $withoutOmni += $w }
        }
    } elseif ($w.Current.IsEnabled) {
        if (Test-HasOmnibox $w) { $withOmni += $w } else { $withoutOmni += $w }
    }
}
$candidates = $withOmni + $withoutOmni
if ($candidates.Count -eq 0) { throw '未找到 Chrome 窗口' }
Write-Log ('候选窗口数: ' + $candidates.Count + ' (含地址栏: ' + $withOmni.Count + ')')

# ===== 3b) 依次尝试候选窗口:导航到 chrome://extensions/ =====
$script:Stage = 'navigate'
$navOk = $false
foreach ($candidate in $candidates) {
    $win = $candidate
    Write-Output ("[..] 尝试窗口: " + $win.Current.Name + " (pid=" + $win.Current.ProcessId + ")")
    [Win32Input]::ShowWindow($win.Current.NativeWindowHandle, 9) | Out-Null
    [Win32Input]::SetForegroundWindow($win.Current.NativeWindowHandle) | Out-Null
    Start-Sleep -Milliseconds 800

    # 已是扩展页?
    $deadline = [DateTime]::Now.AddSeconds(5)
    $titleOk = $false
    do {
        if ($win.Current.Name -match '扩展程序|Extensions|扩展功能') { $titleOk = $true; break }
        Start-Sleep -Milliseconds 400
    } while ([DateTime]::Now -lt $deadline)
    if ($titleOk) { $navOk = $true; Write-Output '[..] 窗口已显示扩展页'; break }

    [void](Dismiss-StrayDialogs)
    $ws0 = New-Object -ComObject WScript.Shell
    $ws0.SendKeys('{ESC}')
    Start-Sleep -Milliseconds 500

    # 尝试地址栏导航(两次机会)
    foreach ($try in @(1, 2)) {
        Write-Output ('[..] 从地址栏输入 chrome://extensions/ (尝试 ' + $try + ') ...')
        if (-not (Open-ExtensionsViaOmnibox -Win $win)) {
            Write-Output '[..] 此窗口没有可用地址栏,跳过'
            break
        }
        $deadline = [DateTime]::Now.AddSeconds(20)
        $titleOk = $false
        do {
            if ($win.Current.Name -match '扩展程序|Extensions|扩展功能') { $titleOk = $true; break }
            Start-Sleep -Milliseconds 500
        } while ([DateTime]::Now -lt $deadline)
        if ($titleOk) { $navOk = $true; break }
    }
    if ($navOk) { Write-Output ("[..] 导航成功: " + $win.Current.Name); break }
}
if (-not $navOk) {
    Dump-UiaDebug -Win $win -Note 'no window could navigate to extensions page'
    throw '所有 Chrome 窗口都无法打开扩展管理页'
}

# ===== 4) 确保开发者模式开启(先找"加载已解压"按钮,仅开发者模式开启时可见)=====
$script:Stage = 'dev-mode'
$btn = Wait-UIAElement -Root $win -ControlTypeName 'Button' -NamePattern '*解压*' -AutomationId 'loadUnpacked' -TimeoutSec 10
if (-not $btn) {
    Write-Output '[..] 未找到"加载已解压"按钮,开发者模式未开启,点击开关 ...'
    # 优先 AutomationId=devMode 精确定位开关按钮(避免命中同名文本 label)
    $toggle = Wait-UIAElement -Root $win -ControlTypeName 'Any' -NamePattern '' -AutomationId 'devMode' -TimeoutSec 12
    if (-not $toggle) { $toggle = Wait-UIAElement -Root $win -ControlTypeName 'Any' -NamePattern '*开发者模式*' -AutomationId '' -TimeoutSec 5 }
    if (-not $toggle) {
        Dump-UiaDebug -Win $win -Note 'developer mode toggle not found'
        throw '未找到"开发者模式"开关(页面未加载完成或 Chrome 界面变化),诊断信息已保存'
    }
    Write-Output ('[..] 开关元素: ' + $toggle.Current.ControlType.ProgrammaticName + ' id=' + $toggle.Current.AutomationId)
    $clicked = Invoke-Click $toggle
    Write-Output ("[..] 点击结果: " + $clicked)
    Start-Sleep -Seconds 1
    Close-ConfirmDialogIfAny
    Start-Sleep -Seconds 2
    $btn = Wait-UIAElement -Root $win -ControlTypeName 'Button' -NamePattern '*解压*' -AutomationId 'loadUnpacked' -TimeoutSec 20
    if (-not $btn) {
        Dump-UiaDebug -Win $win -Note 'load unpacked button missing after enabling dev mode'
        throw '开启开发者模式后仍未找到"加载已解压的扩展程序"按钮'
    }
} else {
    Write-Output '[OK] 开发者模式已开启(检测到"加载已解压"按钮)'
}

# ===== 5) 点击"加载已解压的扩展程序" =====
$script:Stage = 'click-load'
if (-not (Invoke-Click $btn)) { throw '无法点击"加载已解压的扩展程序"按钮' }
Write-Output '[OK] 已点击"加载已解压的扩展程序"'

function Find-DialogIn {
    # 在 Win 子树(或顶层)查找文件夹选择对话框窗口元素(标题含"选择|Select")
    param([System.Windows.Automation.AutomationElement]$Win)
    try {
        $subs = $Win.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($el in $subs) {
            if ($el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Window -and
                $el.Current.Name -match '选择|Select') { return $el }
        }
    } catch { }
    try {
        $root2 = [System.Windows.Automation.AutomationElement]::RootElement
        $cond2 = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ClassNameProperty, '#32770')
        $tops = $root2.FindAll([System.Windows.Automation.TreeScope]::Children, $cond2)
        foreach ($t in $tops) {
            if ($t.Current.Name -match '选择|Select') { return $t }
        }
    } catch { }
    return $null
}

function Find-ById {
    param([System.Windows.Automation.AutomationElement]$Root, [string]$Id)
    try {
        $cond = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
        return $Root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
    } catch { return $null }
}

function Set-ForegroundLoop {
    param([IntPtr]$Hwnd)
    for ($i = 0; $i -lt 10; $i++) {
        [Win32Input]::SetForegroundWindow($Hwnd) | Out-Null
        Start-Sleep -Milliseconds 250
        if ([Win32Input]::GetForegroundWindow() -eq $Hwnd) { return $true }
    }
    return $false
}

function Dismiss-ErrorDialogs {
    # 关闭"打开文件"/错误提示类子窗口(如"你不能使用该程序打开此位置")
    $d = Find-DialogIn -Win $win
    if (-not $d) { return }
    try {
        $subs = $d.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($el in $subs) {
            if ($el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Window -and
                $el.Current.Name -match '打开文件|错误|Error') {
                Write-Output ('[..] 发现错误弹窗: ' + $el.Current.Name + ',尝试关闭')
                $btns = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                    [System.Windows.Automation.Condition]::TrueCondition)
                foreach ($b in $btns) {
                    if ($b.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and
                        $b.Current.Name -match '确定|OK|关闭|是') {
                        Invoke-Click $b | Out-Null
                        Start-Sleep -Milliseconds 500
                        return
                    }
                }
                $ws.SendKeys('{ESC}')
                Start-Sleep -Milliseconds 500
                return
            }
        }
    } catch { }
}

# ===== 6) 文件夹选择对话框 =====
$script:Stage = 'folder-dialog'
$dlg = $null
$deadline = [DateTime]::Now.AddSeconds(25)
do {
    $dlg = Find-DialogIn -Win $win
    if (-not $dlg) { Start-Sleep -Milliseconds 500 }
} while (-not $dlg -and [DateTime]::Now -lt $deadline)
if (-not $dlg) {
    Dump-UiaDebug -Win $win -Note 'folder picker dialog never appeared'
    throw '文件夹选择对话框未出现'
}
Write-Output ('[OK] 文件夹选择对话框: ' + $dlg.Current.Name)

$ws = New-Object -ComObject WScript.Shell

function Test-DialogClosed {
    $d = Find-DialogIn -Win $win
    return ($null -eq $d)
}

function Test-ParentShown {
    # 文件列表出现 current 项 → 已导航到扩展父目录(用户指引:选 current 才是选中扩展目录)
    $d = Find-DialogIn -Win $win
    if (-not $d) { return $false }
    try {
        $subs = $d.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($el in $subs) {
            if ($el.Current.ControlType -eq [System.Windows.Automation.ControlType]::ListItem -and
                $el.Current.Name -eq 'current') { return $true }
        }
    } catch { }
    return $false
}

function Test-BreadcrumbShowsParent {
    # 地址栏面包屑(id=41477)已到父目录。容错匹配:
    # 精确 -eq 在中文用户名机器上可能因 Unicode 规范化/隐藏字符失配,
    # 故 Trim 掉不可见字符后按结尾 '\extension' 判断(结尾是英文段,天然规避中文问题)。
    $d = Find-DialogIn -Win $win
    if (-not $d) { return $false }
    try {
        $subs = $d.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($el in $subs) {
            if ($el.Current.AutomationId -eq '41477') {
                $nm = [string]$el.Current.Name
                if ($nm -eq $extParent) { return $true }
                $trimmed = $nm.TrimEnd()
                if ($trimmed.EndsWith('\extension')) { return $true }
            }
        }
    } catch { }
    return $false
}

function Clear-SearchBox {
    # 清空对话框搜索框(键入路径可能污染它导致列表被过滤)
    $d = Find-DialogIn -Win $win
    if (-not $d) { return }
    $sb = Find-ById -Root $d -Id 'SearchEditBox'
    if (-not $sb) { return }
    try {
        $vp = Get-ValuePatternSafe $sb
        if ($vp) {
            $vp.SetValue('')
            Write-Output '[..] 已清空搜索框'
            Start-Sleep -Milliseconds 500
            return
        }
    } catch { }
    try {
        $r = $sb.Current.BoundingRectangle
        [Win32Input]::SetCursorPos([int]($r.X + $r.Width / 2), [int]($r.Y + $r.Height / 2)) | Out-Null
        Start-Sleep -Milliseconds 150
        [Win32Input]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 80
        [Win32Input]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 300
        $ws.SendKeys('^a')
        $ws.SendKeys('{DELETE}')
        $ws.SendKeys('{ESC}')
        Start-Sleep -Milliseconds 500
        Write-Output '[..] 已清空搜索框(键盘)'
    } catch { }
}

function Find-AddressRow {
    # 地址栏整行容器:优先 name='地址区段';兜底 '上区段'、name 以'地址'开头
    $d = Find-DialogIn -Win $win
    if (-not $d) { return $null }
    try {
        $subs = $d.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($el in $subs) { if ($el.Current.Name -eq '地址区段') { return $el } }
        foreach ($el in $subs) { if ($el.Current.Name -eq '上区段') { return $el } }
        foreach ($el in $subs) { if ($el.Current.Name -like '地址:*') { return $el } }
    } catch { }
    return $null
}

function Find-AddressEditElement {
    # 返回真正的地址栏编辑框;无则 $null。
    # 关键:排除所有列表内联编辑框(System.ItemNameDisplay/DateModified/ItemTypeText/Size)
    # —— 之前漏排 DateModified 导致把路径写进了"修改日期"列(读回日期 2026/8/17 10:22)。
    # 地址栏编辑模式下是 Edit(通常 AutomationId=1001);旧版可能 id=41477;也可能 ComboBox。
    $d = Find-DialogIn -Win $win
    if (-not $d) { return $null }
    $badIds = @('SearchEditBox', 'System.ItemNameDisplay', 'System.DateModified', 'System.ItemTypeText', 'System.Size', '1148', '1152')
    # 1) 优先:AutomationId 命中地址栏编辑框特征
    try {
        $els = $d.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($e in $els) {
            $aid = $e.Current.AutomationId
            if ($aid -in @('1001', '41477')) {
                $ct = $e.Current.ControlType
                if ($ct -eq [System.Windows.Automation.ControlType]::Edit) { return $e }
                if ($ct -eq [System.Windows.Automation.ControlType]::ComboBox) { return $e }
            }
        }
    } catch { }
    # 2) 遍历 Edit:排除坏名单;Name 形如盘符路径或 AutomationId 无特征(地址编辑框通常 Name=完整路径或空)
    try {
        $condE = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Edit)
        $edits = $d.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condE)
        foreach ($e in $edits) {
            $aid = $e.Current.AutomationId
            if ($badIds -contains $aid) { continue }
            if ($e.Current.Name -match '搜索') { continue }
            return $e
        }
    } catch { }
    # 3) 焦点元素兜底:同样必须过排除名单
    try {
        $fe = [System.Windows.Automation.AutomationElement]::FocusedElement
        if ($fe) {
            $fid = $fe.Current.AutomationId
            $ct = $fe.Current.ControlType
            if ($ct -eq [System.Windows.Automation.ControlType]::Edit -and ($badIds -notcontains $fid) -and ($fe.Current.Name -notmatch '搜索')) { return $fe }
            if ($ct -eq [System.Windows.Automation.ControlType]::ComboBox -and ($badIds -notcontains $fid)) { return $fe }
        }
    } catch { }
    return $null
}

function Test-AddressEditMode2 {
    # 对话框子树内出现地址编辑框(Edit,排除搜索框/列表内联编辑/文件名框)
    $el = Find-AddressEditElement
    if ($el) {
        Write-Output ("[..] (检测到地址编辑框: id=" + $el.Current.AutomationId + " name=" + $el.Current.Name + ")")
        return $true
    }
    $fe = [System.Windows.Automation.AutomationElement]::FocusedElement
    if ($fe) {
        Write-Output ("[..] (当前焦点: " + $fe.Current.ControlType.ProgrammaticName + " id=" + $fe.Current.AutomationId + ")")
    }
    return $false
}

function ConvertTo-SendKeysLiteral {
    # SendKeys 特殊字符 +^%~(){}[] 需加花括号转义(路径中不常见,防御性处理)
    param([string]$S)
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $S.ToCharArray()) {
        if ('+^%~(){}[]'.IndexOf($ch) -ge 0) { [void]$sb.Append('{' + $ch + '}') }
        else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

function Set-DialogPathViaAddressBar {
    # 按用户指引操作地址栏:点击左侧文件图标 / 右侧空白 / 右侧展开按钮进入编辑模式,
    # 然后 Ctrl+A -> 键入完整路径 -> 回车导航。完全不用下面的文件名框。
    $d = Find-DialogIn -Win $win
    if (-not $d) { throw 'SetPath: 对话框不存在' }
    $row = Find-AddressRow
    if (-not $row) { throw 'SetPath: 未找到地址栏' }
    $r = $row.Current.BoundingRectangle
    Write-Output ("[..] 地址栏矩形: x=" + [int]$r.X + " y=" + [int]$r.Y + " w=" + [int]$r.Width + " h=" + [int]$r.Height)
    if ($r.Width -le 0 -or $r.Height -le 0) { throw 'SetPath: 地址栏矩形无效' }
    $editOk = $false
    $cy = [int]($r.Top + $r.Height / 2)
    # 依次点击:左侧文件图标(左+12)、右侧空白(右-40)、右侧展开按钮(右-8)
    $offsets = @(@(12, 'left'), @(-40, 'blank-right'), @(-8, 'chevron'))
    foreach ($off in $offsets) {
        $xOff = $off[0]; $label = $off[1]
        if ($xOff -eq 12) { $cx = [int]($r.Left + 12) } else { $cx = [int]($r.Right + $xOff) }
        Write-Output ("[..] 点击地址栏(" + $label + "): x=" + $cx + " y=" + $cy)
        [Win32Input]::SetCursorPos($cx, $cy) | Out-Null
        Start-Sleep -Milliseconds 150
        [Win32Input]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 80
        [Win32Input]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 800
        Dump-UiaDebug -Win $win -Note ('after address-bar click: ' + $label)
        if (Test-AddressEditMode2) { $editOk = $true; Write-Output ('[OK] 地址栏进入编辑模式(点击位置: ' + $label + ')'); break }
    }
    if (-not $editOk) {
        # 键盘兜底:点击文件名框(仅用于把键盘焦点带进对话框),再按 F4 打开地址栏编辑
        Write-Output '[..] 点击未进入编辑模式,点文件名框带焦点后按 F4 ...'
        $nb = Find-ById -Root $d -Id '1152'
        if (-not $nb) { $nb = Find-ById -Root $d -Id '1148' }
        if ($nb) {
            try {
                $nr = $nb.Current.BoundingRectangle
                [Win32Input]::SetCursorPos([int]($nr.X + $nr.Width / 2), [int]($nr.Y + $nr.Height / 2)) | Out-Null
                Start-Sleep -Milliseconds 150
                [Win32Input]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
                Start-Sleep -Milliseconds 80
                [Win32Input]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
                Start-Sleep -Milliseconds 500
            } catch { }
        }
        $ws.SendKeys('{F4}'); Start-Sleep -Milliseconds 900
        Dump-UiaDebug -Win $win -Note 'after F4 fallback'
        if (Test-AddressEditMode2) { $editOk = $true; Write-Output '[OK] F4 进入地址栏编辑模式' }
    }
    if (-not $editOk) {
        # 编辑态检测不可靠(历史 dump 证明 UIA 常常不暴露地址编辑框,但物理焦点已进入),
        # 不在此硬失败——写入+回车+面包屑验证自己会裁决。
        Write-Output '[..] 警告:编辑态检测未通过(可能假阴性),仍尝试写入,由面包屑验证裁决 ...'
    }

    # ===== 写入父目录:焦点打字 + 回车 + 面包屑验证 =====
    # 诊断结论(基于全部历史 dump):
    #   1. 点击地址栏左侧图标后,键盘焦点物理上进入地址栏编辑态,但 UIA 不暴露该编辑框
    #      —— 一切依赖"读回 UIA 编辑框值"的校验都不可靠(读回空/日期/旧文本都发生过)
    #   2. 唯一稳定可靠的信号是面包屑(41477 的 Name)
    #   3. 本机历史成功全靠 SendKeys 焦点打字;粘贴(^v)同样走焦点,且 UTF-16 中文安全
    # 策略:每轮 = 点击地址栏(重新进入编辑态) + ^a 清空 + 写入 + Enter + 面包屑验证;
    #       粘贴优先(中文安全),SendKeys 逐字符兜底(仅 ASCII),ValuePattern 加分(有 VP 才用)。

    function Click-AddressEditEntry {
        # 点击地址栏左侧图标重新进入编辑态;不检测结果(焦点进入与否由后续面包屑裁决)
        $row2 = Find-AddressRow
        if (-not $row2) { return $false }
        try {
            $r2 = $row2.Current.BoundingRectangle
            if ($r2.Width -le 0 -or $r2.Height -le 0) { return $false }
            [Win32Input]::SetCursorPos([int]($r2.Left + 12), [int]($r2.Top + $r2.Height / 2)) | Out-Null
            Start-Sleep -Milliseconds 150
            [Win32Input]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 80
            [Win32Input]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 700
            return $true
        } catch { return $false }
    }

    function Wait-BreadcrumbParent {
        # Enter 后轮询面包屑最多 6 秒(慢机器导航/面包屑更新滞后,固定 2.5s 不够)
        $deadline = [DateTime]::Now.AddSeconds(6)
        do {
            if (Test-BreadcrumbShowsParent) { return $true }
            if (Test-ParentShown) { return $true }
            Start-Sleep -Milliseconds 500
        } while ([DateTime]::Now -lt $deadline)
        return $false
    }

    function Type-And-Enter {
        # ^a 清空 + 键入 + Enter;返回面包屑是否到达父目录
        $ws.SendKeys('^a'); Start-Sleep -Milliseconds 200
        $literal = ConvertTo-SendKeysLiteral $extParent
        foreach ($ch in $literal.ToCharArray()) {
            $ws.SendKeys([string]$ch)
            Start-Sleep -Milliseconds 40
        }
        Start-Sleep -Milliseconds 400
        $ws.SendKeys('{ENTER}')
        return (Wait-BreadcrumbParent)
    }

    function Paste-And-Enter {
        # ^a 清空 + 粘贴 + Enter;返回面包屑是否到达父目录
        $ws.SendKeys('^a'); Start-Sleep -Milliseconds 200
        $ws.SendKeys('^v'); Start-Sleep -Milliseconds 700
        $ws.SendKeys('{ENTER}')
        return (Wait-BreadcrumbParent)
    }

    $navDone = $false
    $extIsAscii = (@($extParent.ToCharArray() | Where-Object { [int]$_ -gt 127 })).Count -eq 0

    foreach ($round in @(1, 2, 3)) {
        [void](Click-AddressEditEntry)
        # 轮 1: 剪贴板粘贴(中文安全,首选)
        if (-not $navDone) {
            $clipOk = $false
            try { Set-Clipboard -Value $extParent; $clipOk = $true } catch { $clipOk = $false }
            if ($clipOk -and (Paste-And-Enter)) {
                $navDone = $true
                Write-Output '[OK] 剪贴板粘贴 + 回车,面包屑已到父目录'
                break
            }
        }
        # 轮 2: SendKeys 逐字符(仅 ASCII 路径)
        [void](Click-AddressEditEntry)
        if (-not $navDone -and $extIsAscii) {
            if (Type-And-Enter) {
                $navDone = $true
                Write-Output '[OK] 逐字符键入 + 回车,面包屑已到父目录'
                break
            }
        }
        # 轮 3: ValuePattern(若真编辑框有 VP,直写最稳)
        [void](Click-AddressEditEntry)
        if (-not $navDone) {
            $editEl = Find-AddressEditElement
            $vp = $null
            if ($editEl) { $vp = Get-ValuePatternSafe $editEl }
            if ($vp) {
                try {
                    $vp.SetValue($extParent)
                    Start-Sleep -Milliseconds 500
                    $ws.SendKeys('{ENTER}')
                    if (Wait-BreadcrumbParent) {
                        $navDone = $true
                        Write-Output '[OK] ValuePattern 写入 + 回车,面包屑已到父目录'
                        break
                    }
                } catch { }
            }
        }
        Write-Output ('[..] 第 ' + $round + ' 轮写入后面包屑未到父目录,重试 ...')
        Dump-UiaDebug -Win $win -Note ('address-bar write round ' + $round + ' failed')
    }

    if (-not $navDone) {
        # 证据(失败机器 dump):3 轮"未确认"时,对话框可能其实已就位
        # (列表有 current、面包屑已是父目录,只是面包屑更新滞后/中文比较失配)。
        # 因此最后再轮询一次;仍不成立也不 throw——交还 6a 下一轮循环重新检测,
        # 6a 开头的 Test-ParentShown(列表有 current)会直接判定成功。
        Write-Output '[..] 3 轮写入后面包屑未确认,最后再轮询 6 秒 ...'
        if (Wait-BreadcrumbParent) { $navDone = $true }
    }
    if (-not $navDone) {
        Dump-UiaDebug -Win $win -Note 'breadcrumb never reached parent after all write rounds'
        Write-Output '[..] 写入后面包屑仍未确认,交还 6a 重新检测(列表可能已有 current)'
    }
    Write-Output '[..] 已输入父目录路径并回车'
}

function Test-BreadcrumbInsideCurrent {
    # 面包屑(41477)路径以 \current 结尾 → 对话框停在 current 内部
    # 用 EndsWith 而非 -like,避免隐藏字符/转义导致误判
    $d = Find-DialogIn -Win $win
    if (-not $d) { return $false }
    try {
        $subs = $d.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($el in $subs) {
            if ($el.Current.AutomationId -eq '41477') {
                $nm = [string]$el.Current.Name
                if ($nm.EndsWith('\current') -or $nm -like '*\current*') { return $true }
            }
        }
    } catch { }
    return $false
}

function Go-UpOneLevel {
    # 回退上一级:优先 UIA 点击"向上"按钮(不依赖键盘焦点,坐标点击最可靠);
    # 找不到按钮再 Alt+Up(需先点文件列表空白把键盘焦点带进对话框)。
    $d = Find-DialogIn -Win $win
    $clicked = $false
    if ($d) {
        # 1) 找"向上"按钮:导航按钮容器里的 Button,名称/辅助名称匹配
        try {
            $subs = $d.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                [System.Windows.Automation.Condition]::TrueCondition)
            foreach ($el in $subs) {
                if ($el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button) {
                    $nm = $el.Current.Name
                    if ($nm -match '向上|上一级|上移|上一个位置') {
                        $res = Invoke-Click $el
                        Write-Output ('[..] 点击"向上"按钮(' + $nm + ') 结果: ' + $res)
                        Start-Sleep -Milliseconds 1500
                        $clicked = $true
                        break
                    }
                }
            }
        } catch { }
    }
    if (-not $clicked) {
        # 2) Alt+Up 兜底:点列表右下空白聚焦对话框再按键
        Write-Output '[..] 未找到"向上"按钮,Alt+Up 兜底 ...'
        if ($d) {
            $list = Find-ById -Root $d -Id 'listview'
            if ($list) {
                try {
                    $lr = $list.Current.BoundingRectangle
                    if ($lr.Width -gt 0 -and $lr.Height -gt 0) {
                        [Win32Input]::SetCursorPos([int]($lr.Right - 30), [int]($lr.Bottom - 30)) | Out-Null
                        Start-Sleep -Milliseconds 150
                        [Win32Input]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
                        Start-Sleep -Milliseconds 80
                        [Win32Input]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
                        Start-Sleep -Milliseconds 400
                    }
                } catch { }
            }
        }
        $ws.SendKeys('%{UP}')
        Start-Sleep -Milliseconds 1500
    }
}

# 6a) 导航到父目录
# 时序修复:进入循环前必须先等对话框面包屑渲染完成(上次失败是面包屑还在渲染
# 时就做了 InsideCurrent 检测,错过自愈直接走了地址栏输入)
function Test-BreadcrumbRendered {
    # 41477 元素存在且 Name 非空 → 面包屑渲染完成
    $d = Find-DialogIn -Win $win
    if (-not $d) { return $false }
    try {
        $subs = $d.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($el in $subs) {
            if ($el.Current.AutomationId -eq '41477' -and -not [string]::IsNullOrEmpty($el.Current.Name)) { return $true }
        }
    } catch { }
    return $false
}
$renderDeadline = [DateTime]::Now.AddSeconds(10)
do {
    if (Test-BreadcrumbRendered) { break }
    Start-Sleep -Milliseconds 400
} while ([DateTime]::Now -lt $renderDeadline)
Write-Output ('[..] 对话框面包屑渲染状态: ' + (Test-BreadcrumbRendered))

$navOk = $false
foreach ($attempt in @(1, 2, 3)) {
    if (Test-ParentShown) { $navOk = $true; break }

    # 自愈:面包屑显示在 current 内部(上次安装留下的初始目录或双击误入)→ 回退一级
    if (Test-BreadcrumbInsideCurrent) {
        Write-Output ('[..] 检测到对话框停在 current 内部,回退上一级 ...')
        Go-UpOneLevel
        $deadline = [DateTime]::Now.AddSeconds(6)
        do {
            if (Test-ParentShown) { $navOk = $true; break }
            Start-Sleep -Milliseconds 500
        } while ([DateTime]::Now -lt $deadline)
        if ($navOk) { Write-Output '[OK] 回退到父目录(current 可见)'; break }
        Write-Output '[..] 回退后仍未到父目录,继续走地址栏输入 ...'
    }

    Write-Output ('[..] 导航尝试 ' + $attempt + ': 地址栏输入父目录 ...')
    Set-DialogPathViaAddressBar
    # 若面包屑已到父目录但列表仍空,可能是搜索框被污染,清空后重查
    if (Test-BreadcrumbShowsParent -and -not (Test-ParentShown)) {
        Write-Output '[..] 面包屑已到父目录但列表空,清空搜索框 ...'
        Clear-SearchBox
    }
    $deadline = [DateTime]::Now.AddSeconds(12)
    do {
        if (Test-ParentShown) { $navOk = $true; break }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::Now -lt $deadline)
    if (-not $navOk -and (Test-BreadcrumbShowsParent)) {
        Write-Output '[..] 再清一次搜索框并等待 ...'
        Clear-SearchBox
        $deadline = [DateTime]::Now.AddSeconds(8)
        do {
            if (Test-ParentShown) { $navOk = $true; break }
            Start-Sleep -Milliseconds 500
        } while ([DateTime]::Now -lt $deadline)
    }
}
Write-Output ("[..] 对话框已导航到父目录(current 可见): " + $navOk)
if (-not $navOk) {
    Dump-UiaDebug -Win $win -Note 'parent folder not shown in dialog'
    throw '未能把文件夹对话框导航到父目录'
}

# 6b) 在文件列表中选中 current 文件夹(用户指引:选中整个 current 后点"选择文件夹")
#     关键:单选,不双击进入(Invoke-Click 的 DoDefaultAction 对列表项是双击=打开进入)
function Select-ListItemSingle {
    param($Item)
    if (-not $Item) { return $false }
    # SelectionItemPattern:标准单选
    try {
        $sp = $Item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        if ($sp) { $sp.Select(); return $true }
    } catch { }
    # 单次物理点击(左键单击,不会触发双击导航)
    try {
        $r = $Item.Current.BoundingRectangle
        if ($r.Width -gt 0 -and $r.Height -gt 0) {
            [Win32Input]::SetCursorPos([int]($r.X + $r.Width / 2), [int]($r.Y + $r.Height / 2)) | Out-Null
            Start-Sleep -Milliseconds 150
            [Win32Input]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 80
            [Win32Input]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
            return $true
        }
    } catch { }
    return $false
}

function Test-BreadcrumbAtParent {
    # 面包屑(41477)仍是父目录 → 没有误入 current 内部
    $d = Find-DialogIn -Win $win
    if (-not $d) { return $false }
    try {
        $subs = $d.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($el in $subs) {
            if ($el.Current.AutomationId -eq '41477' -and $el.Current.Name -like '*extension') { return $true }
        }
    } catch { }
    return $false
}

function Test-NameBoxShowsCurrent {
    # 文件名框(1152)显示 current → 已选中整个 current 文件夹
    $d = Find-DialogIn -Win $win
    if (-not $d) { return $false }
    try {
        $nb = Find-ById -Root $d -Id '1152'
        if (-not $nb) { $nb = Find-ById -Root $d -Id '1148' }
        if ($nb -and $nb.Current.Name -eq 'current') { return $true }
    } catch { }
    return $false
}

function Click-ItemPhysically {
    param($Item)
    try {
        $r = $Item.Current.BoundingRectangle
        if ($r.Width -le 0 -or $r.Height -le 0) { return $false }
        $cx = [int]($r.X + [Math]::Min(60, $r.Width / 3))   # 名字区域(单次点击=选中,不会进入)
        $cy = [int]($r.Y + $r.Height / 2)
        [Win32Input]::SetCursorPos($cx, $cy) | Out-Null
        Start-Sleep -Milliseconds 150
        [Win32Input]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 80
        [Win32Input]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
        return $true
    } catch { return $false }
}

Dismiss-ErrorDialogs
$selected = $false
foreach ($attempt in @(1, 2, 3)) {
    $dSel = Find-DialogIn -Win $win
    if (-not $dSel) { throw '选择前对话框已消失' }
    $currentItem = $null
    $subs = $dSel.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
    foreach ($el in $subs) {
        if ($el.Current.ControlType -eq [System.Windows.Automation.ControlType]::ListItem -and
            $el.Current.Name -eq 'current') { $currentItem = $el; break }
    }
    if (-not $currentItem) {
        if (Test-BreadcrumbInsideCurrent) {
            Write-Output '[..] 误入 current 内部,退回父目录 ...'
            Go-UpOneLevel
            continue
        }
        Dump-UiaDebug -Win $win -Note 'current item not found in list'
        throw '文件列表中未找到 current 文件夹'
    }
    # 物理单击名字区域(单击=选中整个 current,绝不双击进入)
    [void](Click-ItemPhysically $currentItem)
    Start-Sleep -Milliseconds 800
    if (Test-NameBoxShowsCurrent) {
        $selected = $true
        Write-Output '[OK] current 已选中(文件名框=current)'
        break
    }
    Write-Output ('[..] 第 ' + $attempt + ' 次单击后文件名框未显示 current,重试 ...')
}
if (-not $selected) {
    Dump-UiaDebug -Win $win -Note 'failed to select current after clicks'
    throw '未能正确选中 current 文件夹'
}
Dump-UiaDebug -Win $win -Note 'current selected (name box shows current)'

# 清掉可能残留的错误弹窗,等文件列表稳定
Dismiss-ErrorDialogs
Start-Sleep -Milliseconds 500

# 6c) 确认:点击"选择文件夹"(id=1);不关闭则聚焦按钮+回车;再点一次兜底
Dismiss-ErrorDialogs
$dCur = Find-DialogIn -Win $win
if ($dCur) {
    $okBtn = Find-ById -Root $dCur -Id '1'
    if ($okBtn) {
        $clickOk = Invoke-Click $okBtn
        Write-Output ('[..] 点击"选择文件夹"结果: ' + $clickOk)
    } else {
        Write-Output '[..] 未找到确认按钮,稍后回车兜底'
    }
} else {
    Write-Output '[..] 确认前对话框已消失(可能已被回车选中)'
}
$closed = $false
$deadline = [DateTime]::Now.AddSeconds(8)
do {
    if (Test-DialogClosed) { $closed = $true; break }
    Start-Sleep -Milliseconds 500
} while ([DateTime]::Now -lt $deadline)
if (-not $closed) {
    # 兜底:UIA SetFocus 确认按钮 + 回车(聚焦按钮上回车 = 原生按下)
    Write-Output '[..] 对话框未关闭,聚焦确认按钮并回车 ...'
    Dismiss-ErrorDialogs
    $d2 = Find-DialogIn -Win $win
    if ($d2) {
        $okBtn2 = Find-ById -Root $d2 -Id '1'
        if ($okBtn2) {
            try { [void]$okBtn2.SetFocus() } catch { }
            Start-Sleep -Milliseconds 400
            $ws.SendKeys('{ENTER}')
            Start-Sleep -Milliseconds 1500
        }
    }
    $deadline = [DateTime]::Now.AddSeconds(8)
    do {
        if (Test-DialogClosed) { $closed = $true; break }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::Now -lt $deadline)
}
if (-not $closed) {
    Write-Output '[..] 仍未见效,再次点击确认按钮 ...'
    Dismiss-ErrorDialogs
    $d3 = Find-DialogIn -Win $win
    if ($d3) {
        $okBtn3 = Find-ById -Root $d3 -Id '1'
        if ($okBtn3) { Invoke-Click $okBtn3 | Out-Null }
        Start-Sleep -Milliseconds 2000
        if (Test-DialogClosed) { $closed = $true }
    }
}
Write-Output ("[..] 对话框已关闭: " + $closed)
if (-not $closed) {
    Dump-UiaDebug -Win $win -Note 'dialog never closed after confirm attempts'
    throw '文件夹选择对话框未能关闭'
}

# ===== 7) 验证:页面出现扩展卡片 =====
$script:Stage = 'verify-card'
$card = Wait-UIAElement -Root $win -ControlTypeName 'Any' -NamePattern '*{{EXT_NAME}}*' -AutomationId '' -TimeoutSec 30
if ($card) {
    Write-Output ('[PASS] 扩展卡片已出现: ' + $card.Current.Name)
    Write-Output '=== 安装成功!扩展已加载到 Chrome(与手动"加载已解压的扩展程序"完全一致)==='
    Write-Log 'SUCCESS'
} else {
    Dump-UiaDebug -Win $win -Note 'extension card not found after load'
    Write-Output '[WARN] 未在页面检测到扩展卡片,请人工检查 chrome://extensions/ 确认'
    Write-Log 'WARN: card not found'
    exit 2
}
} catch {
    Write-Log ('FATAL@' + $script:Stage + ': ' + $_.Exception.Message)
    Write-Output ('FATAL@' + $script:Stage + ': ' + $_.Exception.Message)
    exit 1
}
