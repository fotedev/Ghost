#Requires -Version 5.1
<#
watch_workbuddy_taskbar.ps1 - keep every WorkBuddy window's taskbar identity stamped.

Why this exists (verified 2026-12-26 on the installed 5.13.4): the app calls
app.setAppUserModelId("WorkBuddy.WorkBuddyAI") at the PROCESS level,
unconditionally, with no instance component (sandbox-artifact-download.js
resolveWin32AppUserModelId reads the remote product config). Every instance
therefore shares one process AUMID and the shell merges all windows into ONE
taskbar button. The shell honors System.AppUserModel.ID on a WINDOW's
property store with TOP precedence and regroups live (the ZCode-proven
mechanism), so this watcher stamps each main window: Primary =
WorkBuddy.WorkBuddyAI, clone cN = WorkBuddy.WorkBuddyAI.cN (matching the
shortcut AUMIDs from install_workbuddy_clone_shortcuts.ps1, so pins and
windows group together).

Every stamp is a KICK (brief .kick-suffixed identity, then the final one):
the shell does not always rebuild an existing group when a stamp lands on a
window it already grouped, leaving a stale icon behind (ZCode-verified
2026-09-26). First-seen windows get one kick even when their store is
already correct.

Classification is by the strongest PROCESS MARKER first (shared
suite_status_lib window classifier): a main running from a per-color
WorkBuddyAI-<Color>.exe copy is that clone ('exe copy'), Electron children
carry --user-data-dir=<clone config>\app ('markers'), so a clone is identified
even mid-splash. Window titles are the fallback only ("WorkBuddy AI" Primary,
"WorkBuddy AI [N]" clones - app-driven from WORKBUDDY_INSTANCE_NUMBER) and are
never guessed when ambiguous.

The Primary-shortcut hijack (pinning a clone window can rewrite the stock
"WorkBuddy AI.lnk" with a clone AUMID and/or wipe its icon - the cross-suite
EC-C01 class) is self-healed: a read-only check every 60th pass invokes the
shortcuts installer's -RepairPrimaryAumid only when a hijack is present.

Usage:
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\watch_workbuddy_taskbar.ps1            # resident watcher
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\watch_workbuddy_taskbar.ps1 -RunOnce   # single pass, exit
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\watch_workbuddy_taskbar.ps1 -RunOnce -CheckPrimaryHijack
  ... -InstallAutostart   # hidden shortcut in the Startup folder (survives reboots)
  ... -RemoveAutostart    # remove that shortcut

Notes:
  - Resident loop guarded by a named mutex AND a startup process scan (the
    scan catches stale copies whose mutex name differs). -RunOnce always runs.
    The launcher probes the same mutex name 'GhostWorkBuddyTaskbarWatcher'.
  - The console titles itself "WorkBuddy Taskbar Watcher (pid N)".
  - The writer needs the same or higher integrity level as the WorkBuddy
    windows (UIPI): a non-elevated watcher cannot stamp an elevated window
    and logs FAILED with the reason. Launch clones non-elevated.
  - Get-Process exposes one main window per process; extra windows inside one
    instance are out of scope.
#>
param(
    [switch]$RunOnce,
    [switch]$CheckPrimaryHijack,
    [int]$IntervalSeconds = 5,
    [string]$LogFile = (Join-Path $env:LOCALAPPDATA 'watch-workbuddy-taskbar\taskbar.log'),
    [switch]$InstallAutostart,
    [switch]$RemoveAutostart
)

$ErrorActionPreference = 'Continue'

# Per-window instance classification rides the shared suite-status lib
# (the TA-2 pattern); the AUMID tables, stamping and title-race policy stay here.
. (Join-Path $PSScriptRoot 'suite_status_lib.ps1')

