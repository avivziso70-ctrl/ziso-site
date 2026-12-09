# Ziso terminal agent: runs on the main office PC, in the signed-in user's own session (Windows PowerShell 5.1).
#
# What it does: asks our server every two seconds "is there a charge for the counter terminal?" (crm_terminal_poll).
# When the till (on any device) asked for one, it writes the same one-line file Priority writes, runs Tranzila's own
# program exactly as Priority does (C:\Wintrans\TranzilaApplication.exe <input> <output>), reads the answer and sends
# back only: approved or not, the answer code and the last four digits.
#
# What it never does: it opens no port, never touches the COM port itself, never stops or restarts anything of
# Tranzila or Priority, and never starts a charge while Tranzila's program is already running (a charge from
# Priority) or within a few seconds after one. In that case the till is told "busy" and nothing waits in a queue.
#
#   agent.ps1              the loop (started at logon by the scheduled task "Ziso Terminal Agent")
#   agent.ps1 -SelfTest    builds the lines for known samples and reads sample answers; touches nothing, calls nobody
#
# Files: C:\ZisoTerminal\agent.json = {"token":"..."} (made by install.ps1, never leaves the PC),
#        C:\ZisoTerminal\agent.log (id, result, seconds; never a card detail), C:\ZisoTerminal\run\ (removed after each charge).
param([switch]$SelfTest)

$ErrorActionPreference = 'Stop'
$VERSION = '1.3'
$DIR  = 'C:\ZisoTerminal'
$RUN  = Join-Path $DIR 'run'
$LOG  = Join-Path $DIR 'agent.log'
$EXE  = 'C:\Wintrans\TranzilaApplication.exe'
$PROC = 'TranzilaApplication'
$API  = 'https://ppnjosyraosrdephsksu.supabase.co/rest/v1/rpc/'
$KEY  = 'sb_publishable_yjpTHQkvH5-l4v-HCcEj4w_ofAYpQmV'   # the site's public key; the agent's own token is in agent.json
$QUIET_AFTER = 8      # seconds to keep away after any run of Tranzila's program (its own lock against doubles is 5)
$MAX_WAIT    = 200    # seconds for the customer at the terminal (the longest real charge this year took 129)

function Build-Line($job) {
  # Same shape as the lines Priority writes ("Ashrait 96"): card all zeros = read on the terminal, amount in agorot.
  $agorot = [int]$job.agorot
  $pays = [int]$job.payments
  if ($agorot -lt 100 -or $agorot -gt 5000000) { throw 'bad amount' }
  $line = 'B0000000000000000000C' + $agorot
  if ($pays -le 1) { $line += 'D011150' }
  else {
    $first = [int]$job.first; $each = [int]$job.each; $more = [int]$job.more
    if ($more -ne $pays - 1 -or $first + $each * $more -ne $agorot -or $first -lt 1) { throw 'bad instalments' }
    $line += 'D018150F' + $first + 'G' + $each + 'H' + $more
  }
  $remark = [int]$job.remark
  if ($remark -lt 1 -or $remark -gt 99999) { throw 'bad remark' }
  return $line + 'I6T0000X' + $remark
}

function Read-Answer([string]$text, [int]$agorot) {
  # Only the first three characters are read unless the charge was approved; the rest of the line is never kept.
  # The message is a short code; the server turns it into the words the staff see.
  $r = @{ status = 'failed'; response = $null; last4 = $null; message = 'unclear' }
  if (-not $text) { $r.message = 'no_answer'; return $r }
  $t = $text.TrimStart([char]0xFEFF).Trim()
  if ($t.Length -lt 3 -or $t.Substring(0, 3) -notmatch '^[0-9]{3}$') { return $r }
  $code = $t.Substring(0, 3); $r.response = $code
  if ($code -eq '000') {
    if ($t.Length -ge 43 -and $t.Substring(35, 8) -match '^[0-9]{8}$' -and [int]$t.Substring(35, 8) -eq $agorot) {
      $r.status = 'approved'; $r.message = 'approved'
      if ($t.Substring(19, 4) -match '^[0-9]{4}$') { $r.last4 = $t.Substring(19, 4) }
    } else { $r.message = 'amount_mismatch' }
  }
  elseif ($code -eq '200') { $r.status = 'cancelled'; $r.message = 'cancelled_on_terminal' }
  elseif ($code -eq '010') { $r.status = 'failed';    $r.message = 'not_ready' }
  else                     { $r.status = 'declined';  $r.message = 'declined' }
  return $r
}

