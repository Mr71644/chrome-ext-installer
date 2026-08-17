# build.ps1 — Chrome 扩展安装器构建脚本(通用模板)
# 用法:
#   .\build.ps1                                                  # 用 demo\demo-extension.zip 构建演示安装器
#   .\build.ps1 -Zip "D:\my-ext\1.0.0.zip" -ExtName "我的扩展"     # 指定扩展 zip 与显示名称
#   .\build.ps1 -Zip "..." -ExtName "..." -ExtFolder "MyExt"      # 指定安装目录名(默认由 ExtName 推导)
#   .\build.ps1 -Zip "..." -Version "1.2.3"                       # 覆盖版本号(默认从 zip 文件名推导)
#   .\build.ps1 -Makensis "D:\NSIS\makensis.exe"                  # 手动指定 makensis 路径
# 输出: dist\ChromeExtInstaller.exe
[CmdletBinding()]
param(
    [string]$Makensis  = "",
    # 扩展 zip 路径(留空则使用 demo\demo-extension.zip 验证管线)
    [string]$Zip       = "",
    # 扩展显示名称:写入安装器界面文案与"加载成功后页面卡片"的匹配词(必填)
    [string]$ExtName   = "",
    # 安装目录名(扩展释放到 %LOCALAPPDATA%\<ExtFolder>\extension\current;默认由 ExtName 去除空格推导)
    [string]$ExtFolder = "",
    # 版本号(默认从 zip 文件名 -?(\d+\.\d+\.\d+)- 推导,失败回退 nsi 中的 1.0.0)
    [string]$Version   = ""
)

$ErrorActionPreference = "Stop"

# ---------- 1. 定位 makensis ----------
if ($Makensis -eq "") {
    $candidates = @(
        "$env:ProgramFiles\NSIS\makensis.exe",
        "${env:ProgramFiles(x86)}\NSIS\makensis.exe",
        "D:\NSIS\makensis.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { $Makensis = $c; break }
    }
}
if ($Makensis -eq "" -or -not (Test-Path $Makensis)) {
    Write-Error "未找到 makensis。请安装 NSIS 3.x 或通过 -Makensis 参数指定路径。"
}

# ---------- 2. 路径 ----------
$srcDir  = Join-Path $PSScriptRoot "src"
$nsiFile = Join-Path $srcDir "installer.nsi"
$ps1File = Join-Path $srcDir "ui-install-review-extension.ps1"
$distDir = Join-Path $PSScriptRoot "dist"

if (-not (Test-Path $nsiFile)) { Write-Error "未找到 $nsiFile" }
if (-not (Test-Path $ps1File)) { Write-Error "未找到 $ps1File" }
New-Item -ItemType Directory -Force -Path $distDir | Out-Null

# ---------- 3. 定位扩展 zip ----------
if ($Zip -eq "") {
    $demoZip = Join-Path $PSScriptRoot "demo\demo-extension.zip"
    if (Test-Path $demoZip) {
        $Zip = $demoZip
        if ($ExtName -eq "") { $ExtName = "Demo Extension" }
    }
}
if ($Zip -eq "" -or -not (Test-Path $Zip)) {
    Write-Error "未找到扩展 zip。请通过 -Zip 参数指定,或使用内置的 demo\demo-extension.zip。"
}

# ---------- 4. 参数推导 ----------
if ($ExtName -eq "") { Write-Error "ExtName 为空:请通过 -ExtName 指定扩展显示名称(用于安装器文案与加载成功验证)。" }
if ($ExtFolder -eq "") {
    $ExtFolder = ($ExtName -replace '\s+', '')
}
if ($Version -eq "") {
    $m = [regex]::Match((Split-Path $Zip -Leaf), '-?(\d+\.\d+\.\d+)-')
    if ($m.Success) { $Version = $m.Groups[1].Value }
}
Write-Host "扩展 zip   : $Zip" -ForegroundColor Cyan
Write-Host "显示名称   : $ExtName" -ForegroundColor Cyan
Write-Host "安装目录   : %LOCALAPPDATA%\$ExtFolder" -ForegroundColor Cyan
Write-Host "版本号     : $(if ($Version) { $Version } else { '(nsi 默认)' })" -ForegroundColor Cyan

