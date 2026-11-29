# MockKd.ps1 -- fake kd.exe for the Round 19 break-in delivery tests.
# Mimics the observable kdnet session just closely enough to prove the
# delivery mechanism: parses -logo <path> and -c $$><script> from its
# argv, writes the connect banner + kernel banner to the log, then
# reads stdin; on '.break' it runs the -c script (appending its .echo
# lines and `bu` acks to the log); on 'g' it records a resume.
# Modes (extra argv flags):
#   -breakatconnect : run the -c script at connect (the initial
#     break-in happened -- the lucky timing).
#   -noconnect      : never write the connect banner (kd never
#     connects -- the target never offers).
#   -noc-on-break   : '.break' breaks in but the -c script does NOT
#     run (the -c token only fires at the true initial breakpoint --
#     the pessimistic semantics; the break-in must then replay the
#     init lines via stdin).
#   -bonc           : break in as soon as the session begins
#     (Microsoft Learn, KD Command-Line Options: -bonc "will break
#     into the target as soon as the session begins"). The mock
#     breaks in right after the connect banner and runs the -c
#     script -- the real kd.exe with -bonc on its argv does the
#     same at connect, no stdin involved.
#   -d              : break in as soon as a kernel module is loaded
#     (same page: -d "will break into the target computer as soon
#     as a kernel module is loaded"). The mock breaks in after the
#     first "refs.sys loaded." line -- the first module load after
#     connect in the real r19 log.
# Default (no flags): the round 18 behaviour -- the target never
# breaks in on its own, so without a '.break' on stdin the -c script
# never runs and no KD-INIT marker ever appears.
# No param block on purpose: the kd-style argv (-k, -y, -logo, -c)
# must land in $args untouched, exactly as Start-CleanKdSession
# passes it via ProcessStartInfo.ArgumentList.
$logo = $null
$init = $null
$breakAtConnect = $false
$noConnect = $false
$noCOnBreak = $false
$bonc = $false
$breakOnModuleLoad = $false
for ($i = 0; $i -lt $args.Count; $i++) {
    if ($args[$i] -eq '-logo' -and ($i + 1) -lt $args.Count) { $logo = $args[$i + 1] }
    if ($args[$i] -eq '-c' -and ($i + 1) -lt $args.Count) {
        if ($args[$i + 1] -match '^\$\$>(.+)$') { $init = $Matches[1] }
    }
    if ($args[$i] -eq '-breakatconnect') { $breakAtConnect = $true }
    if ($args[$i] -eq '-noconnect') { $noConnect = $true }
    if ($args[$i] -eq '-noc-on-break') { $noCOnBreak = $true }
    if ($args[$i] -eq '-bonc') { $bonc = $true }
    if ($args[$i] -eq '-d') { $breakOnModuleLoad = $true }
}
if (-not $logo) { exit 1 }

function Add-MockKdLogLine {
    param([string] $Line)
    [System.IO.File]::AppendAllText($logo, ($Line + "`n"))
}

$script:mockBpCount = 0
$script:mockPendingLines = @()
$script:mockScriptRan = $false

function Invoke-MockKdScriptLine {
    param([string] $Line)
    # Executes one init-script line the way kd would: .echo prints,
    # bu issues a breakpoint, bl lists, g resumes (and stops the
    # script -- the lines after `g` run at the NEXT break-in).
    # Returns $true when the line was `g` (stop executing).
    $t = $Line.Trim()
    if ($t -match '^\.echo\s+(.*)$') {
        Add-MockKdLogLine -Line $Matches[1]
        return $false
    }
    if ($t -match '^bu\s') {
        Add-MockKdLogLine -Line ('kd> ' + $t)
        $script:mockBpCount++
        Add-MockKdLogLine -Line ('Breakpoint {0} created (deferred)' -f $script:mockBpCount)
        return $false
    }
    if ($t -eq 'bl') {
        Add-MockKdLogLine -Line ' 0 e 00000000`00000000  0001 (0001)  0:****  nt!KeBugCheckEx'
        return $false
    }
    if ($t -eq 'g') {
        Add-MockKdLogLine -Line '*** TARGET RESUMED ***'
        return $true
    }
    Add-MockKdLogLine -Line ('kd> ' + $t)
    return $false
}

