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
; The dashboard is already running when setup ends (Install-KodiSharedServer.ps1 restarts it with this version);
; this only opens the page. A page left open reloads by itself with the new version.
Filename: "{sys}\wscript.exe"; Parameters: """{app}\Dashboard.vbs"""; Description: "Open the dashboard in the browser (it is already running)"; Flags: postinstall nowait skipifsilent unchecked

[UninstallRun]
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\Uninstall-KodiSharedServer.ps1"""; Flags: runhidden; RunOnceId: "KslUninstall"

[Code]
var
  // Custom page: a list of shared folders, as many as needed (Add / Remove), instead of fixed fields.
  SharePage: TWizardPage;
  ShareList: TNewListBox;
  RemoveBtn: TNewButton;

// Adds a folder to the list, once (case-insensitive, without the trailing backslash except for a drive root).
procedure AddShare(Dir: String);
var
  I: Integer;
begin
  Dir := Trim(Dir);
  if Dir = '' then
    Exit;
  if (Length(Dir) > 3) then
    Dir := RemoveBackslash(Dir);
  for I := 0 to ShareList.Items.Count - 1 do
    if CompareText(ShareList.Items[I], Dir) = 0 then
      Exit;
  ShareList.Items.Add(Dir);
end;

// Adds every folder of a list separated by ;
procedure AddShares(List: String);
var
  P: Integer;
begin
  while List <> '' do
  begin
    P := Pos(';', List);
    if P = 0 then
    begin
      AddShare(List);
      List := '';
    end
    else
    begin
      AddShare(Copy(List, 1, P - 1));
      List := Copy(List, P + 1, Length(List));
    end;
  end;
end;

procedure UpdateButtons;
begin
  RemoveBtn.Enabled := ShareList.ItemIndex >= 0;
end;

procedure ListClick(Sender: TObject);
begin
  UpdateButtons;
end;

procedure AddClick(Sender: TObject);
var
  Dir: String;
begin
  Dir := '';
  if ShareList.ItemIndex >= 0 then
    Dir := ShareList.Items[ShareList.ItemIndex];
  if BrowseForFolder('Pick a folder your TVs see over NFS:', Dir, False) then
  begin
    AddShare(Dir);
    UpdateButtons;
  end;
end;

procedure RemoveClick(Sender: TObject);
var
  I: Integer;
begin
  I := ShareList.ItemIndex;
  if I < 0 then
    Exit;
  ShareList.Items.Delete(I);
  if I >= ShareList.Items.Count then
    I := ShareList.Items.Count - 1;
  ShareList.ItemIndex := I;
  UpdateButtons;
end;

// The shared folders saved for the dashboard in C:\ProgramData\KodiSharedLibrary\dashboard.json (setup 1.4.0+:
// "shares": ["G:\\MEDIA", ...], or a single string), separated by ;  '' when unknown.
function SavedShares: String;
var
  Raw: AnsiString;
  S, Item: String;
  P, Q: Integer;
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
  else
  begin
    // a single string: keep only up to its closing quote
    if (Length(S) = 0) or (S[1] <> '"') then
      Exit;
    Q := Pos('"', Copy(S, 2, Length(S)));
    if Q = 0 then
      Exit;
    S := Copy(S, 1, Q + 1);
  end;
  while True do
  begin
    P := Pos('"', S);
    if P = 0 then
      Break;
    S := Copy(S, P + 1, Length(S));
    Q := Pos('"', S);
    if Q = 0 then
      Break;
    Item := Copy(S, 1, Q - 1);
    StringChangeEx(Item, '\\', '\', True);
    if Item <> '' then
    begin
      if Result <> '' then
        Result := Result + ';';
      Result := Result + Item;
    end;
    S := Copy(S, Q + 1, Length(S));
  end;
end;

function ShareText: String;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to ShareList.Items.Count - 1 do
  begin
    if Result <> '' then
      Result := Result + ';';
    Result := Result + RemoveBackslash(ShareList.Items[I]);   // no trailing \ : it would escape the closing quote
  end;
end;

procedure InitializeWizard;
var
  Info: TNewStaticText;
  AddBtn: TNewButton;
  Saved: String;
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
    'Add each folder your NFS server shares with the TVs. If it shares a parent folder (for example ' +
    'G:\MEDIA with MOVIES and SERIES inside), add just that parent. Setup puts a small config file and ' +
    'the Kodi add-on in each one, so every TV can set itself up.';

  ShareList := TNewListBox.Create(SharePage);
  ShareList.Parent := SharePage.Surface;
  ShareList.Left := 0;
  ShareList.Top := ScaleY(64);
  ShareList.Width := SharePage.SurfaceWidth - ScaleX(92);
  ShareList.Height := SharePage.SurfaceHeight - ScaleY(64);
  ShareList.OnClick := @ListClick;

  AddBtn := TNewButton.Create(SharePage);
  AddBtn.Parent := SharePage.Surface;
  AddBtn.Caption := 'Add...';
  AddBtn.Left := SharePage.SurfaceWidth - ScaleX(82);
  AddBtn.Top := ShareList.Top;
  AddBtn.Width := ScaleX(82);
  AddBtn.Height := ScaleY(23);
  AddBtn.OnClick := @AddClick;

  RemoveBtn := TNewButton.Create(SharePage);
  RemoveBtn.Parent := SharePage.Surface;
  RemoveBtn.Caption := 'Remove';
  RemoveBtn.Left := AddBtn.Left;
  RemoveBtn.Top := AddBtn.Top + ScaleY(31);
  RemoveBtn.Width := ScaleX(82);
  RemoveBtn.Height := ScaleY(23);
  RemoveBtn.OnClick := @RemoveClick;

  // Prefill: what was entered last time (older setups kept two fields), else what an earlier setup saved
  // for the dashboard.
  Saved := GetPreviousData('Shares', '');
  if Saved = '' then
    Saved := GetPreviousData('Share1', '') + ';' + GetPreviousData('Share2', '');
  AddShares(Saved);
  if ShareList.Items.Count = 0 then
    AddShares(SavedShares);
  if ShareList.Items.Count > 0 then
    ShareList.ItemIndex := 0;
  UpdateButtons;
end;

// Remembered for the next run of this setup (Inno Setup keeps it in the uninstall registry key).
procedure RegisterPreviousData(PreviousDataKey: Integer);
begin
  SetPreviousData(PreviousDataKey, 'Shares', ShareText);
end;

function NextButtonClick(CurPageID: Integer): Boolean;
var
  I: Integer;
begin
  Result := True;
  if CurPageID <> SharePage.ID then
    Exit;
  if ShareList.Items.Count = 0 then
  begin
    MsgBox('Add at least one shared folder.', mbError, MB_OK);
    Result := False;
    Exit;
  end;
  for I := 0 to ShareList.Items.Count - 1 do
    if not DirExists(ShareList.Items[I]) then
    begin
      MsgBox('This folder does not exist:' + #13#10 + ShareList.Items[I] + #13#10#13#10 +
             'Remove it from the list or connect the drive.', mbError, MB_OK);
      ShareList.ItemIndex := I;
      UpdateButtons;
      Result := False;
      Exit;
    end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Params, ResFile, Msg, LogFile: String;
  Raw: AnsiString;
  ResultCode: Integer;
  Ran: Boolean;
begin
  if CurStep = ssPostInstall then
  begin
    SaveStringToFile(ExpandConstant('{app}\version.txt'), '{#AppVersion}', False);
    // The console closes by itself (-NoPause); the error and any warnings come back in this file and are shown here.
    ResFile := ExpandConstant('{tmp}\ksl-setup-result.txt');
    LogFile := ExpandConstant('{commonappdata}\KodiSharedLibrary\setup.log');
    DeleteFile(ResFile);
    Params := '-NoProfile -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\Install-KodiSharedServer.ps1') +
              '" -NoPause -ResultFile "' + ResFile + '" -SharePath "' + ShareText + '"';
    Ran := Exec('powershell.exe', Params, '', SW_SHOW, ewWaitUntilTerminated, ResultCode);
    Msg := '';
    if LoadStringFromFile(ResFile, Raw) then
      Msg := Trim(String(Raw));
    if (not Ran) or (ResultCode <> 0) then
    begin
      if Msg = '' then
        Msg := 'No details were recorded.';
      MsgBox('Server setup did not finish (code ' + IntToStr(ResultCode) + ').' + #13#10#13#10 + Msg + #13#10#13#10 +
             'Full log: ' + LogFile + #13#10 + 'Fix the problem and run this setup again.', mbError, MB_OK);
    end
    else if Msg <> '' then
      MsgBox('Server setup finished, with these notes:' + #13#10#13#10 + Msg + #13#10#13#10 + 'Full log: ' + LogFile,
             mbInformation, MB_OK);
  end;
end;