# ---------- 5. 暂存到纯 ASCII 临时目录(避免中文路径传给 makensis 的编码问题) ----------
$workDir = Join-Path $env:TEMP "chrome_ext_build"
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

# nsi:BOM 处理 + 占位符/版本号注入
$nsiContent = [System.IO.File]::ReadAllText($nsiFile, [System.Text.Encoding]::UTF8)
$nsiContent = $nsiContent.TrimStart([char]0xFEFF)
$nsiContent = $nsiContent.Replace('{{EXT_NAME}}', $ExtName)
$nsiContent = $nsiContent.Replace('{{EXT_FOLDER}}', $ExtFolder)
if ($Version -ne "") {
    $nsiContent = $nsiContent -replace '(?m)^!define\s+VERSION\s+"[^"]*"', "!define VERSION `"$Version`""
}
[System.IO.File]::WriteAllText((Join-Path $workDir "installer.nsi"), $nsiContent, (New-Object System.Text.UTF8Encoding $true))

# ps1:BOM 处理 + 占位符注入(扩展名验证/安装路径参数化)
$ps1Content = [System.IO.File]::ReadAllText($ps1File, [System.Text.Encoding]::UTF8)
$ps1Content = $ps1Content.TrimStart([char]0xFEFF)
$ps1Content = $ps1Content.Replace('{{EXT_NAME}}', $ExtName)
$ps1Content = $ps1Content.Replace('{{EXT_FOLDER}}', $ExtFolder)
[System.IO.File]::WriteAllText((Join-Path $workDir "ui-install-review-extension.ps1"), $ps1Content, (New-Object System.Text.UTF8Encoding $true))

# 残留占位符检查
foreach ($f in @("installer.nsi", "ui-install-review-extension.ps1")) {
    $t = [System.IO.File]::ReadAllText((Join-Path $workDir $f), [System.Text.Encoding]::UTF8)
    if ($t.Contains('{{')) { Write-Error "$f 仍含未替换的占位符。" }
}

# zip:暂存为 extension.zip
Copy-Item $Zip (Join-Path $workDir "extension.zip") -Force

# ---------- 6. 生成 Win32Input.dll ----------
# C# P/Invoke 辅助类预编译为 DLL,避免在 NSIS 临时目录现场编译
# (NSIS 的 System 插件同名 System.dll 会让 Add-Type 现场编译失败)
$win32Code = @"
using System;
using System.Runtime.InteropServices;
public static class Win32Input {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, uint dx, uint dy, uint dwData, UIntPtr dwExtraInfo);
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
}
"@
Add-Type -TypeDefinition $win32Code -OutputAssembly (Join-Path $workDir "Win32Input.dll") -OutputType Library
Write-Host "已生成 Win32Input.dll" -ForegroundColor DarkGray

# ---------- 7. 编译 ----------
Write-Host "编译中: $Makensis" -ForegroundColor Cyan
Push-Location $workDir
try {
    & $Makensis /V2 "installer.nsi"
    $exitCode = $LASTEXITCODE
} finally {
    Pop-Location
}
$built = Join-Path $workDir "ChromeExtInstaller.exe"
if ($exitCode -ne 0 -or -not (Test-Path $built)) {
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue
    Write-Error "makensis 编译失败(退出码 $exitCode)。"
}
Copy-Item $built (Join-Path $distDir "ChromeExtInstaller.exe") -Force
Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue

$size = [math]::Round((Get-Item (Join-Path $distDir "ChromeExtInstaller.exe")).Length / 1KB, 1)
Write-Host "构建成功: dist\ChromeExtInstaller.exe (${size} KB)" -ForegroundColor Green