$WIN32 = @"
using System; using System.Text; using System.Collections.Generic; using System.Runtime.InteropServices;
public static class ZisoWin {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr p, EnumProc f, IntPtr l);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  public static string Text(IntPtr h) { var s = new StringBuilder(256); GetWindowText(h, s, 256); return s.ToString(); }
  public static string Cls(IntPtr h) { var s = new StringBuilder(256); GetClassName(h, s, 256); return s.ToString(); }
  public static List<IntPtr> Tops(uint pid) {
    var r = new List<IntPtr>();
    EnumWindows((h, l) => { uint p; GetWindowThreadProcessId(h, out p); if (p == pid) r.Add(h); return true; }, IntPtr.Zero);
    return r;
  }
  public static List<IntPtr> Kids(IntPtr top) { var r = new List<IntPtr>(); EnumChildWindows(top, (h, l) => { r.Add(h); return true; }, IntPtr.Zero); return r; }
}
"@

if ($SelfTest) {
  $ok = $true
  function Check($name, $got, $want) { if ($got -ceq $want) { "ok   $name" } else { $script:ok = $false; "FAIL $name`n     got  $got`n     want $want" } }
  # the three real lines of Priority seen in the logs, rebuilt from their numbers
  Check 'regular 580.01'  (Build-Line @{ agorot = 58001;  payments = 1; first = 58001;  each = 58001;  more = 0; remark = 5849 }) 'B0000000000000000000C58001D011150I6T0000X5849'
  Check '3 x 200'         (Build-Line @{ agorot = 60000;  payments = 3; first = 20000;  each = 20000;  more = 2; remark = 5570 }) 'B0000000000000000000C60000D018150F20000G20000H2I6T0000X5570'
  Check '2 uneven'        (Build-Line @{ agorot = 251623; payments = 2; first = 125811; each = 125812; more = 1; remark = 5789 }) 'B0000000000000000000C251623D018150F125811G125812H1I6T0000X5789'
  $made = '000' + ('0' * 16) + '4321' + ('0' * 12) + '00000100' + ('0' * 102)
  $a = Read-Answer $made 100
  Check 'approved'        ($a.status + ' ' + $a.response + ' ' + $a.last4) 'approved 000 4321'
  $a = Read-Answer $made 200
  Check 'other amount'    $a.status 'failed'
  Check 'cancelled'       (Read-Answer ('200' + ('0' * 139)) 100).status 'cancelled'
  Check 'not ready'       (Read-Answer ('010' + ('0' * 141)) 100).status 'failed'
  Check 'refused'         (Read-Answer ('004' + ('0' * 142)) 100).status 'declined'
  Check 'rubbish'         (Read-Answer 'abc' 100).status 'failed'
  Check 'empty'           (Read-Answer '' 100).message 'no_answer'
  try { Build-Line @{ agorot = 50; payments = 1; remark = 9001 } | Out-Null; $ok = $false; 'FAIL tiny amount passed' } catch { 'ok   tiny amount refused' }
  try { Build-Line @{ agorot = 60000; payments = 3; first = 20000; each = 20000; more = 1; remark = 9001 } | Out-Null; $ok = $false; 'FAIL bad split passed' } catch { 'ok   bad split refused' }
  try { Add-Type -TypeDefinition $WIN32; [void][ZisoWin]::Tops([uint32]$PID); 'ok   window helper compiles' } catch { $ok = $false; 'FAIL window helper: ' + $_.Exception.Message }
  if ($ok) { 'ALL OK'; exit 0 } else { 'SOME FAILED'; exit 1 }
}

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\ZisoTerminalAgent', [ref]$created)
if (-not $created) { exit 0 }                                # one agent only

