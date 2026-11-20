[Setup]
AppId={{08B4C1C3-493A-4368-9406-14562447D2D7}
AppName=轻
AppVersion=0.4.3
DefaultDirName={localappdata}\Programs\ClearDownload
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=..\dist
OutputBaseFilename=lightly-0.4.3-Setup-x64
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\clear_download.dll
Compression=lzma2/fast
SolidCompression=yes
WizardStyle=modern
AppMutex=Local\ClearDownload_7D531805_8E7B_4D22_91B3_AFE779EF8CE0

[Languages]
Name: "zh"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; Flags: unchecked

[Files]
#ifndef StageName
  #define StageName "clear-download-0.4.3-cef-windows"
#endif
Source: "..\dist\{#StageName}\*"; DestDir: "{app}"; Excludes: "observe-thunder-connections.ps1,gopeed.exe,Gopeed-SOURCE.txt,Gopeed-LICENSE.txt"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{userprograms}\轻"; Filename: "{app}\clear_download.exe"; WorkingDir: "{app}"; IconFilename: "{app}\clear_download.dll"
Name: "{userdesktop}\轻"; Filename: "{app}\clear_download.exe"; WorkingDir: "{app}"; IconFilename: "{app}\clear_download.dll"; Tasks: desktopicon

[InstallDelete]
Type: filesandordirs; Name: "{app}\webview2-runtime"
Type: files; Name: "{app}\gopeed.exe"
Type: files; Name: "{app}\Gopeed-SOURCE.txt"
Type: files; Name: "{app}\Gopeed-LICENSE.txt"

[Code]
var
  RemoveUserData: Boolean;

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
    if not Exec(ExpandConstant('{app}\clear_download_cleanup.exe'), '--purge-user-data',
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
