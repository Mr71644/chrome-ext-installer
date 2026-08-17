; =============================================================================
; Chrome 扩展安装器(NSIS 源码,通用模板)
; 原理:解压扩展 zip 到固定目录,然后用 UI 自动化模拟用户手动操作:
;   地址栏打开 chrome://extensions/ -> 开发者模式 -> 加载已解压的扩展程序
;   -> 文件夹对话框导航到父目录并选中 current -> 选择文件夹
; 不修改任何 Chrome 受保护文件,无需管理员权限。
; 构建: .\build.ps1(勿直接运行 makensis 本文件;zip/DLL 由构建脚本暂存)
; =============================================================================
Unicode true
!include "MUI2.nsh"

!define APP_NAME    "{{EXT_NAME}}"
!define VERSION     "1.0.0"
!define ZIP_SRC     "extension.zip"    ; 由 build.ps1 暂存到编译目录

Name "${APP_NAME} Chrome 版安装器"
OutFile "ChromeExtInstaller.exe"
InstallDir "$LOCALAPPDATA\{{EXT_FOLDER}}"
RequestExecutionLevel user
SetCompressor /SOLID lzma

!define MUI_ABORTWARNING
!define MUI_WELCOMEPAGE_TITLE "欢迎安装 ${APP_NAME}"
!define MUI_WELCOMEPAGE_TEXT "安装程序将自动完成以下操作:$\r$\n$\r$\n1. 将扩展文件解压到固定目录$\r$\n2. 自动打开 Chrome 的扩展管理页(chrome://extensions)$\r$\n3. 自动开启「开发者模式」并点击「加载已解压的扩展程序」$\r$\n4. 自动在文件夹选择框中填入扩展目录并确认$\r$\n$\r$\n注意:安装过程中 Chrome 会自动操作约一分钟,请勿移动鼠标或敲击键盘。$\r$\n$\r$\n如需卸载,请到 chrome://extensions/ 中移除本扩展并删除目录:$\r$\n%LOCALAPPDATA%\{{EXT_FOLDER}}"
!define MUI_FINISHPAGE_TITLE "安装完成"
!define MUI_FINISHPAGE_TEXT "${APP_NAME} 已加载到 Chrome。$\r$\n如未看到扩展图标,请打开 chrome://extensions/ 确认。"

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_LANGUAGE "SimpChinese"

Section "安装"
    SetOutPath "$PLUGINSDIR"
    File "ui-install-review-extension.ps1"
    File "Win32Input.dll"
    File "${ZIP_SRC}"

    DetailPrint "正在解压扩展并模拟手动加载(会自动打开 chrome://extensions/ 并操作,约一分钟,期间请勿动鼠标键盘)..."

    ; 优先 64 位 PowerShell(32 位 NSIS 的 $SYSDIR 会被重定向到 SysWOW64)
    ${If} ${FileExists} "$WINDIR\SysNative\WindowsPowerShell\v1.0\powershell.exe"
        StrCpy $1 "$WINDIR\SysNative\WindowsPowerShell\v1.0\powershell.exe"
    ${Else}
        StrCpy $1 "$SYSDIR\WindowsPowerShell\v1.0\powershell.exe"
    ${EndIf}
    DetailPrint "使用 PowerShell: $1"

    ; 最小化安装器窗口,避免抢焦点/吞键盘输入(UI 自动化需要 Chrome 在前台)
    System::Call 'user32::ShowWindow(i $HWNDPARENT, i 6)'
    Sleep 1500

    ; 把工作目录切到 %TEMP%(避免子进程继承 NSIS 临时目录导致解析问题)
    SetOutPath "$TEMP"

    ; cmd /c 包装 + 输出重定向到 %TEMP%(无论脚本是否执行都能拿到报错)
    ExecWait 'cmd /c ""$1" -NoProfile -ExecutionPolicy Bypass -File "$PLUGINSDIR\ui-install-review-extension.ps1" -ZipPath "$PLUGINSDIR\extension.zip" > "%TEMP%\chrome-ext-ps-out.txt" 2>&1"' $0

    ; 恢复安装器窗口
    System::Call 'user32::ShowWindow(i $HWNDPARENT, i 9)'

    ${If} $0 == 0
        DetailPrint "安装成功:扩展已加载到 Chrome"
    ${Else}
        DetailPrint "安装失败(脚本退出码 $0)。排查日志:"
        DetailPrint "  1) %TEMP%\ChromeExtInstall.log  (脚本阶段日志)"
        DetailPrint "  2) %TEMP%\chrome-ext-ps-out.txt (PowerShell 输出)"
        MessageBox MB_ICONEXCLAMATION "安装未成功(脚本退出码 $0)。$\r$\n$\r$\n请打开文件浏览器,把这两个文件发给管理员排查:$\r$\n%TEMP%\ChromeExtInstall.log$\r$\n%TEMP%\chrome-ext-ps-out.txt"
    ${EndIf}
SectionEnd
