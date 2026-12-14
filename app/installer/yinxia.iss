; 音匣 Windows 安装包（design.md §9.2「安装包」）。
;
; 编译（Inno Setup 6.3+ 的 ISCC）：
;   ISCC.exe /DAppVersion=0.1.0 app\installer\yinxia.iss
; BundleDir 缺省就是 flutter build 的产物目录（相对本文件），本地和 CI 一样；
; 要换工具链出的目录就再加 /DBundleDir=<路径>。
;
; 约定：
;  · 按用户装（PrivilegesRequired=lowest），目录 %LOCALAPPDATA%\Programs\Yinxia，
;    不弹 UAC，卸载走「应用和功能」里同一份用户范围条目；
;  · 装前 / 卸前直接结束正在运行的 yinxia.exe：它是常驻托盘的单实例程序，
;    不结束的话 exe 被占用，Inno 只会弹「文件正在使用」；
;  · 不删 %APPDATA%\Yinxia（曲库数据库、设置、日志都在那），升级 / 重装 / 卸载
;    都不碰用户数据——用户想彻底清就自己删这个目录；
;  · ffmpeg 暂不随包（§9.2 依赖策略里计划随包，但 80 MB 的授权与版本还没定，
;    目前转码靠用户自备，设置页可填路径）。
#define AppName "音匣"
#define AppNameLatin "Yinxia"
#define AppExeName "yinxia.exe"
#define AppId "{{7A1B3E52-9C44-4F0D-8C2E-3B5D6E1F0A21}"
#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif
#ifndef BundleDir
  #define BundleDir "..\build\windows\x64\runner\Release"
#endif
#define AppPublisher "Yinxia contributors"
#define AppURL "https://github.com/theflavoroflife/yinxia"

[Setup]
AppId={#AppId}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher={#AppPublisher}
AppPublisherURL={#AppURL}
AppSupportURL={#AppURL}/issues
AppUpdatesURL={#AppURL}/releases
VersionInfoVersion={#AppVersion}
VersionInfoDescription={#AppName} setup
VersionInfoCompany={#AppPublisher}
VersionInfoCopyright=Copyright (C) 2026 {#AppPublisher}

DefaultDirName={localappdata}\Programs\{#AppNameLatin}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
UninstallDisplayIcon={app}\{#AppExeName}
UninstallDisplayName={#AppName}
AllowNoIcons=yes

; 纯用户安装：不弹 UAC，卸载条目也在 HKCU 下。
PrivilegesRequired=lowest
; x64compatible 是 Inno 6.3 起的写法：ARM64 上跑 x64 模拟也算兼容。
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0

; 常驻程序升级时自己处理正在运行的实例（见 [Code]）；
; 关掉 Inno 的 Restart Manager，免得它弹「请关闭程序」再让用户重启。
CloseApplications=no
RestartApplications=no

Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
SetupIconFile=..\windows\runner\resources\app_icon.ico

OutputDir=..\build\installer
OutputBaseFilename={#AppNameLatin}-{#AppVersion}-setup

[Languages]
; 中文包入库（languages\ 下，来源见那个目录的 README）：Inno 的静默安装 /
; choco 包只装编译器本体，不带 Languages\*.isl——CI runner 上就是缺这个文件
; 才编译失败，别指望 compiler:Languages\ 里有。
Name: "chinesesimplified"; MessagesFile: "languages\ChineseSimplified.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked
Name: "autostart"; Description: "开机自动启动{#AppName}（最小化到托盘）"; GroupDescription: "启动"; Flags: unchecked

[Files]
; Release 目录是自包含的（exe + 核心 dll + flutter_windows.dll + data\ + 插件 dll），
; pdb 只给调试用，不进安装包。
; 网页端的文件（design.md §23.5）也在这个目录下的 web\ 里：CI 和本机的
; build-windows.ps1 都在打包前把 flutter build web 的产物放进来，这一条规则
; 带着它一起装到 {app}\web（App 在 yinxia.exe 旁边找 web\index.html）。
Source: "{#BundleDir}\*"; DestDir: "{app}"; Excludes: "*.pdb"; \
  Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\{#AppExeName}"
Name: "{group}\卸载{#AppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExeName}"; Tasks: desktopicon

[Registry]
; 开机自启用 HKCU\...\Run（和安装范围一致，卸载时删掉这个值）。
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; \
  ValueType: string; ValueName: "{#AppNameLatin}"; \
  ValueData: """{app}\{#AppExeName}"""; Flags: uninsdeletevalue; Tasks: autostart

[Run]
Filename: "{app}\{#AppExeName}"; Description: "运行{#AppName}"; \
  Flags: nowait postinstall skipifsilent

[Code]
// 单实例托盘程序：安装 / 升级 / 卸载前先把它结束掉，否则覆盖 exe 会触发
// 「文件正在使用」。taskkill 找不到进程返回非零，忽略即可。
procedure StopRunningInstance;
var
  ResultCode: Integer;
begin
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM {#AppExeName}', '',
       SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  StopRunningInstance;
  Result := '';
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then
    StopRunningInstance;
end;