# Instance map: expected AppUserModel.ID per window. Base kept in sync with
# install_workbuddy_clone_shortcuts.ps1. Titles are the app-driven names
# (Primary bare, clones "[N]" from WORKBUDDY_INSTANCE_NUMBER).
$Instances = @(
    @{ Name = 'Primary'; Title = 'WorkBuddy AI';      Aumid = 'WorkBuddy.WorkBuddyAI' },
    @{ Name = 'c1';      Title = 'WorkBuddy AI [2]';  Aumid = 'WorkBuddy.WorkBuddyAI.c1' },
    @{ Name = 'c2';      Title = 'WorkBuddy AI [3]';  Aumid = 'WorkBuddy.WorkBuddyAI.c2' },
    @{ Name = 'c3';      Title = 'WorkBuddy AI [4]';  Aumid = 'WorkBuddy.WorkBuddyAI.c3' },
    @{ Name = 'c4';      Title = 'WorkBuddy AI [5]';  Aumid = 'WorkBuddy.WorkBuddyAI.c4' },
    @{ Name = 'c5';      Title = 'WorkBuddy AI [6]';  Aumid = 'WorkBuddy.WorkBuddyAI.c5' }
)
$BaseAumid = 'WorkBuddy.WorkBuddyAI'

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
public class WorkbuddyWindowAumid {
    [StructLayout(LayoutKind.Sequential)] public struct PROPERTYKEY { public Guid fmtid; public uint pid; }
    [StructLayout(LayoutKind.Explicit)]
    public struct PROPVARIANT {
        [FieldOffset(0)] public ushort vt;
        [FieldOffset(8)] public IntPtr pointerValue;
        [FieldOffset(8)] public long longValue;
    }
    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IPropertyStore {
        void GetCount(out uint cProps);
        void GetAt(uint iProp, out PROPERTYKEY pkey);
        void GetValue(ref PROPERTYKEY key, out PROPVARIANT pv);
        void SetValue(ref PROPERTYKEY key, ref PROPVARIANT pv);
        void Commit();
    }
    [DllImport("shell32.dll")] public static extern int SHGetPropertyStoreForWindow(IntPtr hwnd, ref Guid riid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore store);
    // oleaut32 dropped this export in Win10 19041.7548 (2026-07 CU) - ole32 keeps it
    [DllImport("ole32.dll")] public static extern int PropVariantClear(ref PROPVARIANT pv);
    public static readonly PROPERTYKEY PKEY_AUMID = new PROPERTYKEY { fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), pid = 5 };
    static Guid IID_IPropertyStore = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99");
    // Stamp + read back; returns what the store actually holds.
    public static string Stamp(IntPtr hwnd, string aumid) {
        IPropertyStore store;
        int hr = SHGetPropertyStoreForWindow(hwnd, ref IID_IPropertyStore, out store);
        if (hr != 0) return "<hr=0x" + hr.ToString("X") + ">";
        IntPtr pStr = Marshal.StringToCoTaskMemUni(aumid);
        try {
            PROPVARIANT pv = new PROPVARIANT();
            pv.vt = 31; // VT_LPWSTR
            pv.pointerValue = pStr;
            var key = PKEY_AUMID;
            store.SetValue(ref key, ref pv);
            store.Commit();
        } finally { Marshal.FreeCoTaskMem(pStr); }
        return Read(hwnd);
    }
    public static string Read(IntPtr hwnd) {
        IPropertyStore store;
        int hr = SHGetPropertyStoreForWindow(hwnd, ref IID_IPropertyStore, out store);
        if (hr != 0) return "<hr=0x" + hr.ToString("X") + ">";
        PROPVARIANT back;
        var key = PKEY_AUMID;
        store.GetValue(ref key, out back);
        // VT_LPWSTR is CoTaskMem-allocated by the property store: copy the
        // string out first, then free the variant, or the resident watcher
        // leaks on every 5 s read.
        string result;
        if (back.vt == 31) result = Marshal.PtrToStringUni(back.pointerValue);
        else if (back.vt == 0) result = "<EMPTY>";
        else result = "<readback vt=" + back.vt + ">";
        PropVariantClear(ref back);
        return result;
    }
}
"@

function Write-WatchLog {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $dir = Split-Path -Parent $LogFile
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if ((Test-Path -LiteralPath $LogFile) -and ((Get-Item -LiteralPath $LogFile -ErrorAction SilentlyContinue).Length -gt 1MB)) {
        Remove-Item -LiteralPath $LogFile -Force
    }
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
    if ($Level -eq 'FAIL') { Write-Host $line -ForegroundColor Red }
    elseif ($Level -eq 'WARN') { Write-Host $line -ForegroundColor Yellow }
    elseif ($Level -eq 'STAMP') { Write-Host $line -ForegroundColor Cyan }
    else { Write-Host $line }
}

