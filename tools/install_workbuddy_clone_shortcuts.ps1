#Requires -Version 5.1
<#
.SYNOPSIS
  Install/remove the WorkBuddy clone shortcuts (Desktop + Start Menu).

.DESCRIPTION
  One "WorkBuddy <Color>.lnk" per clone (c1..c5 = Blue/Yellow/Green/Red/
  Orange), targeting src\windows\launch_workbuddy_clone.ps1 -Instance <cN>
  (a .lnk cannot set env vars - the launcher owns the WORKBUDDY_* env block).
  Each shortcut carries AppUserModel.ID = WorkBuddy.WorkBuddyAI.<cN> (written
  via IPropertyStore; read back ONLY via Shell.Application ExtendedProperty -
  raw .lnk byte decoding misaligns on odd offsets, EC-C09) and the per-color
  branded icon (tools\workbuddy-<color>-branding\tray_icon.ico; missing icon
  falls back to the stock stub icon, loudly).

  Base AUMID: the app calls setAppUserModelId with the product-config value
  "WorkBuddy.WorkBuddyAI" unconditionally (sandbox-artifact-download.js
  resolveWin32AppUserModelId in the 5.13.4 app.asar) and the stock shortcuts
  carry exactly that (verified on this host). The installer adopts the stock
  lnk's AUMID only when UNSUFFIXED (a clone-suffixed stock read would stamp
  .cN.cN onto every clone - the 14-C1 poisoning class; the constant is kept
  and -RepairPrimaryAumid heals the stock lnk).

.PARAMETER Remove
  Delete the clone shortcuts (verify-after on every delete).

.PARAMETER RepairPrimaryAumid
  Check the stock "WorkBuddy AI.lnk" shortcuts (Desktop + Start Menu): a
  clone-suffixed AUMID is stripped back to the base and the icon restored to
  the stock stub exe. Foreign AUMIDs are left untouched.

.PARAMETER Instance
  Scope to one clone (c1..c5). Default: all five.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\install_workbuddy_clone_shortcuts.ps1
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\install_workbuddy_clone_shortcuts.ps1 -RepairPrimaryAumid
#>
param(
    [switch]$Remove,
    [switch]$RepairPrimaryAumid,
    [ValidateSet('c1','c2','c3','c4','c5','')]
    [string]$Instance = ''
)
$ErrorActionPreference = 'Stop'

$scriptPath = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
$RepoRoot   = Split-Path -Parent $scriptPath
$Launcher   = Join-Path $RepoRoot 'src\windows\launch_workbuddy_clone.ps1'
$InstallRoot = Join-Path $env:LOCALAPPDATA 'Programs\WorkBuddyAI'
$StubExe = Join-Path $InstallRoot 'WorkBuddyAI.exe'
$Desktop    = [Environment]::GetFolderPath('Desktop')
$StartMenu  = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'

if (-not (Test-Path $Launcher)) { Write-Error "launcher not found: $Launcher" }

# Display names use the shared color vocabulary ("WorkBuddy <Color>.lnk");
# instance keys/dirs/AUMIDs stay frozen. (No legacy names exist yet - the
# suite is greenfield - but the cleanup shape is kept for renames.)
$InstanceDefs = @{
    'c1' = @{ ShortcutName = 'WorkBuddy Blue.lnk';   LegacyShortcutName = 'WorkBuddy c1.lnk'; BrandingRepo = 'workbuddy-blue-branding';   DisplayName = 'Blue' }
    'c2' = @{ ShortcutName = 'WorkBuddy Yellow.lnk'; LegacyShortcutName = 'WorkBuddy c2.lnk'; BrandingRepo = 'workbuddy-yellow-branding'; DisplayName = 'Yellow' }
    'c3' = @{ ShortcutName = 'WorkBuddy Green.lnk';  LegacyShortcutName = 'WorkBuddy c3.lnk'; BrandingRepo = 'workbuddy-green-branding';  DisplayName = 'Green' }
    'c4' = @{ ShortcutName = 'WorkBuddy Red.lnk';    LegacyShortcutName = 'WorkBuddy c4.lnk'; BrandingRepo = 'workbuddy-red-branding';    DisplayName = 'Red' }
    'c5' = @{ ShortcutName = 'WorkBuddy Orange.lnk'; LegacyShortcutName = 'WorkBuddy c5.lnk'; BrandingRepo = 'workbuddy-orange-branding'; DisplayName = 'Orange' }
}

$TargetIds = if ($Instance) { @($Instance) } else { @('c1','c2','c3','c4','c5') }