function Invoke-MockKdScript {
    param([string[]] $Lines)
    # Runs the init lines until `g`; the rest stay pending for the
    # next break-in (real kd behaviour -- G ISSUED prints at the
    # next break-in, not in this one).
    $rest = @()
    $stopped = $false
    foreach ($l in $Lines) {
        if ($stopped) { $rest += $l; continue }
        if (Invoke-MockKdScriptLine -Line $l) { $stopped = $true }
    }
    $script:mockPendingLines = $rest
    $script:mockScriptRan = $true
}

if (-not $noConnect) {
    # The kdnet handshake takes a moment: the connect banner lands
    # ~1 s in, so the caller's connect poll actually polls.
    Start-Sleep -Seconds 1
    Add-MockKdLogLine -Line 'Connected to target 127.0.0.1 on port 50002 on local IP 0.0.0.0.'
    Add-MockKdLogLine -Line 'Connected to Windows 10 22621 x64 target at (Sat Nov 28 22:21:12.692 2026 (UTC + 0:00)), ptr64 TRUE'
    Add-MockKdLogLine -Line 'Kernel Debugger connection established.'
    Add-MockKdLogLine -Line 'Windows 10 Kernel Version 22621 MP (1 procs) Free x64'
    Add-MockKdLogLine -Line 'Kernel base = 0xfffff807`08400000 PsLoadedModuleList = 0xfffff807`09013010'
    Add-MockKdLogLine -Line 'System Uptime: 0 days 0:00:12.559'
    Add-MockKdLogLine -Line 'We are running at normal mode.'
    if ($bonc) {
        # -bonc: break in as soon as the session begins -- right
        # after connect, before any module loads.
        Add-MockKdLogLine -Line 'MOCK: break-in via -bonc'
        Add-MockKdLogLine -Line 'Break instruction exception - code 80000003 (first chance)'
        if ($init -and (Test-Path -LiteralPath $init)) {
            Add-MockKdLogLine -Line ('1: kd> $$>' + $init)
            Invoke-MockKdScript -Lines (Get-Content -LiteralPath $init)
        }
    }
    Add-MockKdLogLine -Line 'refs.sys loaded.'
    if ($breakOnModuleLoad -and -not $bonc) {
        # -d: break in as soon as a kernel module is loaded -- the
        # first module load after connect.
        Add-MockKdLogLine -Line 'MOCK: break-in via -d'
        Add-MockKdLogLine -Line 'Break instruction exception - code 80000003 (first chance)'
        if ($init -and (Test-Path -LiteralPath $init)) {
            Add-MockKdLogLine -Line ('1: kd> $$>' + $init)
            Invoke-MockKdScript -Lines (Get-Content -LiteralPath $init)
        }
    }
    Add-MockKdLogLine -Line 'refs.sys loaded.'
    if ($breakAtConnect -and $init -and (Test-Path -LiteralPath $init)) {
        Invoke-MockKdScript -Lines (Get-Content -LiteralPath $init)
    }
}

while ($true) {
    $line = [Console]::In.ReadLine()
    if ($null -eq $line) { break }
    $t = $line.Trim()
    if ($t -eq '.break') {
        Add-MockKdLogLine -Line 'kd> .break'
        if ($script:mockPendingLines.Count -gt 0) {
            # The script stopped at `g` last time: the lines after
            # it run at this break-in.
            $pending = $script:mockPendingLines
            $script:mockPendingLines = @()
            foreach ($l in $pending) { $null = Invoke-MockKdScriptLine -Line $l }
        }
        elseif (-not $script:mockScriptRan -and -not $noCOnBreak -and $init -and (Test-Path -LiteralPath $init)) {
            # The -c script runs at the first break-in.
            Invoke-MockKdScript -Lines (Get-Content -LiteralPath $init)
        }
        elseif (-not $script:mockScriptRan -and $noCOnBreak) {
            # Pessimistic semantics: -c only fires at the true
            # initial breakpoint, so this break runs nothing.
            Add-MockKdLogLine -Line 'Break instruction exception - code 80000003 (first chance)'
        }
    }
    elseif ($t -eq 'g') {
        Add-MockKdLogLine -Line 'kd> g'
        Add-MockKdLogLine -Line '*** TARGET RESUMED ***'
    }
    else {
        # A debugger command typed at the prompt (the stage-2 replay
        # sends the init lines one by one).
        $null = Invoke-MockKdScriptLine -Line $t
    }
}
exit 0