# The shell does not reliably re-evaluate an existing taskbar group when a
# stamp lands on a window it already grouped (ZCode-verified). A KICK forces
# the rebuild: a brief .kick-suffixed identity, then the final one.
function Invoke-IdentityKick {
    param($Win, $Inst, [string]$Cur)
    $hwnd = $Win.MainWindowHandle
    [void][WorkbuddyWindowAumid]::Stamp($hwnd, "$($Inst.Aumid).kick")
    Start-Sleep -Milliseconds 300
    $got = [WorkbuddyWindowAumid]::Stamp($hwnd, $Inst.Aumid)
    Write-WatchLog ('{0}: pid {1} hwnd 0x{2:X} title "{3}" identity "{4}" -> kicked via "{5}.kick" -> stamped "{6}"' -f $Inst.Name, $Win.Id, [Int64]$hwnd, $Win.MainWindowTitle, $Cur, $Inst.Aumid, $got) 'STAMP'
    if ($got -ne $Inst.Aumid) {
        Write-WatchLog ('{0}: FAILED - read-back "{1}" != "{2}". If this watcher runs at a lower integrity level than the WorkBuddy window (UIPI), run it from the same level or higher.' -f $Inst.Name, $got, $Inst.Aumid) 'FAIL'
    }
}

function Set-WindowIdentity {
    param($Win, $Inst, [switch]$FirstSeen)
    $cur = [WorkbuddyWindowAumid]::Read($Win.MainWindowHandle)
    if ($cur -eq $Inst.Aumid -and -not $FirstSeen) { return }
    Invoke-IdentityKick -Win $Win -Inst $Inst -Cur $cur
}

$SeenHwnds = @{}
$instByName = @{}
foreach ($i in $Instances) { $instByName[$i.Name] = $i }

function Invoke-IdentityPass {
    $wins = @(Get-Process -Name 'WorkBuddyAI*' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 })
    if ($wins.Count -eq 0) {
        if ($SeenHwnds.Count -gt 0) { $SeenHwnds.Clear() }
        return
    }
    $procSnapshot = @(Get-CimInstance Win32_Process -Filter "Name LIKE 'WorkBuddyAI%'" -ErrorAction SilentlyContinue -OperationTimeoutSec 5)
    $rows = Get-GhostSuiteWindowClassification -Suite workbuddy -Procs $procSnapshot -Windows $wins
    $winsById = @{}
    foreach ($w in $wins) { $winsById[[int]$w.Id] = $w }
    $classified = @()
    foreach ($row in @($rows)) {
        $w = $winsById[$row.ProcessId]
        if (-not $w) { continue }
        # 'exe copy' is the strongest clone signal once per-color exe copies
        # (WorkBuddyAI-<Color>.exe) exist; watch_suite_taskbar.ps1 carries it too.
        if ($row.Signal -in @('exe copy', 'markers', 'bare main', 'title')) {
            $inst = $instByName[$row.Instance]
            if (-not $inst) { continue }
            # Title-race guard: markers can say Primary for a just-spawned
            # clone tree before its children exist, but a "[N]"-suffixed title
            # can never be Primary (the app derives it from the instance
            # number env) - the number wins there.
            if ($row.Instance -eq 'Primary') {
                foreach ($cand in $Instances) {
                    if ($cand.Name -ne 'Primary' -and $cand.Title -eq $row.MainWindowTitle) {
                        Write-WatchLog ("{0}: pid {1} markers said Primary but title is '{2}' - trusting title" -f $cand.Name, $w.Id, $row.MainWindowTitle) 'WARN'
                        $inst = $cand
                        break
                    }
                }
            }
            $firstSeen = -not $SeenHwnds.ContainsKey([Int64]$w.MainWindowHandle)
            $SeenHwnds[[Int64]$w.MainWindowHandle] = $true
            $classified += ,@($w, $inst, $firstSeen)
        }
    }
    foreach ($pair in $classified) {
        Set-WindowIdentity -Win $pair[0] -Inst $pair[1] -FirstSeen:$pair[2]
    }
    foreach ($g in (@($rows) | Where-Object { $_.Signal -eq 'ambiguous title' } | Group-Object -Property MainWindowTitle)) {
        Write-WatchLog ("{0}: {1} windows titled '{2}' - ambiguous, stamping skipped" -f $g.Name, $g.Count, $g.Name) 'WARN'
    }
    $barePrimary = @(@($rows) | Where-Object { $_.Signal -eq 'unclassifiable' -and $_.MainWindowTitle -eq 'WorkBuddy AI' })
    if ($barePrimary.Count -eq 1) {
        Write-WatchLog ("{0}: lone window titled '{1}' with no WMI data for pid {2} - ambiguous (could be a splash-phase clone), stamping skipped" -f 'WorkBuddy AI', 'WorkBuddy AI', $barePrimary[0].ProcessId) 'WARN'
    }
    elseif ($barePrimary.Count -gt 1) {
        Write-WatchLog ("{0}: {1} windows titled '{2}' - ambiguous, stamping skipped" -f 'WorkBuddy AI', $barePrimary.Count, 'WorkBuddy AI') 'WARN'
    }
    $liveHwnds = @{}
    foreach ($w in $wins) { $liveHwnds[[Int64]$w.MainWindowHandle] = $true }
    foreach ($h in @($SeenHwnds.Keys)) {
        if (-not $liveHwnds.ContainsKey([Int64]$h)) { $SeenHwnds.Remove($h) }
    }
}