# --- AUMID plumbing: COM IPersistFile + IPropertyStore (the live-verified
# --- ShellLink route shared with the other suite installers).
function Add-AumidType {
  if ('ShortcutAumid' -as [type]) { return }
  $cs = @'
using System;
using System.Runtime.InteropServices;

public static class ShortcutAumid
{
    [ComImport, Guid("00021401-0000-0000-C000-000000000046")]
    private class ShellLinkCom { }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("0000010B-0000-0000-C000-000000000046")]
    private interface IPersistFile
    {
        void GetClassID(out Guid pClassID);
        [PreserveSig] int IsDirty();
        void Load([MarshalAs(UnmanagedType.LPWStr)] string pszFileName, uint dwMode);
        void Save([MarshalAs(UnmanagedType.LPWStr)] string pszFileName, bool fRemember);
        void SaveCompleted([MarshalAs(UnmanagedType.LPWStr)] string pszFileName);
        void GetCurFile([MarshalAs(UnmanagedType.LPWStr)] out string ppszFileName);
    }

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    private struct PROPERTYKEY { public Guid fmtid; public uint pid; }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")]
    private interface IPropertyStore
    {
        [PreserveSig] int GetCount(out uint cProps);
        [PreserveSig] int GetAt(uint iProp, out PROPERTYKEY pkey);
        [PreserveSig] int GetValue(ref PROPERTYKEY key, out PROPVARIANT pv);
        [PreserveSig] int SetValue(ref PROPERTYKEY key, ref PROPVARIANT pv);
        [PreserveSig] int Commit();
    }

    [StructLayout(LayoutKind.Explicit, Size = 24)] // native x64 PROPVARIANT is 24 bytes
    private struct PROPVARIANT
    {
        [FieldOffset(0)] public ushort vt;
        [FieldOffset(8)] public IntPtr ptr;
    }

    private const ushort VT_LPWSTR = 31;
    private static PROPERTYKEY AppIdKey()
    {
        PROPERTYKEY k;
        k.fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");
        k.pid = 5;
        return k;
    }

    public static void Set(string lnkPath, string aumid)
    {
        IPersistFile pf = (IPersistFile)new ShellLinkCom();
        pf.Load(lnkPath, 2); // STGM_READWRITE
        IPropertyStore ps = (IPropertyStore)pf;
        PROPERTYKEY key = AppIdKey();
        PROPVARIANT pv = new PROPVARIANT();
        pv.vt = VT_LPWSTR;
        pv.ptr = Marshal.StringToCoTaskMemUni(aumid);
        int hr = ps.SetValue(ref key, ref pv);
        Marshal.FreeCoTaskMem(pv.ptr);
        if (hr != 0) Marshal.ThrowExceptionForHR(hr);
        hr = ps.Commit();
        if (hr != 0) Marshal.ThrowExceptionForHR(hr);
        pf.Save(lnkPath, true);
    }
}
'@
  Add-Type -TypeDefinition $cs
}

function Get-ShortcutAumid {
    param([string]$LnkPath)
    try {
        $shell  = New-Object -ComObject Shell.Application
        $folder = $shell.Namespace((Split-Path -Parent $LnkPath))
        $item   = $folder.ParseName((Split-Path -Leaf $LnkPath))
        $val    = $item.ExtendedProperty('System.AppUserModel.ID')
        if ($val) { return [string]$val }
    } catch { }
    return $null
}

function Set-ShortcutAumid {
    param([string]$LnkPath, [string]$Aumid)
    Add-AumidType
    [ShortcutAumid]::Set($LnkPath, $Aumid)
}

$script:Failed = $false

$BaseAumid = 'WorkBuddy.WorkBuddyAI'
$stockLnk  = Join-Path $StartMenu 'WorkBuddy AI.lnk'
if (Test-Path $stockLnk) {
    $readAumid = Get-ShortcutAumid $stockLnk
    if ($readAumid -and ($readAumid -notmatch '\.c\d+$')) { $BaseAumid = $readAumid }
    elseif ($readAumid) { Write-Warning "stock WorkBuddy AI.lnk AUMID '$readAumid' is clone-suffixed - keeping the '$BaseAumid' constant (run -RepairPrimaryAumid to heal the stock lnk)" }
}

