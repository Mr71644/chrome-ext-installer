# Chrome Extension Installer Template / Chrome 扩展安装器模板

[English](#english) | [中文](#中文)

---

<a id="english"></a>

## English

**A zero-configuration NSIS template that turns any Chrome extension (unpacked zip, MV3) into a one-click installer — by simulating the manual "Load unpacked" flow via UI automation. No admin rights. Chrome writes all state itself.**

- 🚀 Zero configuration for end users — run the EXE, Chrome drives itself for ~1 minute, extension installed
- 🧭 Simulates the real manual flow — omnibox → `chrome://extensions/` → Developer Mode → Load unpacked → folder picker; no tampering with Chrome's protected files
- 🔁 Idempotent — fixed install path ⇒ stable extension ID across re-runs
- 🧹 Clean uninstall — remove from `chrome://extensions/` and delete the install folder
- 🔧 Zero-code customization — `-Zip` / `-ExtName` / `-ExtFolder` / `-Version` build parameters

### Requirements

- Target machines: Windows 10/11, Google Chrome 120+ (MV3)
- Build machine: Windows + NSIS 3.x + Windows PowerShell 5.1

### Quick start

1. **Build your extension zip** (any MV3 extension; the manifest must NOT contain a `key` field — the ID is derived from the fixed install path):
   ```
   my-extension.zip
   ├── manifest.json
   └── ... (your files)
   ```
2. **Build the installer**:
   ```powershell
   .\build.ps1 -Zip "D:\path\to\my-extension.zip" -ExtName "My Extension"
   ```
   `-ExtName` is required — it appears in the installer UI and is used to verify the extension card after loading.
3. **Distribute** `dist\ChromeExtInstaller.exe` — done.

Out of the box (no parameters), `.\build.ps1` uses `demo\demo-extension.zip` ("Demo Extension") so you can verify the whole pipeline first.

### How it works

```
exe (NSIS)
  └─ embedded: extension.zip + ui-install-review-extension.ps1 + Win32Input.dll
       └─ 1. Unzip to %LOCALAPPDATA%\<ExtFolder>\extension\current (fixed path ⇒ stable extension ID)
          └─ 2. Type chrome://extensions/ in the omnibox
             └─ 3. Click the "Developer Mode" toggle
                └─ 4. Click "Load unpacked"
                   └─ 5. Folder picker: click the address-bar file icon → type the PARENT dir
                      (…\<ExtFolder>\extension) → Enter → clear the search box if needed
                      → single-click "current" in the file list → click "Select Folder"
                      └─ 6. Verify the extension card appears
```

Chrome writes every piece of state (registration entry, MACs, hashes) through its normal flow — identical to a user doing it manually. The technique has been verified on Chrome 120–151.

### Parameter reference

| Parameter  | Required | Default | Meaning |
|------------|----------|---------|---------|
| `-Zip`     | no       | `demo\demo-extension.zip` | The extension zip to embed |
| `-ExtName` | yes*     | (demo)  | Display name: installer UI text + post-load card verification |
| `-ExtFolder` | no     | `ExtName` without spaces | Install folder under `%LOCALAPPDATA%` |
| `-Version` | no       | parsed from zip filename | Version shown in the installer |
| `-Makensis`| no       | auto-detected | Path to `makensis.exe` |

\* Required when `-Zip` is given; defaults to "Demo Extension" for the built-in demo.

### Troubleshooting (when an install fails)

Collect these files from the failing machine (paths are also shown in the error dialog):

```
%TEMP%\ChromeExtInstall.log      # stage log (FATAL@<stage>: <error>)
%TEMP%\chrome-ext-ps-out.txt     # full PowerShell output
%TEMP%\chrome-ext-uia-dump.txt   # UIA element tree at failure
```

### Known limitations

- Depends on Chrome UI strings (zh-CN: 开发者模式 / 加载未打包的扩展程序); a major Chrome UI redesign needs matching updates in `src\ui-install-review-extension.ps1`
- The window drives itself for ~1 minute — the user must not touch mouse/keyboard (the welcome page warns)
- Chrome requires Developer Mode for unpacked extensions; the installer toggles it (state persists)
- Chinese Windows usernames are fully supported (the path is written via clipboard/ValuePattern, never per-char keystrokes)

### Repository layout

```
├── build.ps1                           # build script (placeholder injection, BOM handling, DLL generation)
├── demo/
│   └── demo-extension.zip              # minimal demo extension to verify the pipeline
├── src/
│   ├── installer.nsi                   # NSIS template — {{EXT_NAME}} / {{EXT_FOLDER}} placeholders
│   └── ui-install-review-extension.ps1 # UI automation driver
└── docs/
    └── 技术文档.md                      # full technical design document & troubleshooting (Chinese)
```

### License

[MIT](LICENSE)

---

<a id="中文"></a>

## 中文

**零配置 NSIS 模板:把任意 Chrome 扩展(解压 zip、MV3)变成一键安装器——通过 UI 自动化模拟手动"加载已解压的扩展程序"。无需管理员权限,Chrome 自行写入全部状态。**

- 🚀 终端用户零配置 — 运行 EXE,Chrome 自动操作约一分钟,扩展安装完成
- 🧭 完全模拟真实手动流程 — 地址栏 → `chrome://extensions/` → 开发者模式 → 加载已解压 → 文件夹选择;不修改 Chrome 任何受保护文件
- 🔁 可重复运行 — 固定安装路径 ⇒ 扩展 ID 稳定不变
- 🧹 干净卸载 — `chrome://extensions/` 移除扩展并删除安装目录
- 🔧 零改码定制 — `-Zip` / `-ExtName` / `-ExtFolder` / `-Version` 构建参数

### 环境要求

- 目标机器:Windows 10/11,Google Chrome 120+(MV3)
- 构建机器:Windows + NSIS 3.x + Windows PowerShell 5.1

### 快速开始

1. **准备扩展 zip**(任意 MV3 扩展;manifest **不要**包含 `key` 字段——扩展 ID 由固定安装路径推导):
   ```
   my-extension.zip
   ├── manifest.json
   └── ...(你的文件)
   ```
2. **构建安装器**:
   ```powershell
   .\build.ps1 -Zip "D:\path\to\my-extension.zip" -ExtName "我的扩展"
   ```
   `-ExtName` 必填——它写入安装器界面文案,并用于加载成功后验证扩展卡片。
3. **分发** `dist\ChromeExtInstaller.exe`。

不带参数直接运行 `.\build.ps1` 会用 `demo\demo-extension.zip`("Demo Extension")构建演示安装器,便于先验证整条管线。

### 工作原理

```
exe(NSIS)
  └─ 内嵌: extension.zip + ui-install-review-extension.ps1 + Win32Input.dll
       └─ 1. 解压到 %LOCALAPPDATA%\<ExtFolder>\extension\current(路径固定 ⇒ 扩展 ID 稳定)
          └─ 2. 地址栏输入 chrome://extensions/ 回车
             └─ 3. 点击「开发者模式」开关
                └─ 4. 点击「加载已解压的扩展程序」
                   └─ 5. 文件夹对话框:点击地址栏左侧文件图标 → 输入父目录
                      (…\<ExtFolder>\extension)→ 回车 → 必要时清空搜索框
                      → 单击列表中的 current → 点「选择文件夹」
                      └─ 6. 验证扩展卡片出现
```

Chrome 按正常流程自行写入全部状态(注册条目、MAC、哈希)——与用户手动操作完全等价。已在 Chrome 120–151 上验证。

### 参数说明

| 参数 | 必填 | 默认值 | 含义 |
|------|------|--------|------|
| `-Zip`     | 否 | `demo\demo-extension.zip` | 要内嵌的扩展 zip |
| `-ExtName` | 是* | (演示) | 显示名称:安装器界面文案 + 加载后卡片验证 |
| `-ExtFolder` | 否 | ExtName 去空格 | `%LOCALAPPDATA%` 下的安装目录名 |
| `-Version` | 否 | 从 zip 文件名推导 | 安装器显示的版本号 |
| `-Makensis`| 否 | 自动探测 | `makensis.exe` 路径 |

\* 指定 `-Zip` 时必填;使用内置演示包时默认为 "Demo Extension"。

### 失败排查

从失败机器取回以下文件(错误弹窗里也有路径):

```
%TEMP%\ChromeExtInstall.log      # 阶段日志(FATAL@阶段名: 错误)
%TEMP%\chrome-ext-ps-out.txt     # PowerShell 全部输出
%TEMP%\chrome-ext-uia-dump.txt   # 失败瞬间的 UIA 元素树
```

### 已知限制

- 依赖 Chrome 界面文案(zh-CN:开发者模式 / 加载未打包的扩展程序);Chrome 界面大改版需同步调整 `src\ui-install-review-extension.ps1`
- 安装时 Chrome 自动操作约一分钟,用户需勿动鼠标键盘(欢迎页已提示)
- Chrome 要求解压型扩展开启开发者模式,安装器会自动打开(状态会保留)
- 完整支持中文 Windows 用户名(路径经剪贴板/ValuePattern 写入,绝不逐字符击键)

### 目录结构

```
chrome-ext-installer/
├── build.ps1                           # 构建脚本(自动定位 makensis、占位符注入、生成 DLL)
├── demo/
│   └── demo-extension.zip              # 最小演示扩展(验证管线用)
├── dist/                               # 构建产物 ChromeExtInstaller.exe(git 忽略)
├── docs/
│   └── 技术文档.md                      # 完整技术设计文档与踩坑记录
├── LICENSE                             # MIT
├── README.md
└── src/
    ├── installer.nsi                   # NSIS 安装器源码(含 {{EXT_NAME}}/{{EXT_FOLDER}} 占位符)
    └── ui-install-review-extension.ps1 # UI 自动化驱动(占位符由 build.ps1 注入)
```

> `Win32Input.dll` 由 build.ps1 每次构建时生成(C# P/Invoke 辅助类预编译;
> NSIS 的 System 插件同名 `System.dll` 会让脚本内 `Add-Type` 现场编译失败)。
