[Setup]
AppId={{08B4C1C3-493A-4368-9406-14562447D2D7}
AppName=轻
#ifndef StageName
  #define StageName "lightly-1.0.11-cef-windows"
#endif
; Keep the Flutter build number in the numeric file version only.
#define VersionNumbers GetVersionNumbersString(AddBackslash(SourcePath) + "..\dist\" + StageName + "\lightly.exe")
#define ReleaseVersion Copy(VersionNumbers, 1, RPos(".", VersionNumbers) - 1)
AppVersion={#ReleaseVersion}
DefaultDirName={localappdata}\Programs\lightly
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ChangesAssociations=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=..\dist
OutputBaseFilename=lightly-Setup-x64
VersionInfoProductName=lightly
VersionInfoVersion={#VersionNumbers}
VersionInfoProductVersion={#VersionNumbers}
VersionInfoTextVersion={#ReleaseVersion}
VersionInfoProductTextVersion={#ReleaseVersion}
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\lightly.dll
Compression=lzma2/fast
SolidCompression=yes
WizardStyle=modern
AppMutex=Local\ClearDownload_7D531805_8E7B_4D22_91B3_AFE779EF8CE0

[Languages]
Name: "zh"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"

[CustomMessages]
AppName=轻
PlayWithLightly=用轻播放

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; Flags: unchecked

[Files]
Source: "..\dist\{#StageName}\yt-dlp.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\dist\{#StageName}\node.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\dist\{#StageName}\*"; DestDir: "{app}"; Excludes: "observe-thunder-connections.ps1,gopeed.exe,Gopeed-SOURCE.txt,Gopeed-LICENSE.txt,yt-dlp.exe,node.exe"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{userprograms}\轻"; Filename: "{app}\lightly.exe"; WorkingDir: "{app}"; IconFilename: "{app}\lightly.dll"
Name: "{userdesktop}\轻"; Filename: "{app}\lightly.exe"; WorkingDir: "{app}"; IconFilename: "{app}\lightly.dll"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Classes\.clear-part"; ValueType: string; ValueData: "Lightly.Partial"; Flags: uninsdeletevalue uninsdeletekeyifempty
Root: HKCU; Subkey: "Software\Classes\Lightly.Partial"; ValueType: string; ValueData: "轻下载续传文件"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\Lightly.Partial\DefaultIcon"; ValueType: string; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\Lightly.Partial\shell\open\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-part ""%1"""
; Register the browser as an available handler. Windows Settings records the user's choice.
Root: HKCU; Subkey: "Software\RegisteredApplications"; ValueType: string; ValueName: "Lightly"; ValueData: "Software\Clients\StartMenuInternet\Lightly\Capabilities"; Flags: uninsdeletevalue
Root: HKCU; Subkey: "Software\Clients\StartMenuInternet\Lightly"; ValueType: string; ValueData: "{cm:AppName}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Clients\StartMenuInternet\Lightly\DefaultIcon"; ValueType: string; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Clients\StartMenuInternet\Lightly\shell\open\command"; ValueType: string; ValueData: """{app}\lightly.exe"""
Root: HKCU; Subkey: "Software\Clients\StartMenuInternet\Lightly\Capabilities"; ValueType: string; ValueName: "ApplicationName"; ValueData: "{cm:AppName}"
Root: HKCU; Subkey: "Software\Clients\StartMenuInternet\Lightly\Capabilities"; ValueType: string; ValueName: "ApplicationDescription"; ValueData: "{cm:AppName}浏览器"
Root: HKCU; Subkey: "Software\Clients\StartMenuInternet\Lightly\Capabilities"; ValueType: string; ValueName: "ApplicationIcon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Clients\StartMenuInternet\Lightly\Capabilities\StartMenu"; ValueType: string; ValueName: "StartMenuInternet"; ValueData: "Lightly"
Root: HKCU; Subkey: "Software\Clients\StartMenuInternet\Lightly\Capabilities\URLAssociations"; ValueType: string; ValueName: "http"; ValueData: "LightlyURL"
Root: HKCU; Subkey: "Software\Clients\StartMenuInternet\Lightly\Capabilities\URLAssociations"; ValueType: string; ValueName: "https"; ValueData: "LightlyURL"
Root: HKCU; Subkey: "Software\Classes\LightlyURL"; ValueType: string; ValueData: "{cm:AppName}网页链接"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\LightlyURL"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\LightlyURL\DefaultIcon"; ValueType: string; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\LightlyURL\shell\open\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-url ""%1"""

Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe"; ValueType: string; ValueName: "FriendlyAppName"; ValueData: "{cm:AppName}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\DefaultIcon"; ValueType: string; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\shell\open\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".mp4"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".mkv"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".mov"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".avi"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".webm"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".m4v"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".wmv"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".flv"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".mpg"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".mpeg"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".ts"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".m2ts"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".3gp"; ValueData: ""

Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".asf"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".rm"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\Applications\lightly.exe\SupportedTypes"; ValueType: string; ValueName: ".rmvb"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mp4\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mp4\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mp4\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mp4\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mkv\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mkv\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mkv\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mkv\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mov\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mov\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mov\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mov\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.avi\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.avi\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.avi\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.avi\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.webm\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.webm\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.webm\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.webm\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.m4v\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.m4v\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.m4v\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.m4v\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.wmv\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.wmv\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.wmv\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.wmv\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.flv\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.flv\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.flv\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.flv\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mpg\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mpg\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mpg\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mpg\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mpeg\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mpeg\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mpeg\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.mpeg\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.ts\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.ts\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.ts\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.ts\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.m2ts\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.m2ts\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.m2ts\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.m2ts\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.3gp\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.3gp\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.3gp\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.3gp\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.asf\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.asf\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.asf\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.asf\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.rm\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.rm\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.rm\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.rm\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.rmvb\shell\ClearDownload.Play"; ValueType: string; ValueData: "{cm:PlayWithLightly}"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.rmvb\shell\ClearDownload.Play"; ValueType: string; ValueName: "Icon"; ValueData: "{app}\lightly.dll,0"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.rmvb\shell\ClearDownload.Play"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKCU; Subkey: "Software\Classes\SystemFileAssociations\.rmvb\shell\ClearDownload.Play\command"; ValueType: string; ValueData: """{app}\lightly.exe"" --open-video ""%1"""

[InstallDelete]
Type: filesandordirs; Name: "{app}\webview2-runtime"
Type: files; Name: "{app}\gopeed.exe"
Type: files; Name: "{app}\Gopeed-SOURCE.txt"
Type: files; Name: "{app}\Gopeed-LICENSE.txt"

[Code]
var
  RemoveUserData: Boolean;

procedure CurStepChanged(CurStep: TSetupStep);
var
  LegacyApplication: String;
begin
  if CurStep = ssPostInstall then
  begin
    { Keep existing file associations pointing at the renamed executable. }
    LegacyApplication := 'Software\Classes\Applications\clear_download.exe';
    if RegKeyExists(HKCU, LegacyApplication) then
    begin
      RegWriteStringValue(HKCU, LegacyApplication + '\shell\open\command', '',
        '"' + ExpandConstant('{app}\lightly.exe') + '" --open-video "%1"');
      RegWriteStringValue(HKCU, LegacyApplication + '\DefaultIcon', '',
        ExpandConstant('{app}\lightly.dll') + ',0');
    end;
    DeleteFile(ExpandConstant('{app}\clear_download.exe'));
    DeleteFile(ExpandConstant('{app}\clear_download.dll'));
    DeleteFile(ExpandConstant('{app}\clear_download_cleanup.exe'));
  end;
end;

function InitializeUninstall: Boolean;
var
  Form: TSetupForm;
  Info: TNewStaticText;
  Choice: TNewCheckBox;
  ContinueButton, CancelButton: TNewButton;
begin
  RemoveUserData := False;
  Result := True;
  { Quiet uninstall and upgrades must never implicitly erase user data. }
  if UninstallSilent then Exit;
  Form := CreateCustomForm(460, 240, False, True);
  try
    Form.Caption := '卸载轻';
    Info := TNewStaticText.Create(Form);
    Info.Parent := Form;
    Info.Left := ScaleX(20);
    Info.Top := ScaleY(20);
    Info.Width := Form.ClientWidth - ScaleX(40);
    Info.Height := ScaleY(94);
    Info.AutoSize := False;
    Info.WordWrap := True;
    Info.Caption := '默认保留用户数据，方便以后重新安装。' + #13#10#13#10 +
      '勾选下方选项后，将清除当前 Windows 用户的书签、设置、浏览历史、登录密码和同步凭据。云端数据及下载文件保留。';
    Choice := TNewCheckBox.Create(Form);
    Choice.Parent := Form;
    Choice.Left := ScaleX(20);
    Choice.Top := ScaleY(128);
    Choice.Width := Form.ClientWidth - ScaleX(40);
    Choice.Height := ScaleY(32);
    Choice.Caption := '同时删除此设备的用户数据（不可恢复）';
    Choice.Checked := False;
    ContinueButton := TNewButton.Create(Form);
    ContinueButton.Parent := Form;
    ContinueButton.SetBounds(Form.ClientWidth - ScaleX(206), Form.ClientHeight - ScaleY(44), ScaleX(96), ScaleY(28));
    ContinueButton.Caption := '继续卸载';
    ContinueButton.ModalResult := mrOk;
    ContinueButton.Default := True;
    CancelButton := TNewButton.Create(Form);
    CancelButton.Parent := Form;
    CancelButton.SetBounds(Form.ClientWidth - ScaleX(110), Form.ClientHeight - ScaleY(44), ScaleX(90), ScaleY(28));
    CancelButton.Caption := '取消';
    CancelButton.ModalResult := mrCancel;
    CancelButton.Cancel := True;
    Result := Form.ShowModal() = mrOk;
    if Result then RemoveUserData := Choice.Checked;
  finally
    Form.Free();
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  ExitCode: Integer;
begin
  if (CurUninstallStep = usUninstall) and RemoveUserData then
  begin
    if not Exec(ExpandConstant('{app}\lightly_cleanup.exe'), '--purge-user-data',
      ExpandConstant('{app}'), SW_HIDE, ewWaitUntilTerminated, ExitCode) then
      RaiseException('无法启动本机数据清理工具，卸载已停止。请重新安装此版本后重试。');
    if ExitCode = 3 then
      RaiseException('轻仍在运行。请先关闭所有窗口，再重新卸载。');
    if ExitCode = 5 then
      RaiseException('部分登录密码或同步凭据无法清理，卸载已停止。请检查 Windows 凭据管理器后重试。');
    if ExitCode <> 0 then
      RaiseException('部分本机数据无法清理，卸载已停止。请关闭程序并检查文件权限后重试。');
  end;
end;