$script:HijackCheckPass = 0

function Get-PrimaryLnkHijack {
    # Read-only check, two verified shapes: a clone-suffixed AUMID on the
    # stock lnk, or a wiped/missing stock icon. Target drift onto an exe copy
    # cannot happen here (no per-color exe copies in this suite) - the stock
    # target is the root stub; a non-stub target is still reported.
    $paths = @(
        (Join-Path ([Environment]::GetFolderPath('Desktop')) 'WorkBuddy AI.lnk'),
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\WorkBuddy AI.lnk')
    )
    $stubExe = Join-Path $env:LOCALAPPDATA 'Programs\WorkBuddyAI\WorkBuddyAI.exe'
    $shell = $null
    try { $shell = New-Object -ComObject Shell.Application } catch { return @() }
    $ws = $null
    try { $ws = New-Object -ComObject WScript.Shell } catch { return @() }
    $hijacked = @()
    foreach ($p in $paths) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $id = $null
        $ns = $shell.Namespace((Split-Path -Parent $p))
        if (-not $ns) { continue }
        $item = $ns.ParseName((Split-Path -Leaf $p))
        if (-not $item) { continue }
        $id = [string]$item.ExtendedProperty('System.AppUserModel.ID')
        $sc = $ws.CreateShortcut($p)
        $reason = $null
        if ($id -and $id.StartsWith($BaseAumid + '.')) { $reason = "clone-suffixed AUMID '$id'" }
        elseif ([string]::IsNullOrWhiteSpace($sc.IconLocation) -or $sc.IconLocation -like ',*') { $reason = "icon wiped ('$($sc.IconLocation)')" }
        elseif ((Test-Path -LiteralPath $stubExe) -and $sc.TargetPath -and ($sc.TargetPath -ine $stubExe)) { $reason = "target drifted to '$($sc.TargetPath)'" }
        if ($reason) {
            $hijacked += [pscustomobject]@{ Path = $p; Aumid = $id; Reason = $reason }
        }
    }
    return $hijacked
}

function Invoke-PrimaryHijackGuard {
    param([int]$EveryPasses = 60, [switch]$Repair)
    $script:HijackCheckPass++
    if ($EveryPasses -gt 1 -and (($script:HijackCheckPass % $EveryPasses) -ne 0)) { return }
    $hits = @(Get-PrimaryLnkHijack)
    if ($hits.Count -eq 0) { return }
    foreach ($hit in $hits) {
        Write-WatchLog ('Primary shortcut hijack detected: {0} - {1}' -f $hit.Path, $hit.Reason) 'WARN'
    }
    if (-not $Repair) {
        Write-WatchLog 'hijack check only (no -Repair): run -RunOnce -CheckPrimaryHijack or keep the resident watcher running to self-heal it' 'WARN'
        return
    }
    try {
        $repairScript = Join-Path $PSScriptRoot 'install_workbuddy_clone_shortcuts.ps1'
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $psExe
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $repairScript + '" -RepairPrimaryAumid'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $soTask = $proc.StandardOutput.ReadToEndAsync()
        $seTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(120000)) {
            try { $proc.Kill() } catch { }
            Write-WatchLog 'hijack repair child timed out after 120s - killed' 'FAIL'
        }
        $out = ($soTask.Result + $seTask.Result)
        if (-not [string]::IsNullOrWhiteSpace($out)) {
            $repairDir = Split-Path -Parent $LogFile
            if (-not (Test-Path -LiteralPath $repairDir)) { New-Item -ItemType Directory -Path $repairDir -Force | Out-Null }
            Add-Content -LiteralPath $LogFile -Value ($out.Trim()) -Encoding UTF8
        }
    } catch {
        Write-WatchLog ('hijack repair launch FAILED: {0}' -f $_.Exception.Message) 'FAIL'
        return
    }
    $still = @(Get-PrimaryLnkHijack)
    if ($still.Count -eq 0) {
        Write-WatchLog 'Primary shortcut hijack repaired (AUMID and icon). Re-check the taskbar buttons; an Explorer/icon refresh may still be required once.' 'REPAIR'
    } else {
        foreach ($hit in $still) {
            Write-WatchLog ('hijack repair FAILED - {0} still: {1}' -f $hit.Path, $hit.Reason) 'FAIL'
        }
    }
}

