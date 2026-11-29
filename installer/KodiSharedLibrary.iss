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
Source: "..\pc\Dashboard.cmd"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\pc\Dashboard.vbs"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\pc\dashboard.html"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\addon\service.sharedlibrary\resources\logo.png"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\dist\site\repo\repository.kodisharedlibrary\*.zip"; DestDir: "{app}\addons"; Flags: ignoreversion
Source: "..\dist\site\repo\service.sharedlibrary\*.zip"; DestDir: "{app}\addons"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\Kodi Shared Library\Kodi Shared Library Dashboard"; Filename: "{sys}\wscript.exe"; Parameters: """{app}\Dashboard.vbs"""; WorkingDir: "{app}"; Comment: "Opens the dashboard in your browser"
Name: "{autoprograms}\Kodi Shared Library\Restore a backup"; Filename: "{app}\Restore.cmd"

[Run]
Filename: "{sys}\wscript.exe"; Parameters: """{app}\Dashboard.vbs"""; Description: "Open the dashboard"; Flags: postinstall nowait skipifsilent unchecked

[UninstallRun]
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\Uninstall-KodiSharedServer.ps1"""; Flags: runhidden; RunOnceId: "KslUninstall"

[Code]
var
  // Custom page (not TInputDirWizardPage): that one rejects an empty field, so an optional folder was impossible.
  SharePage: TWizardPage;
  ShareEdit: array[0..1] of TNewEdit;

procedure BrowseClick(Sender: TObject);
var
  I: Integer;
  Dir: String;
begin
  I := TNewButton(Sender).Tag;
  Dir := ShareEdit[I].Text;
  if BrowseForFolder('Pick a folder your TVs see over NFS:', Dir, False) then
    ShareEdit[I].Text := Dir;
end;

procedure AddFolderRow(I: Integer; Caption: String; Top: Integer);
var
  L: TNewStaticText;
  B: TNewButton;
begin
  L := TNewStaticText.Create(SharePage);
  L.Parent := SharePage.Surface;
  L.Caption := Caption;
  L.Left := 0;
  L.Top := Top;

  ShareEdit[I] := TNewEdit.Create(SharePage);
  ShareEdit[I].Parent := SharePage.Surface;
  ShareEdit[I].Left := 0;
  ShareEdit[I].Top := Top + ScaleY(18);
  ShareEdit[I].Width := SharePage.SurfaceWidth - ScaleX(92);

  B := TNewButton.Create(SharePage);
  B.Parent := SharePage.Surface;
  B.Caption := 'Browse...';
  B.Tag := I;
  B.Left := SharePage.SurfaceWidth - ScaleX(82);
  B.Top := ShareEdit[I].Top - ScaleY(1);
  B.Width := ScaleX(82);
  B.Height := ScaleY(23);
  B.OnClick := @BrowseClick;
end;

// Shared folder number Index (0-based) from C:\ProgramData\KodiSharedLibrary\dashboard.json, written by
// setup 1.4.0+ as  "shares": ["G:\\MEDIA", ...]  (or a single string). '' when unknown.
function SavedShare(Index: Integer): String;
var
  Raw: AnsiString;
  S: String;
  P, Q, N: Integer;