function Log([string]$m) {
  try {
    if ((Test-Path $LOG) -and (Get-Item $LOG).Length -gt 1MB) { Move-Item $LOG ($LOG + '.old') -Force }
    Add-Content -Path $LOG -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $m) -Encoding UTF8
  } catch {}
}
function Rpc([string]$name, $body) {
  $json = [Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Compress))
  return Invoke-RestMethod -Method Post -Uri ($API + $name) -Body $json -ContentType 'application/json; charset=utf-8' -Headers @{ apikey = $KEY; Authorization = 'Bearer ' + $KEY } -TimeoutSec 15
}
function Tranzila-Running { return [bool](Get-Process -Name $PROC -ErrorAction SilentlyContinue) }
function Done($id, $a) {
  for ($i = 0; $i -lt 40; $i++) {                            # the answer must reach the till even if the network blinks
    try { Rpc 'crm_terminal_done' @{ p_token = $TOKEN; p_id = $id; p_status = $a.status; p_response = $a.response; p_last4 = $a.last4; p_message = $a.message } | Out-Null; return }
    catch { Start-Sleep -Seconds 4 }
  }
  Log "job ${id}: the answer could not be sent"
}

function Press-Emv($p) {
  # Read from the program itself (9.12.2026, static look at TranzilaApplication 1.6.8): in this mode it reads the input
  # file at start, then opens a small top-level window (no title) with three buttons and waits for a person: "EMV"
  # (btnMinimize) sends the deal to the pinpad; this is the click staff make at the PC on every charge from Priority.
  # We click "EMV" with BM_CLICK, only in a window of the process we started. Works even if the window is hidden.
  try { if (-not ('ZisoWin' -as [type])) { Add-Type -TypeDefinition $WIN32 } } catch { return 'no_win32' }
  $t0 = Get-Date
  while (((Get-Date) - $t0).TotalSeconds -lt 30) {
    if ($p.HasExited) { return 'exited' }
    foreach ($w in [ZisoWin]::Tops([uint32]$p.Id)) {
      foreach ($k in [ZisoWin]::Kids($w)) {
        if ([ZisoWin]::Text($k) -eq 'EMV' -and [ZisoWin]::Cls($k) -match 'BUTTON') {
          if (-not [ZisoWin]::IsWindowEnabled($k)) { return 'emv_disabled' }        # the program could not start the pinpad
          if (-not [ZisoWin]::IsWindowVisible($w)) { [ZisoWin]::ShowWindow($w, 1) | Out-Null }
          Start-Sleep -Milliseconds 500
          [ZisoWin]::PostMessage($k, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null   # BM_CLICK
          return 'pressed'
        }
      }
    }
    Start-Sleep -Milliseconds 300
  }
  try {                                                         # for the log: what windows did it have
    $d = foreach ($w in [ZisoWin]::Tops([uint32]$p.Id)) { [ZisoWin]::Cls($w) + '/' + [ZisoWin]::IsWindowVisible($w) + '/' + ((@([ZisoWin]::Kids($w) | ForEach-Object { [ZisoWin]::Cls($_) }) | Select-Object -First 6) -join ',') }
    Log ('windows: ' + ($d -join ' | '))
  } catch {}
  return 'no_window'
}
function Stop-Ours($p) {
  # only the process this agent started, never Priority's
  try { if (-not $p.HasExited) { $p.CloseMainWindow() | Out-Null; $p.WaitForExit(5000) | Out-Null } } catch {}
  try { if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force } } catch {}
}