# ---- Autostart management (Startup-folder shortcut, no registry) ----
if ($InstallAutostart -or $RemoveAutostart) {
    $lnkPath = Join-Path ([Environment]::GetFolderPath('Startup')) 'WorkBuddy taskbar watcher.lnk'
    if ($RemoveAutostart) {
        if (Test-Path -LiteralPath $lnkPath) {
            Remove-Item -LiteralPath $lnkPath -Force
            if (Test-Path -LiteralPath $lnkPath) { Write-WatchLog "autostart REMOVE FAILED - $lnkPath still exists" 'FAIL' }
            else { Write-WatchLog "autostart removed: $lnkPath" }
        } else {
            Write-WatchLog "autostart already absent: $lnkPath" 'WARN'
        }
        exit 0
    }
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($lnkPath)
    $sc.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $sc.Arguments = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
    $sc.WorkingDirectory = Split-Path -Parent $PSCommandPath
    $sc.Description = 'Keeps WorkBuddy window taskbar identities stamped (anti-merge watcher)'
    $sc.Save()
    $chk = $shell.CreateShortcut($lnkPath)
    if ($chk.TargetPath -eq $sc.TargetPath -and $chk.Arguments -eq $sc.Arguments) {
        Write-WatchLog "autostart installed: $lnkPath"
    } else {
        Write-WatchLog "autostart INSTALL FAILED - read-back mismatch on $lnkPath" 'FAIL'
    }
    exit 0
}

# ---- Resident / one-shot loop ----
if ($RunOnce) {
    Invoke-IdentityPass
    Invoke-PrimaryHijackGuard -EveryPasses 1 -Repair:$CheckPrimaryHijack
    Write-WatchLog 'single pass complete (-RunOnce)'
    exit 0
}

try { $Host.UI.RawUI.WindowTitle = 'WorkBuddy Taskbar Watcher (pid {0})' -f $PID } catch { }

function Get-OtherWatcherPids {
    $leaf = (Split-Path -Leaf $PSCommandPath).ToLowerInvariant()
    $found = @()
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue -OperationTimeoutSec 5)
    foreach ($p in $procs) {
        if ([int]$p.ProcessId -eq $PID) { continue }
        $cl = ""
        if ($p.CommandLine) { $cl = $p.CommandLine.ToLowerInvariant() }
        if (-not $cl.Contains($leaf)) { continue }
        if ($cl.Contains("-runonce")) { continue }
        $found += [int]$p.ProcessId
    }
    return $found
}

$others = Get-OtherWatcherPids
if ($others.Count -gt 0) {
    Write-WatchLog ('watcher already running (pid {0}) - exiting. Close that console or stop the pid first.' -f ($others -join ', ')) 'WARN'
    exit 0
}

$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'GhostWorkBuddyTaskbarWatcher', [ref]$created)
if (-not $created) {
    $holder = Get-OtherWatcherPids
    $who = ''
    if ($holder.Count -gt 0) { $who = ' by pid ' + ($holder -join ', ') }
    Write-WatchLog ('watcher already running (mutex held{0}) - exiting. Check the log or Task Manager.' -f $who) 'WARN'
    $mutex.Close()
    exit 0
}
Write-WatchLog ('watcher started (pid {0}, interval {1}s, script {2})' -f $PID, $IntervalSeconds, $PSCommandPath)
try {
    while ($true) {
        Invoke-IdentityPass
        Invoke-PrimaryHijackGuard -Repair
        Start-Sleep -Seconds $IntervalSeconds
    }
} finally {
    $mutex.Close()
    Write-WatchLog 'watcher stopped'
}
