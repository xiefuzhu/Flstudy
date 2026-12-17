; Flstudy Inno Setup 6 Installer Script
; Build Release first: flutter build windows --release
; Then compile: iscc /DAppVersion=0.1.3 installer\Flstudy.iss

#ifndef AppVersion
  #define AppVersion "0.1.12"
#endif

#define AppName "Flstudy"
#define AppPublisher "Flstudy"
#define AppExeName "flstudy.exe"
#define BuildDir "..\build\windows\x64\runner\Release"

[Setup]
AppId={{C94E2B18-4D73-4F0A-9E6C-81B2A5D7F304}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppPublisher}
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
AllowNoIcons=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
OutputDir=..\build\installer
OutputBaseFilename=Flstudy-{#AppVersion}-windows-x64-setup
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#AppExeName}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible

[Languages]
Name: "chinesesimplified"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式(&D)"; GroupDescription: "附加任务:"; Flags: unchecked

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Excludes: "*.pdb,*.lib,*.exp,*.ilk,*.map,*.log,LICENSE-MIT,rg.exe"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\third_party\ripgrep\rg.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\third_party\ripgrep\LICENSE-MIT"; DestDir: "{app}"; DestName: "RIPGREP-LICENSE-MIT.txt"; Flags: ignoreversion

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\{#AppExeName}"
Name: "{group}\卸载 {#AppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExeName}"; Description: "安装完成后启动 {#AppName}"; Flags: nowait postinstall skipifsilent

[Code]
// On uninstall, ask whether to delete application data (%APPDATA%\...\Flstudy).
// Never delete user's document libraries (%USERPROFILE%\FlstudyLibrary or custom roots).
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  AppDataDir: String;
begin
  if CurUninstallStep = usPostUninstall then
  begin
    AppDataDir := ExpandConstant('{userappdata}\dev.flstudy\flstudy');
    if not DirExists(AppDataDir) then
      AppDataDir := ExpandConstant('{userappdata}\Flstudy');
    if DirExists(AppDataDir) then
    begin
      if MsgBox('是否同时删除 Flstudy 的应用数据（设置、向量索引与会话历史）？' + #13#10 +
                '注意：您的本地文档库文件不会被删除。',
                mbConfirmation, MB_YESNO or MB_DEFBUTTON2) = IDYES then
      begin
        DelTree(AppDataDir, True, True, True);
      end;
    end;
  end;
end;