begin
  Result := '';
  if not LoadStringFromFile(ExpandConstant('{commonappdata}\KodiSharedLibrary\dashboard.json'), Raw) then
    Exit;
  S := String(Raw);
  P := Pos('"shares"', S);
  if P = 0 then
    Exit;
  S := Trim(Copy(S, P + 8, Length(S)));
  if (Length(S) = 0) or (S[1] <> ':') then
    Exit;
  S := Trim(Copy(S, 2, Length(S)));
  if (Length(S) > 0) and (S[1] = '[') then
  begin
    Q := Pos(']', S);
    if Q = 0 then
      Exit;
    S := Copy(S, 2, Q - 2);
  end
  else if Index > 0 then
    Exit;                           // a single string: there is only a first folder
  N := 0;
  while True do
  begin
    P := Pos('"', S);
    if P = 0 then
      Break;
    S := Copy(S, P + 1, Length(S));
    Q := Pos('"', S);
    if Q = 0 then
      Break;
    if N = Index then
    begin
      Result := Copy(S, 1, Q - 1);
      StringChangeEx(Result, '\\', '\', True);
      Exit;
    end;
    S := Copy(S, Q + 1, Length(S));
    N := N + 1;
    if (Pos('"', S) = 0) or ((Pos(',', S) = 0) and (N > 0)) then
      Break;
  end;
end;

procedure InitializeWizard;
var
  Info: TNewStaticText;
begin
  SharePage := CreateCustomPage(wpSelectDir, 'NFS shared folders', 'Which folders do your TVs see over NFS?');

  Info := TNewStaticText.Create(SharePage);
  Info.Parent := SharePage.Surface;
  Info.Left := 0;
  Info.Top := 0;
  Info.Width := SharePage.SurfaceWidth;
  Info.WordWrap := True;
  Info.AutoSize := True;
  Info.Caption :=
    'Pick the folder your NFS server shares with the TVs. If it shares a parent folder (for example ' +
    'G:\MEDIA with MOVIES and SERIES inside), pick just that parent. If it shares the folders separately, ' +
    'pick each one. Setup puts a small config file and the Kodi add-on there, so each TV can set itself up.';

  AddFolderRow(0, 'Shared folder:', ScaleY(64));
  AddFolderRow(1, 'Second shared folder (optional, leave empty if not needed):', ScaleY(124));

  // Prefill: what was entered last time, else what an earlier setup saved for the dashboard.
  ShareEdit[0].Text := GetPreviousData('Share1', SavedShare(0));
  ShareEdit[1].Text := GetPreviousData('Share2', SavedShare(1));
end;

// Remembered for the next run of this setup (Inno Setup keeps it in the uninstall registry key).
procedure RegisterPreviousData(PreviousDataKey: Integer);
begin
  SetPreviousData(PreviousDataKey, 'Share1', Trim(ShareEdit[0].Text));
  SetPreviousData(PreviousDataKey, 'Share2', Trim(ShareEdit[1].Text));
end;

function NextButtonClick(CurPageID: Integer): Boolean;
var
  I: Integer;
begin
  Result := True;
  if CurPageID <> SharePage.ID then
    Exit;
  if Trim(ShareEdit[0].Text) = '' then
  begin
    MsgBox('Pick at least one shared folder.', mbError, MB_OK);
    Result := False;
    Exit;
  end;
  for I := 0 to 1 do
    if (Trim(ShareEdit[I].Text) <> '') and (not DirExists(Trim(ShareEdit[I].Text))) then
    begin
      MsgBox('This folder does not exist:' + #13#10 + Trim(ShareEdit[I].Text), mbError, MB_OK);
      Result := False;
      Exit;
    end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Shares, Params: String;
  ResultCode: Integer;
begin
  if CurStep = ssPostInstall then
  begin
    SaveStringToFile(ExpandConstant('{app}\version.txt'), '{#AppVersion}', False);
    Shares := RemoveBackslash(Trim(ShareEdit[0].Text));
    if (Trim(ShareEdit[1].Text) <> '') and (CompareText(Trim(ShareEdit[1].Text), Trim(ShareEdit[0].Text)) <> 0) then
      Shares := Shares + ';' + RemoveBackslash(Trim(ShareEdit[1].Text));
    Params := '-NoProfile -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\Install-KodiSharedServer.ps1') +
              '" -SharePath "' + Shares + '"';
    if (not Exec('powershell.exe', Params, '', SW_SHOW, ewWaitUntilTerminated, ResultCode)) or (ResultCode <> 0) then
      MsgBox('Server setup did not finish (code ' + IntToStr(ResultCode) + ').' + #13#10 +
             'Check the console window, fix the problem and run this setup again.', mbError, MB_OK);
  end;
end;