function Run-Job($job) {
  $id = [long]$job.id
  $fail = @{ status = 'failed'; response = $null; last4 = $null; message = '' }
  if (-not (Test-Path $EXE)) { $fail.message = 'exe_missing'; Done $id $fail; Log "job ${id}: exe missing"; return }
  if (Tranzila-Running) { Done $id @{ status = 'busy'; response = $null; last4 = $null; message = 'busy' }; Log "job ${id}: busy"; return }
  try { $line = Build-Line $job } catch { $fail.message = 'bad_request'; Done $id $fail; Log "job ${id}: $($_.Exception.Message)"; return }
  $in = Join-Path $RUN "j$id.txt"; $out = Join-Path $RUN "j$id.tmp"
  $started = Get-Date
  try {
    if (-not (Test-Path $RUN)) { New-Item -ItemType Directory -Path $RUN | Out-Null }
    Remove-Item (Join-Path $RUN '*') -Force -ErrorAction SilentlyContinue   # the program takes the first .txt it finds here
    [IO.File]::WriteAllText($in, $line + "`r`n", [Text.Encoding]::ASCII)   # must exist BEFORE the program starts
    $p = Start-Process -FilePath $EXE -ArgumentList ('"' + $in + '" "' + $out + '"') -WorkingDirectory (Split-Path $EXE) -WindowStyle Normal -PassThru
  } catch { $fail.message = 'start_failed'; Done $id $fail; Log "job ${id}: start failed: $($_.Exception.Message)"; return }
  $press = Press-Emv $p
  Log ("job ${id}: EMV " + $press + ' after ' + [int]((Get-Date) - $started).TotalSeconds + 's')
  if ($press -ne 'pressed') {
    Stop-Ours $p; Remove-Item $in, $out -Force -ErrorAction SilentlyContinue
    $fail.message = 'start_failed'; Done $id $fail; return
  }
  $text = $null
  while (((Get-Date) - $started).TotalSeconds -lt $MAX_WAIT) {
    Start-Sleep -Milliseconds 400
    if ((Test-Path $out) -and (Get-Item $out).Length -ge 3) {
      Start-Sleep -Milliseconds 600                          # let it finish writing
      try { $text = [IO.File]::ReadAllText($out) } catch { $text = $null }
      if ($text) { break }
    }
    if ($p.HasExited -and -not (Test-Path $out)) { Start-Sleep -Milliseconds 800; if (-not (Test-Path $out)) { break } }
  }
  if (-not $p.HasExited) {                                   # it exits by itself after an answer; give it a moment
    $p.WaitForExit(15000) | Out-Null
    if (-not $p.HasExited) { Stop-Ours $p; Log "job ${id}: our own Tranzila window was closed so Priority can use the terminal" }
  }
  $a = Read-Answer $text ([int]$job.agorot)
  $text = $null
  Remove-Item $in, $out -Force -ErrorAction SilentlyContinue  # the answer file holds card details: it never stays on disk
  Done $id $a
  Log ("job ${id}: " + $a.status + ' ' + $a.response + ' ' + [int]((Get-Date) - $started).TotalSeconds + 's')
}

$TOKEN = $null
try { $TOKEN = (Get-Content (Join-Path $DIR 'agent.json') -Raw | ConvertFrom-Json).token } catch {}
if (-not $TOKEN) { Log 'no token in agent.json'; exit 1 }
Log "agent $VERSION started"
$lastSeen = [DateTime]::MinValue; $errs = 0
while ($true) {
  $busy = Tranzila-Running
  if ($busy) { $lastSeen = Get-Date }
  $quiet = $busy -or (((Get-Date) - $lastSeen).TotalSeconds -lt $QUIET_AFTER)
  if (-not $quiet -and (Test-Path (Join-Path $RUN '*'))) { Remove-Item (Join-Path $RUN '*') -Force -ErrorAction SilentlyContinue }   # an answer that came after we gave up
  try {
    $job = Rpc 'crm_terminal_poll' @{ p_token = $TOKEN; p_busy = $quiet; p_version = $VERSION }
    $errs = 0
    if ($job -and $job.id) { Run-Job $job; $lastSeen = Get-Date }
  } catch {
    $errs++
    if ($errs -eq 1 -or $errs % 100 -eq 0) { Log ('poll failed: ' + $_.Exception.Message) }
    if ($errs -gt 5) { Start-Sleep -Seconds 8 }
  }
  Start-Sleep -Seconds 2
}