if ($RepairPrimaryAumid) {
    if (-not (Test-Path $StubExe)) { Write-Error "stock stub not found ($StubExe) - cannot restore the stock icon" }
    $repaired = 0
    foreach ($lnk in @((Join-Path $Desktop 'WorkBuddy AI.lnk'), (Join-Path $StartMenu 'WorkBuddy AI.lnk'))) {
        if (-not (Test-Path $lnk)) { continue }
        $aumid = Get-ShortcutAumid $lnk
        if (-not $aumid) { Write-Host "no AUMID on $lnk - nothing to repair"; continue }
        if ($aumid -eq $BaseAumid) { Write-Host "clean    : $lnk ($aumid)"; continue }
        if (-not $aumid.StartsWith($BaseAumid + '.')) {
            Write-Host "foreign  : $lnk AUMID '$aumid' does not start with '$BaseAumid.' - leaving untouched"
            continue
        }
        Set-ShortcutAumid -LnkPath $lnk -Aumid $BaseAumid
        $sh2 = New-Object -ComObject WScript.Shell
        $s2  = $sh2.CreateShortcut($lnk)
        $s2.IconLocation = "$StubExe,0"
        $s2.Save()
        $back = Get-ShortcutAumid $lnk
        $chk  = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
        $ok   = ($back -eq $BaseAumid) -and ($chk.IconLocation -like "$StubExe*")
        Write-Host ("{0} : repaired {1} -> aumid={2} icon={3}" -f $(if ($ok) {'OK  '} else {'FAIL'}), $lnk, $back, $chk.IconLocation)
        if ($ok) { $repaired++ } else { $script:Failed = $true }
    }
    if ($repaired -gt 0) {
        Write-Host ""
        Write-Host "repaired $repaired shortcut(s). Pin WorkBuddy AI again from a running Primary window if the Start pin still looks wrong."
    } else {
        Write-Host "nothing needed repairing."
    }
    if (-not $Remove) {
        if ($script:Failed) { Write-Host 'FAILED - see FAIL lines above.' -ForegroundColor Red; exit 1 }
        return
    }
    Write-Host ""
    Write-Host "repair done - continuing to -Remove."
}

$sh = New-Object -ComObject WScript.Shell

foreach ($id in $TargetIds) {
    $def      = $InstanceDefs[$id]
    $iconPath = Join-Path $RepoRoot "tools\$($def.BrandingRepo)\tray_icon.ico"
    $aumid    = "$BaseAumid.$id"

    foreach ($root in @($Desktop, $StartMenu)) {
        $lnk = Join-Path $root $def.ShortcutName
        $legacyLnk = Join-Path $root $def.LegacyShortcutName
        if ($Remove) {
            foreach ($candidate in @($lnk, $legacyLnk)) {
                if (Test-Path -LiteralPath $candidate) {
                    Remove-Item -LiteralPath $candidate -Force
                    if (Test-Path -LiteralPath $candidate) {
                        Write-Host "FAILED: still exists after delete: $candidate" -ForegroundColor Red
                        $script:Failed = $true
                    } else {
                        Write-Host "removed: $candidate"
                    }
                }
            }
            continue
        }
        if ((Test-Path $legacyLnk) -and ($legacyLnk -ine $lnk)) {
            Remove-Item $legacyLnk -Force
            Write-Host "removed legacy: $legacyLnk"
        }
        $iconUse = $iconPath
        if (-not (Test-Path $iconUse)) {
            Write-Warning "icon missing ($iconUse) - falling back to the stock stub icon"
            $iconUse = $StubExe
        }
        if (-not (Test-Path $iconUse)) {
            Write-Warning "stock stub not found either ($StubExe) - falling back to the powershell host icon"
            $iconUse = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
        }
        $s = $sh.CreateShortcut($lnk)
        $s.TargetPath       = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
        $s.Arguments        = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Launcher`" -Instance $id"
        $s.WorkingDirectory = Split-Path -Parent $Launcher
        $s.IconLocation     = "$iconUse,0"
        $s.Description      = "WorkBuddy $($def.DisplayName) clone - isolated clone home"
        $s.Save()

        try { Set-ShortcutAumid -LnkPath $lnk -Aumid $aumid } catch { Write-Warning "AUMID set failed on $lnk : $($_.Exception.Message)"; $script:Failed = $true }

        $chk = $sh.CreateShortcut($lnk)
        $aumidBack = Get-ShortcutAumid $lnk
        $ok  = ($chk.TargetPath -eq 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe') -and
               ($chk.Arguments -match "launch_workbuddy_clone\.ps1.*-Instance $id") -and
               ($aumidBack -eq $aumid)
        if (-not $ok) { $script:Failed = $true }
        Write-Host ("{0} : {1}  aumid={2}" -f $(if ($ok) {'OK  '} else {'FAIL'}), $lnk, $(if ($aumidBack) { $aumidBack } else { '<none>' }))
    }
}

if (-not $Remove) {
    Write-Host ""
    Write-Host "shortcuts installed. Start clones SEQUENTIALLY (double-click one at a time," -ForegroundColor Green
    Write-Host "each launch respects the -MaxConcurrent RAM guard), or use the GHOST.bat WorkBuddy menu Launch ALL row." -ForegroundColor Green
}
if ($script:Failed) { Write-Host 'FAILED - see FAIL lines above.' -ForegroundColor Red; exit 1 }
