; Inno Setup script for the LocalFiles Windows installer.
#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif

[Setup]
AppId={{8C7E3F52-4A1B-4C55-9E0A-1F2D6B7C9A10}
AppName=LocalFiles
AppVersion={#AppVersion}
AppPublisher=LocalFiles
DefaultDirName={localappdata}\Programs\LocalFiles
DefaultGroupName=LocalFiles
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputBaseFilename=LocalFiles-Setup-{#AppVersion}
OutputDir=..\..\out
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
CloseApplications=force
SetupIconFile=..\LocalFiles.App\app.ico
UninstallDisplayIcon={app}\LocalFiles.exe
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible

[Files]
Source: "..\..\out\win-x64\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{autoprograms}\LocalFiles"; Filename: "{app}\LocalFiles.exe"
Name: "{autodesktop}\LocalFiles"; Filename: "{app}\LocalFiles.exe"; Tasks: desktopicon
; Right-click › Send to › LocalFiles
Name: "{usersendto}\LocalFiles"; Filename: "{app}\LocalFiles.exe"; Parameters: "--send"

[Registry]
; Right-click a folder › Sync with LocalFiles (on Windows 11 it's under "Show more options")
Root: HKCU; Subkey: "Software\Classes\Directory\shell\LocalFilesSync"; ValueType: string; ValueName: ""; ValueData: "Sync with LocalFiles"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\Directory\shell\LocalFilesSync"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\LocalFiles.exe"""
Root: HKCU; Subkey: "Software\Classes\Directory\shell\LocalFilesSync\command"; ValueType: string; ValueName: ""; ValueData: """{app}\LocalFiles.exe"" --sync ""%1"""

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; Flags: unchecked

[Run]
Filename: "{app}\LocalFiles.exe"; Description: "Start LocalFiles"; Flags: nowait postinstall skipifsilent
; In-app updates run this installer silently; start the new version when it's done.
Filename: "{app}\LocalFiles.exe"; Flags: nowait runasoriginaluser; Check: WizardSilent
