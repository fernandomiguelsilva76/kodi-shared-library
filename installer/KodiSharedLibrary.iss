; Inno Setup script for the Kodi Shared Library server (Windows PC).
; Built by GitHub Actions; locally: run build.py first, then compile with ISCC.exe.

#define AppVersion GetEnv("KSL_VERSION")
#if AppVersion == ""
  #define AppVersion "1.0.0"
#endif

[Setup]
AppId={{8C3B6C1E-5D2A-4B7E-9C1F-2A6D4E8B9F01}
AppName=Kodi Shared Library Server
AppVersion={#AppVersion}
AppPublisher=Kodi Shared Library
AppPublisherURL=https://github.com/fernandomiguelsilva76/kodi-shared-library
DefaultDirName={autopf}\Kodi Shared Library
DisableProgramGroupPage=yes
PrivilegesRequired=admin
OutputDir=..\dist
OutputBaseFilename=KodiSharedLibrary-Setup-{#AppVersion}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
UninstallDisplayName=Kodi Shared Library Server
SetupLogging=yes

[Files]
Source: "..\pc\*.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\pc\schema.sql"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\pc\Restore.cmd"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\dist\site\repo\repository.kodisharedlibrary\*.zip"; DestDir: "{app}\addons"; Flags: ignoreversion
Source: "..\dist\site\repo\service.sharedlibrary\*.zip"; DestDir: "{app}\addons"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\Kodi Shared Library\Restore a backup"; Filename: "{app}\Restore.cmd"

[UninstallRun]
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\Uninstall-KodiSharedServer.ps1"""; Flags: runhidden; RunOnceId: "KslUninstall"

[Code]
var
  SharePage: TInputDirWizardPage;

procedure InitializeWizard;
begin
  SharePage := CreateInputDirPage(wpSelectDir,
    'NFS shared folders',
    'Which folders do your TVs see over NFS?',
    'Pick the root of each folder your NFS server shares with the TVs (for example D:\Movies).' + #13#10 +
    'Setup puts a small config file and the Kodi add-on there, so each TV can set itself up.' + #13#10 +
    'The second folder is optional.',
    False, '');
  SharePage.Add('Shared folder 1:');
  SharePage.Add('Shared folder 2 (optional):');
end;

function NextButtonClick(CurPageID: Integer): Boolean;
begin
  Result := True;
  if (CurPageID = SharePage.ID) and (Trim(SharePage.Values[0]) = '') then
  begin
    MsgBox('Pick at least one shared folder.', mbError, MB_OK);
    Result := False;
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Shares, Params: String;
  ResultCode: Integer;
begin
  if CurStep = ssPostInstall then
  begin
    Shares := RemoveBackslash(Trim(SharePage.Values[0]));
    if Trim(SharePage.Values[1]) <> '' then
      Shares := Shares + ';' + RemoveBackslash(Trim(SharePage.Values[1]));
    Params := '-NoProfile -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\Install-KodiSharedServer.ps1') +
              '" -SharePath "' + Shares + '"';
    if (not Exec('powershell.exe', Params, '', SW_SHOW, ewWaitUntilTerminated, ResultCode)) or (ResultCode <> 0) then
      MsgBox('Server setup did not finish (code ' + IntToStr(ResultCode) + ').' + #13#10 +
             'Check the console window, fix the problem and run this setup again.', mbError, MB_OK);
  end;
end;
