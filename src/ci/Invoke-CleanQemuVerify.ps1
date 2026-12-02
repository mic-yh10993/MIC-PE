#Requires -Version 7.0
<#
.SYNOPSIS
    QEMU screenshot verification for the MIC-PE clean rebuild.

.DESCRIPTION
    The clean rebuild has no probe.cmd (it is a clean PE, not the m*/wb2
    harness image), so the probe-based verifier (Invoke-QemuVerify.ps1 /
    Test-Stage.ps1) cannot run against it: there is no probe.txt to wait
    for. This script instead boots the ISO, drives the guest through the
    QEMU monitor, and captures screenshots as evidence for a human to
    review:

      shot-01..03  boot progress -> LogonUI (native login, no winpeshl)
      shot-04..05  desktop after pressing Enter at LogonUI (MICPE,
                   blank password, single user tile -> logs straight in)
      shot-06      Start menu after pressing the Windows key (StartAllBack /
                   Start11 must be rendering it)
      shot-07      desktop again after closing the Start menu

    Screenshots are evidence, not a pass/fail signal: the caller uploads
    them as artifacts and the reviewer confirms Explorer is up, the
    taskbar rendered, the desktop icons are present, the LogonUI login
    worked, and StartAllBack/Start11 are in effect. The script exits 0
    when the screenshots were captured; it exits 1 only when QEMU never
    came up or no screenshot was produced at all.

    Login assumption: a single MICPE user with a blank password,
    whose tile is focused by default at LogonUI, so a bare Enter logs in.
    (Round 42: the logon account is MICPE, RID 1000, created by the
    seed unattend UserAccounts step; the built-in Administrator stays
    disabled.) If the LogonUI layout ever needs a click instead, shot-04 will show
    the login screen still up and the reviewer retries interactively.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string] $IsoPath,

    [Parameter(Mandatory = $true)]
    [string] $OvmfPath,

    [Parameter(Mandatory = $true)]
    [string] $WorkDir,

    # Round 30: path to the built boot.wim, used only to pre-stage
    # ntoskrnl symbols before the KD session (Invoke-CleanSymbolPrestage
    # extracts ntoskrnl.exe from it and fetches its PDB into the local
    # symbol cache). Optional: empty means the pre-stage is skipped
    # with a warning and the session keeps the round 26 SRV* symbol
    # path. The workflow passes $env:BOOT_WIM_PATH (exported by the
    # Build step); local runs without it simply skip the pre-stage.
    [string] $BootWimPath = '',

    [string] $QemuPath = 'qemu-system-x86_64',

    [int] $MemoryMb = 4096,

    [int] $CpuCount = 4,

    [string] $MonitorPort = '4444',

    # Round 26: live kernel-debugger (KD) serial port. The guest's
    # COM1 (kernel debug, serial 115200, enabled on both BCDs since
    # round 16) is wired to a TCP server here so kd.exe can attach
    # live and catch the 0x5A bugcheck the moment it fires; the
    # monitor stays on $MonitorPort. The default 50001 is a high
    # port nothing else on the runner uses. The round 24 serial log
    # proved the kernel re-sends its initial breakpoint (26 identical
    # packets) with no debugger attached and then stops sending KD
    # packets entirely, so offline parsing of serial.log is dead --
    # the debugger must be attached from the start.
    # Round 33: back to TCP. Rounds 31-32 tried the named pipe
    # (round 31: full \\.\pipe\micpe-kd path, pipe never appeared,
    # kd.exe died exit -2147024894, QEMU gone ~100 s in; round 32:
    # bare pipe:micpe-kd, the pipe appeared and kd.exe connected at
    # the initial breakpoint -- but the transport dropped the same
    # way, 64->384 retries, and the CONTROL pass QEMU died again
    # ~92 s in, exit -1, all three QEMU logs 0 bytes). TCP is the
    # known-good QEMU state: rounds 28/29/30 ran three full passes
    # with QEMU alive throughout and the control pass reaching the
    # blue screen. The drop itself is transport-independent (same
    # shape on TCP and on the pipe), so the fallback restores QEMU
    # survival and isolates the drop as the one remaining variable.
    # The probe uses port 50099.
    # Round 34: the KD transport switches to kdnet (see
    # $KdTransport): the serial drop is identical on the pipe and
    # on TCP, so the fault is in the serial transport itself, not
    # in either wiring. With kdnet, $KdPort is the UDP port kd.exe
    # listens on (50002, inside the kd.exe recommended range
    # 50000-50039) and the guest's -serial is 'none'; the control
    # pass keeps the serial chardev on the default 50001.
    [string] $KdPort = '50001',

    # Round 34: KD transport. 'serial' (rounds 26-33: kd.exe over
    # the QEMU -serial TCP chardev) or 'kdnet' (kd.exe over the
    # network through the guest NIC, bypassing the serial backend
    # entirely). The BCD carries the matching settings
    # (Set-CleanBcdKernelDebug): serial dbgsettings for 'serial',
    # net dbgsettings for 'kdnet'. The control pass (-NoKdSession)
    # always runs with the serial chardev and no debugger, whatever
    # the transport -- its serial output is discarded, as before.
    [ValidateSet('serial', 'kdnet')]
    [string] $KdTransport = 'serial',

    # Round 34: kdnet session key. Must match the key
    # Set-CleanBcdKernelDebug writes into the BCD (fixed, not
    # generated: the build step and the verify step share no state,
    # and the session is runner-local). The key format is four
    # dot-separated groups of [a-z0-9] (Microsoft's kdnet key
    # format); 1.2.3.4 is the documented example shape.
    [string] $KdNetKey = '1.2.3.4',

    # Round 26: skip the live KD session (escape hatch for a re-run
    # if the debugger misbehaves in CI; the serial output is then
    # discarded and the disk/ELF paths are the only evidence).
    [switch] $NoKdSession,

    # Seconds to wait after QEMU start before the first screenshot, then
    # the gap between the boot screenshots. Boot to LogonUI on a hosted
    # runner is typically 60-180 s; the timeline below brackets it.
    [int] $BootWaitSec = 90,

    [int] $BootGapSec = 60,

    # Seconds to wait after pressing Enter at LogonUI before the desktop
    # screenshots, and after the Windows key before the Start menu shot.
    [int] $LoginWaitSec = 45,

    [int] $StartMenuWaitSec = 8,

    # Crash-dump capture (round 21): a second disk the blue screen writes
    # its DedicatedDumpFile to, so the host can read the 0x5A bugcheck
    # parameters after QEMU exits. The disk is an NTFS volume (the
    # dedicated file is auto-sized to RAM + 256 MB); it is attached as
    # ide index 0 (primary master, enumerated before the CD-ROM) so
    # WinPE gives it C:.
    [int] $DumpDiskSizeMb = 8192,

    [switch] $NoCrashDumpDisk,

    # Dot-source only (tests): define the helpers above without launching
    # QEMU. Same pattern as Invoke-QemuVerify.ps1 -ParseOnly. The three
    # mandatory paths must still be passed (bind-time), but nothing runs.
    [switch] $ParseOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..\build\lib\Common.ps1')

Assert-PathExists -Path $IsoPath -Label 'ISO'
Assert-PathExists -Path $OvmfPath -Label 'OVMF firmware'

if (-not (Test-Path -LiteralPath $WorkDir)) {
    New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
}
$shotDir = Join-Path $WorkDir 'screenshots'
if (-not (Test-Path -LiteralPath $shotDir)) {
    New-Item -ItemType Directory -Path $shotDir -Force | Out-Null
}

function Invoke-CleanMonitorCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Port,

        [Parameter(Mandatory = $true)]
        [string] $Command,

        [int] $ReadDelayMs = 800,

        [switch] $ReadResponse,

        # Round 23: wait for the next '(qemu)' prompt instead of
        # returning after the first 2 s read gap. Long monitor commands
        # (dump-guest-memory of 4 GB of RAM) print nothing until they
        # finish, so the default read would return after ~3 s while QEMU
        # is still writing the dump. When this is set, the banner prompt
        # is drained first, the command is sent, and the read loop keeps
        # going until the completion prompt arrives or the deadline
        # passes. The default (0) keeps the old fire-and-forget
        # behaviour for every existing caller.
        [int] $WaitForPromptSec = 0
    )

    $client = [System.Net.Sockets.TcpClient]::new()
    $response = ''
    try {
        $client.Connect('127.0.0.1', [int] $Port)
        $stream = $client.GetStream()
        $writer = [System.IO.StreamWriter]::new($stream)
        $writer.AutoFlush = $true
        if ($WaitForPromptSec -gt 0) {
            # Drain the banner: the monitor prints its greeting plus a
            # '(qemu)' prompt on connect. Wait for that first prompt so
            # the prompt we wait for after the command is the command's
            # own completion prompt, not the banner.
            $null = Read-CleanMonitorUntilPrompt -Stream $stream -TimeoutSec 15
            $writer.WriteLine($Command)
            $response = Read-CleanMonitorUntilPrompt -Stream $stream -TimeoutSec $WaitForPromptSec
        }
        else {
            $writer.WriteLine($Command)
            Start-Sleep -Milliseconds $ReadDelayMs
            if ($ReadResponse) {
                $stream.ReadTimeout = 2000
                $reader = [System.IO.StreamReader]::new($stream)
                $buffer = [char[]]::new(4096)
                try {
                    while ($true) {
                        $read = $reader.Read($buffer, 0, $buffer.Length)
                        if ($read -le 0) { break }
                        $response += [string]::new($buffer, 0, $read)
                    }
                }
                catch [System.IO.IOException] {
                    # Read timeout: the monitor has said all it will say.
                }
            }
            $writer.WriteLine('')
            Start-Sleep -Milliseconds 300
        }
    }
    finally {
        $client.Dispose()
    }
    return $response
}

function Read-CleanMonitorUntilPrompt {
    # Reads a QEMU human-monitor stream until the '(qemu)' prompt
    # appears or the deadline passes. Reads raw bytes (not a
    # StreamReader: a read timeout on a StreamReader can leave buffered
    # data behind, and a long command prints nothing for minutes, so
    # every read times out until the prompt finally arrives). Returns
    # the accumulated text (possibly empty when the monitor went away).
    # Pure stream helper; the caller owns the connection. Takes any
    # [System.IO.Stream] (a NetworkStream in production; a MemoryStream
    # in tests) -- only Read() and, when the stream supports it,
    # ReadTimeout are used.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.IO.Stream] $Stream,

        [int] $TimeoutSec = 60
    )

    $text = ''
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    if ($Stream.CanTimeout) {
        $Stream.ReadTimeout = 2000
    }
    $buf = [byte[]]::new(4096)
    while ((Get-Date) -lt $deadline) {
        try {
            $n = $Stream.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $text += [System.Text.Encoding]::ASCII.GetString($buf, 0, $n)
            # Match on the accumulated text: the prompt can straddle a
            # TCP segment boundary, so a per-chunk match would miss it.
            if ($text -match '\(qemu\)') { break }
        }
        catch [System.IO.IOException] {
            # Read timeout: nothing arrived yet, keep waiting until the
            # deadline. The monitor prints nothing while a long command
            # runs, so a timeout is the normal case here, not a failure.
        }
    }
    return $text
}

function Format-CleanMonitorStatus {
    # Round 29: turn the three monitor query responses (info status /
    # info registers / info cpus, asked before 'quit') into the
    # report lines for micpe-bugcheck.txt. Pure formatter, no TCP:
    # the caller queries the monitor and hands the raw text here.
    # An empty response means the monitor said nothing; a failed
    # query arrives as a 'query failed: ...' line from the caller.
    # The trailing '(qemu)' prompt and blank lines are dropped.
    # Round 30: 'info vcpus' is an unknown command on this QEMU
    # (both round 29 passes), so the third query is 'info cpus'.
    # Round 34: a fourth query, 'info pci' -- the kdnet busparams
    # (0.3.0) names the NIC's PCI slot, and this is the record that
    # proves the NIC was where the BCD says it is (or shows where
    # it actually is, if kdnet never connects).
    [CmdletBinding()]
    param(
        [string] $InfoStatus,

        [string] $InfoRegisters,

        [string] $InfoCpus,

        [string] $InfoPci
    )
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($pair in @(
        @{ Query = 'info status'; Response = $InfoStatus },
        @{ Query = 'info registers'; Response = $InfoRegisters },
        @{ Query = 'info cpus'; Response = $InfoCpus },
        @{ Query = 'info pci'; Response = $InfoPci }
    )) {
        $lines.Add(('monitor {0}:' -f $pair.Query))
        $text = $pair.Response
        if ($text -and $text.Trim()) {
            foreach ($rl in ($text -split "`r`n|`n")) {
                $trimmed = $rl.Trim()
                if ($trimmed -ne '' -and $trimmed -ne '(qemu)') {
                    $lines.Add(('  {0}' -f $rl.TrimEnd()))
                }
            }
        }
        else {
            $lines.Add('  (no response)')
        }
    }
    return ,$lines.ToArray()
}

function Invoke-CleanGuestMemoryDump {
    # Round 23: capture a guest-memory dump through the QEMU monitor
    # while the guest is still halted on the blue screen. This is the
    # alternative parameter source for when the guest never wrote a
    # dedicated dump file to the second disk (round 22: the retained
    # .vhd held only a freshly formatted empty NTFS volume).
    #
    # Why plain ELF, not `dump-guest-memory -w` (win-dmp): the -w form
    # needs a vmcoreinfo device on the QEMU side AND the FwCfg driver
    # in the guest, and it fails with "invalid vmcoreinfo note size"
    # when the guest driver is not running yet -- exactly the early
    # boot stage our 0x5A fires in. The plain ELF dump needs no guest
    # cooperation at all: QEMU just snapshots physical memory plus the
    # per-CPU register notes, and the host-side Rizin scan
    # (Invoke-CleanElfBugCheckScan) reads the bugcheck parameters out
    # of it afterwards. Runs only on the Windows runner (QEMU monitor
    # + guest RAM); the caller wraps it so a failure here never fails
    # the verify. Returns $true when the dump file exists, is non-empty
    # and its size stopped growing; $false otherwise. Never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Port,

        [Parameter(Mandatory = $true)]
        [string] $ElfPath,

        # Total time to wait for the monitor command and the file.
        # A 4 GB dump takes a minute or two to write on the runner.
        [int] $WaitSec = 600,

        # The file must hold the same size across this many seconds
        # before it counts as finished (the monitor prompt is the
        # primary signal; this is the belt-and-braces check in case the
        # prompt was missed or the connection dropped mid-dump).
        [int] $StableSec = 10
    )

    try {
        # The monitor parses backslashes as escapes, so the Windows
        # path goes through the same forward-slash conversion as the
        # screendump paths (a bare 'D:\a\...' dies on '\a').
        $monitorPath = ConvertTo-CleanMonitorPath -Path $ElfPath
        Write-Host "dumping guest memory to $ElfPath (monitor: dump-guest-memory)"
        $reply = Invoke-CleanMonitorCommand -Port $Port `
            -Command "dump-guest-memory `"$monitorPath`"" -WaitForPromptSec $WaitSec
        if ($reply) {
            $flat = ($reply -replace "`r`n|`n", ' | ').Trim()
            if ($flat.Length -gt 300) { $flat = $flat.Substring(0, 300) + '...' }
            Write-Host "  guest-memory dump monitor reply: $flat"
        }
        else {
            Write-Host '  guest-memory dump monitor reply was empty (the file poll below decides)'
        }
    }
    catch {
        Write-Host "!!! guest-memory dump monitor command failed: $($_.Exception.Message)"
        return $false
    }
    $deadline = (Get-Date).AddSeconds($WaitSec)
    $lastSize = -1
    $stableSince = $null
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $ElfPath) {
            $size = (Get-Item -LiteralPath $ElfPath).Length
            if ($size -gt 0 -and $size -eq $lastSize) {
                if ($null -eq $stableSince) { $stableSince = Get-Date }
                if (((Get-Date) - $stableSince).TotalSeconds -ge $StableSec) {
                    Write-Host ("guest-memory dump finished: {0:N0} bytes at {1}" -f $size, $ElfPath)
                    return $true
                }
            }
            else {
                $lastSize = $size
                $stableSince = $null
            }
        }
        Start-Sleep -Seconds 5
    }
    Write-Host "!!! guest-memory dump did not finish within ${WaitSec}s (last size ${lastSize})"
    return $false
}

function ConvertTo-CleanMonitorPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    # The QEMU monitor parses backslashes as escapes, so a Windows path
    # dies on '\a' ("unsupported escape code") and the screendump silently
    # produces no file. QEMU on Windows accepts forward slashes.
    return ($Path -replace '\\', '/')
}

function Save-CleanScreenshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Port,

        [Parameter(Mandatory = $true)]
        [string] $ScreenshotDir,

        [Parameter(Mandatory = $true)]
        [int] $ShotIndex,

        [string] $Label = ''
    )

    $ppm = Join-Path $ScreenshotDir ("shot-{0:d2}.ppm" -f $ShotIndex)
    try {
        $null = Invoke-CleanMonitorCommand -Port $Port -Command "screendump `"$(ConvertTo-CleanMonitorPath -Path $ppm)`""
        if (Test-Path -LiteralPath $ppm) {
            $bytes = (Get-Item -LiteralPath $ppm).Length
            Write-Host ("    screenshot {0} ({1}): {2:N0} bytes" -f (Split-Path -Leaf $ppm), $Label, $bytes)
            return $true
        }
        Write-Host "!!! screendump produced no PPM file: $ppm ($Label)"
        return $false
    }
    catch {
        Write-Host "!!! screenshot failed ($Label): $($_.Exception.Message)"
        return $false
    }
}

function Test-CleanScreenshot {
    <#
    .SYNOPSIS
        Classify a QEMU screenshot (PPM) by its dominant screen content.

    .DESCRIPTION
        Round 10 lesson: the verifier counted screenshots (7 of 7 captured)
        and passed, while the guest had died on the Windows Recovery screen
        (cdrom.sys 0xc0000428) -- the boot shots were TianoCore black and
        the desktop shots were all Recovery blue. Counting shots is not a
        pass/fail signal; the screen content is.

        Pure PowerShell / .NET (no OCR, no PIL, no ImageMagick): the
        Windows CI runner has none of those guaranteed, and the PNG
        encoder already proved this approach works there. Reads the PPM
        raster, samples a grid of pixels, and classifies:

          Recovery  >= 50% of sampled pixels are bright blue, AND the
                    blue pixels are FLAT (uniformity >= 0.90: the
                    fraction of blue pixels within +-8 per channel of
                    the blue mean): the Windows Recovery screen,
                    (32,103,178), fills 99% of the frame in round 10
                    with one color. A dark LogonUI background does
                    not trip this: its blue is dark (B < 100) and
                    desaturated. Round 42 rerun 8 lesson: the Windows
                    11 welcome screen is ALSO blue-dominant (Bloom
                    wallpaper, blue 57%) but TEXTURED (uniformity
                    0.20), and the desktop is blue 89% with
                    uniformity 0.00 -- the old blue-fraction-only
                    rule called the welcome screen Recovery and threw
                    60 s before the desktop would have loaded. A flat
                    blue is a failure screen; a textured blue is a
                    wallpaper (welcome screen or desktop) and must
                    not fail the run. Real Recovery/BSOD frames
                    measure uniformity 0.985-1.000 (text included),
                    so the 0.90 threshold has margin on both sides.
          BlueScreen >= 50% of sampled pixels are bright blue, AND
                    the blue pixels are flat (same uniformity rule):
                    a bugcheck blue screen. The classic BSOD blue is
                    (0,120,215); round 14 rendered it as (0,61,146)
                    in QEMU, mean red ~1. Both have red 0, while the
                    Recovery blue has red 32, so the midpoint 16
                    separates them. Round 14 lesson: the old code lumped
                    both blues into 'Recovery' and the caller blamed
                    0xc0000428 for a BSOD that was really
                    IO1 INITIALIZATION FAILED.
          Boot      >= 80% of sampled pixels are near-black (all channels
                    < 16): the TianoCore firmware screen. Round-10 shot-01
                    is 98% black.
          Other     anything else (LogonUI, desktop, Start menu).

        Returns a [pscustomobject] with Classification, BlueFraction,
        BlackFraction, BlueMeanR/G/B, BlueUniform (fraction of blue
        pixels within +-8 per channel of the blue mean; 1.0 for a flat
        failure blue, ~0.2 for the welcome screen, 0.0 for the
        desktop), Sampled and Path. Throws on an unreadable or
        malformed PPM; the caller treats that as unknown,
        not a failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $len = $bytes.Length

    # Parse the P6 header tokens (magic, width, height, maxval), tolerating
    # '#' comments. After the maxval token there is exactly one whitespace
    # byte, then the raster begins.
    $pos = 0
    $tokens = [System.Collections.Generic.List[string]]::new()
    while ($tokens.Count -lt 4 -and $pos -lt $len) {
        while ($pos -lt $len -and ($bytes[$pos] -eq 32 -or $bytes[$pos] -eq 9 -or $bytes[$pos] -eq 10 -or $bytes[$pos] -eq 13)) { $pos++ }
        if ($pos -ge $len) { break }
        if ($bytes[$pos] -eq 35) {
            while ($pos -lt $len -and $bytes[$pos] -ne 10) { $pos++ }
            continue
        }
        $start = $pos
        while ($pos -lt $len -and $bytes[$pos] -ne 32 -and $bytes[$pos] -ne 9 -and $bytes[$pos] -ne 10 -and $bytes[$pos] -ne 13 -and $bytes[$pos] -ne 35) { $pos++ }
        $tokens.Add([System.Text.Encoding]::ASCII.GetString($bytes, $start, $pos - $start))
    }
    if ($tokens.Count -ne 4 -or $tokens[0] -ne 'P6') {
        throw "not a P6 PPM file: '$Path'"
    }
    $width = [int]$tokens[1]
    $height = [int]$tokens[2]
    $maxval = [int]$tokens[3]
    if ($width -le 0 -or $height -le 0 -or $maxval -ne 255) {
        throw "unsupported PPM header in '$Path' ($width x $height, maxval $maxval)"
    }
    if ($pos -lt $len -and ($bytes[$pos] -eq 32 -or $bytes[$pos] -eq 9 -or $bytes[$pos] -eq 10 -or $bytes[$pos] -eq 13)) { $pos++ }
    $rasterStart = $pos
    if (($len - $rasterStart) -lt ($width * $height * 3)) {
        throw "truncated PPM raster in '$Path' (expected $($width * $height * 3) bytes, found $($len - $rasterStart))"
    }

    $stepX = [Math]::Max(1, [int]($width / 40))
    $stepY = [Math]::Max(1, [int]($height / 40))
    $sampled = 0
    $blue = 0
    $black = 0
    $blueSumR = 0
    $blueSumG = 0
    $blueSumB = 0
    # Keep the blue pixels for the uniformity pass below: a flat
    # failure blue has (nearly) identical blue pixels, a wallpaper
    # blue does not. At most 40x40 samples, so the list is tiny.
    $bluePixels = [System.Collections.Generic.List[int[]]]::new()
    for ($y = 0; $y -lt $height; $y += $stepY) {
        for ($x = 0; $x -lt $width; $x += $stepX) {
            $off = $rasterStart + ($y * $width + $x) * 3
            $r = $bytes[$off]
            $g = $bytes[$off + 1]
            $b = $bytes[$off + 2]
            $sampled++
            if ($b -ge 100 -and $b -gt ($r + 40) -and $g -gt ($r + 20)) {
                $blue++
                $blueSumR += $r
                $blueSumG += $g
                $blueSumB += $b
                $bluePixels.Add(@($r, $g, $b))
            }
            if ($r -lt 16 -and $g -lt 16 -and $b -lt 16) { $black++ }
        }
    }
    $blueFraction = if ($sampled -gt 0) { $blue / $sampled } else { 0 }
    $blackFraction = if ($sampled -gt 0) { $black / $sampled } else { 0 }
    $blueMeanR = if ($blue -gt 0) { $blueSumR / $blue } else { 0 }
    $blueMeanG = if ($blue -gt 0) { $blueSumG / $blue } else { 0 }
    $blueMeanB = if ($blue -gt 0) { $blueSumB / $blue } else { 0 }
    # Uniformity of the blue pixels: the fraction within +-8 per
    # channel of the blue mean. A real Recovery screen or BSOD is one
    # flat color (0.985-1.000, text included); the welcome screen's
    # Bloom wallpaper is 0.20 and the desktop's is 0.00. Only a flat
    # blue may be called a failure screen.
    $blueUniform = 0
    if ($blue -gt 0) {
        $within = 0
        foreach ($px in $bluePixels) {
            if ([Math]::Abs($px[0] - $blueMeanR) -le 8 -and [Math]::Abs($px[1] - $blueMeanG) -le 8 -and [Math]::Abs($px[2] - $blueMeanB) -le 8) { $within++ }
        }
        $blueUniform = $within / $blue
    }
    $classification = 'Other'
    if ($blueFraction -ge 0.5 -and $blueUniform -ge 0.9) {
        # Recovery blue (32,103,178) has red 32; both BSOD blues --
        # classic (0,120,215) and round-14 QEMU (0,61,146) -- have red 0.
        # The midpoint 16 separates them; white text / QR pixels are not
        # blue-matched, so they do not move the mean.
        if ($blueMeanR -le 16) { $classification = 'BlueScreen' }
        else { $classification = 'Recovery' }
    }
    elseif ($blackFraction -ge 0.8) { $classification = 'Boot' }

    return [pscustomobject]@{
        Path          = $Path
        Classification = $classification
        BlueFraction  = $blueFraction
        BlackFraction = $blackFraction
        BlueMeanR     = $blueMeanR
        BlueMeanG     = $blueMeanG
        BlueMeanB     = $blueMeanB
        BlueUniform   = $blueUniform
        Sampled       = $sampled
    }
}

function Send-CleanKey {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Port,

        [Parameter(Mandatory = $true)]
        [string] $Key,

        [string] $Label = ''
    )

    try {
        $response = Invoke-CleanMonitorCommand -Port $Port -Command "sendkey $Key" -ReadResponse
        $flat = if ($response) {
            $r = $response -replace "`e\[[0-9;?]*[A-Za-z]", ''
            $r = $r -replace "`e\][^\x07]*`a", ''
            ($r -replace '\s+', ' ').Trim()
        }
        else { '' }
        if ($flat -match 'error|unknown|invalid') {
            Write-Host "!!! sendkey $Key rejected by monitor: $flat"
            return $false
        }
        Write-Host ("    sendkey {0} sent ({1})" -f $Key, $Label)
        return $true
    }
    catch {
        Write-Host "!!! sendkey $Key failed ($Label): $($_.Exception.Message)"
        return $false
    }
}

function Find-CleanOvmfVars {
    # Resolve the OVMF variable-store template that pairs with $CodePath.
    #
    # Run 45416116043 lesson: the old code took the first *vars*.fd file
    # in the directory sorted by name. QEMU ships firmware for every
    # architecture in the same share/ directory, and the aarch64 vars
    # template (edk2-aarch64-vars.fd, 64 MB) sorts before the x86_64 one,
    # so the verifier handed QEMU a 64 MB vars file next to the 3.5 MB
    # code file -- and QEMU refused to start: "combined size of system
    # firmware exceeds 8388608 bytes" (the x86 firmware flash is capped
    # at 8 MiB, see FLASH_SIZE_LIMIT in hw/i386/pc_sysfw.c).
    #
    # The correct pairing is QEMU's own firmware descriptor
    # share/firmware/60-edk2-x86_64.json: edk2-x86_64-code.fd pairs with
    # edk2-i386-vars.fd (540,672 bytes; code + vars = 4 MiB exactly).
    # Same logic as Find-OvmfVars in Invoke-QemuVerify.ps1.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $CodePath
    )

    $dir = Split-Path -Parent $CodePath
    $varsPath = $null
    foreach ($name in @('edk2-i386-vars.fd', 'OVMF_VARS.fd')) {
        $candidate = Join-Path $dir $name
        if (Test-Path -LiteralPath $candidate) {
            $varsPath = $candidate
            break
        }
    }
    if (-not $varsPath) {
        # Last resort: any *vars*.fd in the directory. @() forces an
        # array: a single match comes back as a scalar FileInfo, which
        # has no .Count under Set-StrictMode.
        $candidates = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '(?i)vars' -and $_.Name -match '\.fd$' } |
            Sort-Object Name)
        if ($candidates.Count -eq 0) {
            throw [System.InvalidOperationException]::new(
                "no OVMF vars template found next to $CodePath (looked for edk2-i386-vars.fd, OVMF_VARS.fd, then *vars*.fd)")
        }
        $varsPath = $candidates[0].FullName
    }

    # Guard: QEMU caps the combined x86 firmware at 8 MiB. Fail here with
    # both file sizes named, instead of QEMU's bare "combined size of
    # system firmware exceeds 8388608 bytes" ten seconds into the run.
    $codeSize = (Get-Item -LiteralPath $CodePath).Length
    $varsSize = (Get-Item -LiteralPath $varsPath).Length
    $limit = 8 * 1024 * 1024
    Write-Host ("    OVMF vars: {0} ({1:N0} bytes); code {2:N0} bytes; combined {3:N0} bytes (limit {4:N0})" -f (Split-Path -Leaf $varsPath), $varsSize, $codeSize, ($codeSize + $varsSize), $limit)
    if (($codeSize + $varsSize) -gt $limit) {
        # Build the message first: inside ::new(...) the commas would be
        # read as argument separators, so the -f list must not sit bare
        # in the constructor call.
        $detail = ("OVMF code + vars exceed the 8 MiB firmware limit: code {0} ({1:N0} bytes) + vars {2} ({3:N0} bytes) = {4:N0} bytes; " +
            "expected edk2-x86_64-code.fd paired with edk2-i386-vars.fd (4 MiB combined)") -f $CodePath, $codeSize, $varsPath, $varsSize, ($codeSize + $varsSize)
        throw [System.InvalidOperationException]::new($detail)
    }
    return $varsPath
}

function Find-CleanFreeDriveLetter {
    # First free drive letter from the candidate list, for attaching the
    # crash-dump disk on the runner. Pure (the used letters are passed
    # in) so it is unit-testable without a Windows host.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [string[]] $UsedLetters
    )

    $usedUpper = @($UsedLetters | ForEach-Object { $_.ToUpperInvariant() })
    foreach ($letter in @('Z', 'Y', 'X', 'W', 'V', 'U', 'T')) {
        if ($usedUpper -notcontains $letter) { return $letter }
    }
    return $null
}

function New-CleanDiskpartScript {
    # diskpart script that creates a VHDX, attaches it, partitions it and
    # quick-formats it NTFS. Pure text builder (diskpart itself only runs
    # on the Windows runner), so it is unit-testable.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $VhdxPath,

        [int] $SizeMb = 8192,

        [Parameter(Mandatory = $true)]
        [string] $Letter
    )

    return @(
        "create vdisk file=`"$VhdxPath`" maximum=$SizeMb type=expandable"
        "select vdisk file=`"$VhdxPath`""
        'attach vdisk'
        'create partition primary'
        'format fs=ntfs quick'
        "assign letter=$Letter"
    ) -join "`n"
}

function New-CleanDiskpartAttachScript {
    # diskpart script that attaches an existing VHD/VHDX and assigns a
    # drive letter to its volume. Round 22 lesson: `assign` works on
    # the VOLUME with focus, not on the disk -- after `attach vdisk`
    # the disk is selected but no volume is, so a bare `assign` fails
    # with "There is no volume selected" and the drive letter never
    # appears (round 21: "crash-dump disk attached but drive Z: never
    # appeared"). `select partition 1` focuses the volume first. The
    # disk was created with exactly one primary partition, so
    # partition 1 is the volume. Pure text builder (diskpart itself
    # only runs on the Windows runner), so it is unit-testable.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $DiskPath,

        [Parameter(Mandatory = $true)]
        [string] $Letter
    )

    return @(
        "select vdisk file=`"$DiskPath`""
        'attach vdisk'
        'select partition 1'
        "assign letter=$Letter"
    ) -join "`n"
}

function Get-CleanQemuImgPath {
    # qemu-img sits next to qemu-system-x86_64. The parent is parsed by
    # hand: Split-Path/Join-Path are platform-specific (on the Linux test
    # host Split-Path rewrites a Windows path to forward slashes and
    # Join-Path throws DriveNotFoundException on 'C:'), while this only
    # ever runs on the Windows runner. The separator found is kept.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $QemuPath
    )

    $bs = $QemuPath.LastIndexOf('\')
    $fs = $QemuPath.LastIndexOf('/')
    $idx = [Math]::Max($bs, $fs)
    if ($idx -ge 0) { return ($QemuPath.Substring(0, $idx) + $QemuPath[$idx] + 'qemu-img.exe') }
    return 'qemu-img'
}

function New-CleanCrashDumpDisk {
    # Round 21: build the second disk the blue screen writes its
    # DedicatedDumpFile to. VHDX via diskpart (partition + NTFS quick
    # format, same pattern as the workflow's "Prepare data disks" step),
    # detached, then converted to qcow2 for QEMU. Returns the qcow2 path.
    # Runs only on the Windows runner (diskpart + qemu-img); the caller
    # wraps it so a failure here never fails the verify -- the dump disk
    # is diagnostic, the screenshots are the evidence.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [int] $SizeMb = 8192,

        [Parameter(Mandatory = $true)]
        [string] $QemuImgPath,

        [string] $DiskName = 'micpe-dumpdisk'
    )

    $vhdx = Join-Path $WorkDir "$DiskName.vhdx"
    $qcow2 = Join-Path $WorkDir "$DiskName.qcow2"
    $used = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    $letter = Find-CleanFreeDriveLetter -UsedLetters $used
    if (-not $letter) { throw 'no free drive letter for the crash-dump disk (tried Z Y X W V U T)' }
    $diskpartScript = New-CleanDiskpartScript -VhdxPath $vhdx -SizeMb $SizeMb -Letter $letter
    $diskpartScript | diskpart | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "diskpart failed while creating the crash-dump disk $vhdx" }
    try {
        @("select vdisk file=`"$vhdx`"", 'detach vdisk') -join "`n" | diskpart | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "diskpart failed while detaching the crash-dump disk $vhdx" }
    }
    catch {
        @("select vdisk file=`"$vhdx`"", 'detach vdisk') -join "`n" | diskpart | Out-Null
        throw
    }
    & $QemuImgPath convert -f vhdx -O qcow2 $vhdx $qcow2
    if ($LASTEXITCODE -ne 0) { throw "qemu-img convert failed for the crash-dump disk ($vhdx -> $qcow2)" }
    Remove-Item -LiteralPath $vhdx -Force
    return $qcow2
}

function ConvertFrom-CleanRizinBugCheck {
    # Parses `rizin -d dmp://... -c "i~bugcheck"` output, which looks like:
    #   bugcheck=0x0000005a (CRITICAL_SERVICE_FAILED)
    #   bugcheck.arg1=0x0000000000000001
    #   bugcheck.arg2=0xffff...
    #   bugcheck.arg3=0xffff...
    #   bugcheck.arg4=0xffffffffc0000428
    # Pure parser, unit-testable. Returns $null when no bugcheck line is
    # present (not a dump, or Rizin could not read it).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string] $Output
    )

    $code = $null
    $a1 = $null
    $a2 = $null
    $a3 = $null
    $a4 = $null
    foreach ($line in ($Output -split "`r`n|`n")) {
        if ($line -match 'bugcheck=0x([0-9a-fA-F]+)') { $code = $Matches[1].ToLowerInvariant() }
        elseif ($line -match 'bugcheck\.arg1=0x([0-9a-fA-F]+)') { $a1 = $Matches[1].ToLowerInvariant() }
        elseif ($line -match 'bugcheck\.arg2=0x([0-9a-fA-F]+)') { $a2 = $Matches[1].ToLowerInvariant() }
        elseif ($line -match 'bugcheck\.arg3=0x([0-9a-fA-F]+)') { $a3 = $Matches[1].ToLowerInvariant() }
        elseif ($line -match 'bugcheck\.arg4=0x([0-9a-fA-F]+)') { $a4 = $Matches[1].ToLowerInvariant() }
    }
    if ($null -eq $code) { return $null }
    return [pscustomobject]@{
        BugCheckCode = "0x$code"
        Arg1 = if ($null -ne $a1) { "0x$a1" } else { $null }
        Arg2 = if ($null -ne $a2) { "0x$a2" } else { $null }
        Arg3 = if ($null -ne $a3) { "0x$a3" } else { $null }
        Arg4 = if ($null -ne $a4) { "0x$a4" } else { $null }
    }
}

function Get-CleanRizinPath {
    # Downloads the Rizin static Windows build (self-contained, no
    # installer) into the work dir and returns rizin.exe. Cached: a
    # second call in the same run reuses the extracted copy. Only called
    # when a dump file was actually found, so a clean boot pays nothing.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [string] $Version = 'v0.9.1'
    )

    $toolsDir = Join-Path $WorkDir 'tools'
    $rizinDir = Join-Path $toolsDir "rizin-$Version"
    $found = @(Get-ChildItem -LiteralPath $rizinDir -Recurse -Filter 'rizin.exe' -ErrorAction SilentlyContinue)
    if ($found.Count -gt 0) { return $found[0].FullName }
    $zip = Join-Path $toolsDir "rizin-windows-static-$Version.zip"
    if (-not (Test-Path -LiteralPath $zip)) {
        New-Item -ItemType Directory -Path $toolsDir -Force | Out-Null
        $url = "https://github.com/rizinorg/rizin/releases/download/$Version/rizin-windows-static-$Version.zip"
        Write-Host "downloading Rizin $Version (static Windows build): $url"
        Invoke-WebRequest -Uri $url -OutFile $zip
    }
    if (-not (Test-Path -LiteralPath $zip) -or (Get-Item -LiteralPath $zip).Length -eq 0) {
        throw "Rizin download failed: $zip is missing or empty"
    }
    New-Item -ItemType Directory -Path $rizinDir -Force | Out-Null
    Expand-Archive -LiteralPath $zip -DestinationPath $rizinDir -Force
    $found = @(Get-ChildItem -LiteralPath $rizinDir -Recurse -Filter 'rizin.exe' -ErrorAction SilentlyContinue)
    if ($found.Count -eq 0) { throw "Rizin extracted but rizin.exe not found under $rizinDir" }
    return $found[0].FullName
}

function Invoke-CleanProcessToFile {
    # Runs a process with an EXACT argv and a timeout, writing its
    # stdout/stderr to files. This exists because Start-Process
    # -ArgumentList splits arguments on spaces on Linux: a Rizin -c
    # command such as '/x 4b444247' arrived as two arguments ('/x' and
    # '4b444247'), so Rizin failed with "Wrong number of arguments
    # passed to /x" and the whole ELF scan returned zero hits (found
    # by the round 23 end-to-end test against a synthetic ELF core).
    # ProcessStartInfo.ArgumentList passes each entry as one argv
    # element on Windows and Linux, with no shell involved. The async
    # readers drain both pipes while the process runs, so a large
    # output cannot deadlock on a full pipe buffer. Returns
    # @{ ExitCode }. Throws only on timeout; the caller decides what
    # a non-zero exit means.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $FilePath,

        [Parameter(Mandatory = $true)]
        [string[]] $ArgumentList,

        [Parameter(Mandatory = $true)]
        [string] $OutFile,

        [Parameter(Mandatory = $true)]
        [string] $ErrFile,

        [int] $TimeoutSec = 300
    )

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    foreach ($a in $ArgumentList) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    $null = $proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
        try { $proc.Kill() } catch {}
        throw "process timed out after $TimeoutSec s ($FilePath $($ArgumentList -join ' '))"
    }
    # The process has exited, so the pipes close with it; wait briefly
    # for the async readers to drain before reading the results.
    $null = $outTask.Wait(10000)
    $null = $errTask.Wait(10000)
    $out = if ($outTask.IsCompleted) { $outTask.Result } else { '' }
    $err = if ($errTask.IsCompleted) { $errTask.Result } else { '' }
    [System.IO.File]::WriteAllText($OutFile, $out)
    [System.IO.File]::WriteAllText($ErrFile, $err)
    return [pscustomobject]@{ ExitCode = $proc.ExitCode }
}

function Invoke-CleanRizin {
    # Runs Rizin non-interactively against a crash dump and returns its
    # stdout. Output goes to files (not pipes) so a long listing cannot
    # deadlock on a full pipe buffer; the process is killed at the
    # timeout instead of hanging the step.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $RizinPath,

        [Parameter(Mandatory = $true)]
        [string] $DumpFile,

        [Parameter(Mandatory = $true)]
        [string] $Commands,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [int] $TimeoutSec = 300
    )

    $uri = 'dmp://' + ($DumpFile -replace '\\', '/')
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $outFile = Join-Path $WorkDir "rizin-out-$tag.txt"
    $errFile = Join-Path $WorkDir "rizin-err-$tag.txt"
    $run = Invoke-CleanProcessToFile -FilePath $RizinPath `
        -ArgumentList @('-d', $uri, '-q', '-c', $Commands) `
        -OutFile $outFile -ErrFile $errFile -TimeoutSec $TimeoutSec
    $out = ''
    if (Test-Path -LiteralPath $outFile) { $out = Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue }
    if ($run.ExitCode -ne 0) {
        $err = ''
        if (Test-Path -LiteralPath $errFile) { $err = Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue }
        Write-Host "!!! Rizin exited $($run.ExitCode) ($Commands): $err"
    }
    Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
    return ($out -as [string])
}

function Invoke-CleanRizinFile {
    # Round 23: runs Rizin non-interactively against a plain file
    # (the QEMU ELF guest-memory dump), not a dmp:// crash dump.
    # Same shape as Invoke-CleanRizin (output to files, killed at the
    # timeout) so a huge search result cannot deadlock on a full pipe
    # buffer. Returns Rizin's stdout as a string (possibly empty).
    # Never throws for a Rizin failure: a non-zero exit is logged and
    # the (possibly partial) output is returned; the caller decides
    # what the output means.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $RizinPath,

        [Parameter(Mandatory = $true)]
        [string] $FilePath,

        [Parameter(Mandatory = $true)]
        [string] $Commands,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [int] $TimeoutSec = 600
    )

    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $outFile = Join-Path $WorkDir "rizin-file-out-$tag.txt"
    $errFile = Join-Path $WorkDir "rizin-file-err-$tag.txt"
    $run = Invoke-CleanProcessToFile -FilePath $RizinPath `
        -ArgumentList @('-q', '-c', $Commands, $FilePath) `
        -OutFile $outFile -ErrFile $errFile -TimeoutSec $TimeoutSec
    $out = ''
    if (Test-Path -LiteralPath $outFile) { $out = Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue }
    if ($run.ExitCode -ne 0) {
        $err = ''
        if (Test-Path -LiteralPath $errFile) { $err = Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue }
        Write-Host "!!! Rizin exited $($run.ExitCode) ($Commands): $err"
    }
    Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
    return ($out -as [string])
}

function ConvertFrom-CleanRizinSearchHits {
    # Parses Rizin `/x <hex>` search output into the hit addresses.
    # Real output (Rizin 0.9.1, verified against a synthetic ELF core):
    #   0x00102010 4 hit.bytes.0
    #   0x00108010 4 hit.bytes.1
    # The line is prefixed by an ANSI erase-line escape when the search
    # runs under -q, so the match is anchored on the address, not on
    # the line start. Pure parser, unit-testable. Returns @() when
    # nothing hit (an empty search prints nothing).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string] $Output
    )

    $hits = @()
    $clean = ($Output -replace "`e\[[0-9;]*[A-Za-z]", '')
    foreach ($line in ($clean -split "`r`n|`n")) {
        $m = [regex]::Match($line, '0x([0-9a-fA-F]+)\s+\d+\s+hit\.')
        if ($m.Success) { $hits += [Convert]::ToUInt64($m.Groups[1].Value, 16) }
    }
    return $hits
}

function ConvertFrom-CleanRizinValues {
    # Parses Rizin `pv8` / `pv4` output into the values, one per line:
    #   0x000000000000005a
    #   0xffffba8f4e9f8c50
    # Pure parser, unit-testable. Lines that are not a bare hex value
    # (warnings, blank lines) are skipped, so the caller can pass a
    # whole multi-command output through and get the values in order.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string] $Output
    )

    $values = @()
    $clean = ($Output -replace "`e\[[0-9;]*[A-Za-z]", '')
    foreach ($line in ($clean -split "`r`n|`n")) {
        $t = $line.Trim()
        if ($t -match '^0x([0-9a-fA-F]+)$') { $values += [Convert]::ToUInt64($Matches[1], 16) }
    }
    return $values
}

function Test-CleanBugCheckCandidate {
    # Validates one 5-qword candidate read out of guest memory at a
    # /x hit: { BugCheckCode, Arg1, Arg2, Arg3, Arg4 }. The search
    # already fixed the code (and Arg1 for the strict search); this
    # checks the parts the search could not constrain:
    #   Arg2/Arg3 must be canonical kernel addresses (the high half,
    #   0xFFFF800000000000 and up -- user-mode and low addresses are
    #   not UNICODE_STRING pointers in the kernel);
    #   Arg4 must look like an NTSTATUS: the low 32 bits start with
    #   0xC (0xC0000428, 0xC0E90002, ... -- the 64-bit examples are
    #   sign-extended, so the low half is what matters) or it is a
    #   small value. Returns a result object @{ Valid; Reason }.
    # Pure function, unit-testable.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [UInt64] $Code,

        [Parameter(Mandatory = $true)]
        [UInt64] $Arg1,

        [Parameter(Mandatory = $true)]
        [UInt64] $Arg2,

        [Parameter(Mandatory = $true)]
        [UInt64] $Arg3,

        [Parameter(Mandatory = $true)]
        [UInt64] $Arg4
    )

    # NOTE: do NOT write [UInt64]0xFFFF800000000000 -- PowerShell
    # parses that literal as a NEGATIVE Int64 and the cast to UInt64
    # throws OverflowException. Parse the hex text instead.
    $kernelFloor = [Convert]::ToUInt64('ffff800000000000', 16)
    if ($Code -ne 0x5A) { return [pscustomobject]@{ Valid = $false; Reason = 'code is not 0x5A' } }
    if ($Arg1 -gt 0x10000) { return [pscustomobject]@{ Valid = $false; Reason = 'Arg1 is not a small value' } }
    if ($Arg2 -lt $kernelFloor) { return [pscustomobject]@{ Valid = $false; Reason = 'Arg2 is not a canonical kernel address' } }
    if ($Arg3 -lt $kernelFloor) { return [pscustomobject]@{ Valid = $false; Reason = 'Arg3 is not a canonical kernel address' } }
    $low32 = ($Arg4 -band [Convert]::ToUInt64('ffffffff', 16))
    $isNtStatus = ((($low32 -band [Convert]::ToUInt64('f0000000', 16)) -eq [Convert]::ToUInt64('c0000000', 16)) -or ($low32 -lt 0x10000))
    if (-not $isNtStatus) { return [pscustomobject]@{ Valid = $false; Reason = 'Arg4 does not look like an NTSTATUS' } }
    return [pscustomobject]@{ Valid = $true; Reason = 'candidate accepted' }
}

function Test-CleanKdbgCandidate {
    # Validates one KDBG hit: the Size field (at block+0x14, read via
    # pv4 at hit+0x4) must be a plausible _KDDEBUGGER_DATA64 size, and
    # KernBase (at block+0x38, read via pv8 at hit+0x28) must be a
    # canonical kernel address. The hit itself is the OwnerTag 'KDBG'
    # at block+0x10, so the block starts at hit-0x10. Returns
    # @{ Valid; Reason }. Pure function, unit-testable.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [UInt64] $Size,

        [Parameter(Mandatory = $true)]
        [UInt64] $KernBase
    )

    # NOTE: do NOT write [UInt64]0xFFFF800000000000 -- PowerShell
    # parses that literal as a NEGATIVE Int64 and the cast to UInt64
    # throws OverflowException. Parse the hex text instead.
    $kernelFloor = [Convert]::ToUInt64('ffff800000000000', 16)
    if ($Size -lt 0x100 -or $Size -gt 0x1000) { return [pscustomobject]@{ Valid = $false; Reason = 'Size is not a plausible KDBG size' } }
    if ($KernBase -lt $kernelFloor) { return [pscustomobject]@{ Valid = $false; Reason = 'KernBase is not a canonical kernel address' } }
    return [pscustomobject]@{ Valid = $true; Reason = 'KDBG accepted' }
}

function Test-CleanElfCore {
    # Validates an ELF64 core dump header + program headers by parsing
    # them directly (no Rizin): magic, 64-bit class, little-endian,
    # ET_CORE type, and the PT_LOAD segments (count + total mapped
    # bytes). Round 23's scan ran Rizin without checking whether the
    # 4.3 GB ELF was even well-formed; a truncated or unmapped dump
    # would silently yield 0 hits. Only the header + program-header
    # table are read (a few KB), never the whole file, so this is cheap
    # even on a 4 GB dump. Returns @{ Valid; Segments; MappedBytes;
    # Reason }. Never throws: a read failure is itself a finding.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $ElfPath
    )

    $result = [pscustomobject]@{ Valid = $false; Segments = 0; MappedBytes = [UInt64]0; Reason = '' }
    try {
        $item = Get-Item -LiteralPath $ElfPath -ErrorAction Stop
        if ($item.Length -lt 64) { $result.Reason = 'file is smaller than an ELF64 header (64 bytes)'; return $result }
        $fs = [System.IO.FileStream]::new($ElfPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        try {
            $hdr = [byte[]]::new(64)
            if ($fs.Read($hdr, 0, 64) -lt 64) { $result.Reason = 'could not read the ELF64 header'; return $result }
            if ($hdr[0] -ne 0x7F -or $hdr[1] -ne 0x45 -or $hdr[2] -ne 0x4C -or $hdr[3] -ne 0x46) { $result.Reason = 'not an ELF file (bad magic)'; return $result }
            if ($hdr[4] -ne 2) { $result.Reason = 'not a 64-bit ELF (EI_CLASS is not 2)'; return $result }
            if ($hdr[5] -ne 1) { $result.Reason = 'not little-endian (EI_DATA is not 1)'; return $result }
            $eType = [BitConverter]::ToUInt16($hdr, 16)
            if ($eType -ne 4) { $result.Reason = ('e_type is {0}, not ET_CORE (4)' -f $eType); return $result }
            $ePhoff = [BitConverter]::ToUInt64($hdr, 32)
            $ePhentsize = [BitConverter]::ToUInt16($hdr, 54)
            $ePhnum = [BitConverter]::ToUInt16($hdr, 56)
            if ($ePhentsize -ne 56) { $result.Reason = ('unexpected program-header size {0} (expected 56)' -f $ePhentsize); return $result }
            if ($ePhnum -eq 0) { $result.Reason = 'no program headers'; return $result }
            if ($ePhnum -eq 0xFFFF) { $result.Reason = 'extended program-header numbering (PN_XNUM) not supported'; return $result }
            $phdrSize = $ePhnum * 56
            if ($item.Length -lt ($ePhoff + $phdrSize)) { $result.Reason = 'program-header table is truncated'; return $result }
            $null = $fs.Seek([Int64]$ePhoff, [System.IO.SeekOrigin]::Begin)
            $phdrs = [byte[]]::new($phdrSize)
            if ($fs.Read($phdrs, 0, $phdrSize) -lt $phdrSize) { $result.Reason = 'could not read the program-header table'; return $result }
            $segments = 0
            $mapped = [UInt64]0
            for ($i = 0; $i -lt $ePhnum; $i++) {
                $off = $i * 56
                if ([BitConverter]::ToUInt32($phdrs, $off) -eq 1) {
                    $segments++
                    $mapped += [BitConverter]::ToUInt64($phdrs, $off + 32)
                }
            }
            if ($segments -eq 0) { $result.Reason = 'no PT_LOAD segments'; return $result }
            $result.Valid = $true
            $result.Segments = $segments
            $result.MappedBytes = $mapped
            $result.Reason = 'ELF core OK'
            return $result
        }
        finally {
            $fs.Dispose()
        }
    }
    catch {
        $result.Reason = $_.Exception.Message
        return $result
    }
}

function Invoke-CleanElfBugCheckScan {
    # Round 23: reads the 0x5A bugcheck parameters out of a QEMU ELF
    # guest-memory dump with Rizin, without needing the guest to have
    # written a dump file at all. Two searches, both verified against
    # a synthetic ELF core with Rizin 0.9.1:
    #   KDBG:  /x 4b444247 ('KDBG' OwnerTag) -> KernBase at hit+0x28
    #          (block+0x38) and Size at hit+0x4 (block+0x14). A valid
    #          KDBG proves the ELF really is Windows memory and gives
    #          the kernel base as evidence; it is not a gate.
    #   strict: /x 5a000000000000000100000000000000 (the 16-byte
    #          prefix { code 0x5A, Arg1 1 }) -> 5 qwords at each hit,
    #          validated by Test-CleanBugCheckCandidate.
    #   loose (only when strict found nothing):
    #          /x 5a00000000000000 (the code alone) -> first hits,
    #          validated the same way; labelled unconfirmed because
    #          Arg1 was not constrained to 1.
    # The Rizin /x output is parsed by ConvertFrom-CleanRizinSearchHits
    # and the qwords by ConvertFrom-CleanRizinValues; the reads for all
    # hits go in ONE Rizin call each (a fresh Rizin on a 4 GB dump
    # costs seconds per start). Appends every finding to $Lines and
    # returns @{ BugCheck; KernBase; Candidates }. Never throws: a
    # scan failure is itself a finding (logged, not thrown).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $RizinPath,

        [Parameter(Mandatory = $true)]
        [string] $ElfPath,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        # Round 24: the dump disk's MBR signature (0 = unknown / skip).
        # When set, the scan also looks for those 4 bytes in guest
        # memory: found = the guest read this disk's MBR (enumerated);
        # absent = the guest never got as far as reading the disk.
        [UInt32] $DiskSignature = 0,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $Lines
    )

    $result = [pscustomobject]@{ BugCheck = $null; KernBase = $null; Candidates = @(); DiskSignatureHits = $null }
    if (-not (Test-Path -LiteralPath $ElfPath)) {
        $Lines.Add('ELF memory scan skipped: no guest-memory dump file was captured')
        return $result
    }
    $elfSize = (Get-Item -LiteralPath $ElfPath).Length
    $Lines.Add(('ELF memory scan: {0} ({1:N0} bytes)' -f $ElfPath, $elfSize))
    $elfCheck = Test-CleanElfCore -ElfPath $ElfPath
    if ($elfCheck.Valid) {
        $Lines.Add(('ELF core: {0} PT_LOAD segment(s), {1:N0} bytes mapped' -f $elfCheck.Segments, $elfCheck.MappedBytes))
    }
    else {
        $Lines.Add(('ELF core validation failed: {0} (scanning anyway; Rizin may still find hits)' -f $elfCheck.Reason))
    }
    try {
        # --- KDBG: prove the ELF is Windows memory, get the kernel base.
        $kdbgOut = Invoke-CleanRizinFile -RizinPath $RizinPath -FilePath $ElfPath `
            -Commands '/x 4b444247' -WorkDir $WorkDir
        $kdbgHits = @(ConvertFrom-CleanRizinSearchHits -Output $kdbgOut)
        $Lines.Add(('KDBG search: {0} hit(s)' -f $kdbgHits.Count))
        if ($kdbgHits.Count -gt 0) {
            $take = [Math]::Min(20, $kdbgHits.Count)
            $reads = [System.Collections.Generic.List[string]]::new()
            for ($i = 0; $i -lt $take; $i++) {
                $hit = $kdbgHits[$i]
                $reads.Add(('pv4 @ 0x{0:x}' -f ($hit + 4)))
                $reads.Add(('pv8 @ 0x{0:x}' -f ($hit + 0x28)))
            }
            $vals = @(ConvertFrom-CleanRizinValues -Output (Invoke-CleanRizinFile -RizinPath $RizinPath `
                -FilePath $ElfPath -Commands ($reads -join '; ') -WorkDir $WorkDir))
            for ($i = 0; $i -lt $take; $i++) {
                if ((2 * $i + 1) -ge $vals.Count) { break }
                $check = Test-CleanKdbgCandidate -Size $vals[2 * $i] -KernBase $vals[2 * $i + 1]
                if ($check.Valid) {
                    $result.KernBase = $vals[2 * $i + 1]
                    $Lines.Add(('KDBG accepted at 0x{0:x}: Size=0x{1:x} KernBase=0x{2:x}' -f $kdbgHits[$i], $vals[2 * $i], $vals[2 * $i + 1]))
                    break
                }
                else {
                    $Lines.Add(('KDBG hit at 0x{0:x} rejected: {1}' -f $kdbgHits[$i], $check.Reason))
                }
            }
            if ($null -eq $result.KernBase) { $Lines.Add('KDBG: no hit validated (KernBase unknown)') }
        }

        # --- disk signature: did the guest read this disk's MBR at all?
        # The 4 signature bytes are the disk's own marker (read from
        # the qcow2 MBR at capture time). Found in guest RAM = the
        # kernel read the MBR, so the disk was enumerated and the
        # drive-letter question stays open; absent = the guest never
        # got as far as reading this disk, and the letter is moot --
        # the dump route is dead for a bugcheck this early. One-sided
        # evidence only (an absent signature can also mean the MBR
        # buffer was freed before the dump), so the line says exactly
        # what was and was not found.
        if ($DiskSignature -ne 0) {
            $sigPattern = (([BitConverter]::GetBytes($DiskSignature) | ForEach-Object { '{0:x2}' -f $_ }) -join '')
            $sigOut = Invoke-CleanRizinFile -RizinPath $RizinPath -FilePath $ElfPath `
                -Commands ("/x $sigPattern") -WorkDir $WorkDir
            $sigHits = @(ConvertFrom-CleanRizinSearchHits -Output $sigOut)
            $result.DiskSignatureHits = $sigHits.Count
            $Lines.Add(('disk signature 0x{0:x8}: {1} hit(s) in guest memory' -f $DiskSignature, $sigHits.Count))
            if ($sigHits.Count -gt 0) {
                $Lines.Add('disk signature found in guest memory: the guest read this disk''s MBR (the disk was enumerated)')
            }
            else {
                $Lines.Add('disk signature NOT found in guest memory: the guest never read this disk''s MBR (not enumerated), or the MBR buffer was freed before the dump')
            }
        }

        # --- strict pattern: { code 0x5A, Arg1 1 } then two pointers + NTSTATUS.
        $strictOut = Invoke-CleanRizinFile -RizinPath $RizinPath -FilePath $ElfPath `
            -Commands '/x 5a000000000000000100000000000000' -WorkDir $WorkDir
        $strictHits = @(ConvertFrom-CleanRizinSearchHits -Output $strictOut)
        $Lines.Add(('strict KiBugCheckData search: {0} hit(s)' -f $strictHits.Count))
        $candidates = [System.Collections.Generic.List[pscustomobject]]::new()
        if ($strictHits.Count -gt 0) {
            # Round 24: validate up to 50 (was 20). The reads are one
            # Rizin call either way; the cap only bounded the output.
            $take = [Math]::Min(50, $strictHits.Count)
            $reads = [System.Collections.Generic.List[string]]::new()
            for ($i = 0; $i -lt $take; $i++) {
                foreach ($off in @(0, 8, 16, 24, 32)) {
                    $reads.Add(('pv8 @ 0x{0:x}' -f ($strictHits[$i] + $off)))
                }
            }
            $vals = @(ConvertFrom-CleanRizinValues -Output (Invoke-CleanRizinFile -RizinPath $RizinPath `
                -FilePath $ElfPath -Commands ($reads -join '; ') -WorkDir $WorkDir))
            $strictAccepted = 0
            $strictRejected = 0
            for ($i = 0; $i -lt $take; $i++) {
                if ((5 * $i + 4) -ge $vals.Count) { break }
                $check = Test-CleanBugCheckCandidate -Code $vals[5 * $i] -Arg1 $vals[5 * $i + 1] `
                    -Arg2 $vals[5 * $i + 2] -Arg3 $vals[5 * $i + 3] -Arg4 $vals[5 * $i + 4]
                $cand = [pscustomobject]@{
                    Address = $strictHits[$i]
                    Code    = ('0x{0:x}' -f $vals[5 * $i])
                    Arg1    = ('0x{0:x}' -f $vals[5 * $i + 1])
                    Arg2    = ('0x{0:x}' -f $vals[5 * $i + 2])
                    Arg3    = ('0x{0:x}' -f $vals[5 * $i + 3])
                    Arg4    = ('0x{0:x}' -f $vals[5 * $i + 4])
                    Valid   = $check.Valid
                    Reason  = $check.Reason
                    Strict  = $true
                }
                $candidates.Add($cand)
                if ($check.Valid) {
                    # A valid candidate is always logged, wherever it
                    # sits in the hit list -- it is the result.
                    $strictAccepted++
                    $Lines.Add(('RESULT: BugCheckCode={0} Arg1={1} Arg2={2} Arg3={3} Arg4={4} (from guest memory at 0x{5:x})' -f $cand.Code, $cand.Arg1, $cand.Arg2, $cand.Arg3, $cand.Arg4, $cand.Address))
                }
                else {
                    $strictRejected++
                    if ($i -lt 10) { $Lines.Add(('strict candidate at 0x{0:x} rejected: {1}' -f $cand.Address, $check.Reason)) }
                }
            }
            $Lines.Add(('strict search: examined {0} of {1} hit(s) ({2} accepted, {3} rejected)' -f $take, $strictHits.Count, $strictAccepted, $strictRejected))
        }
        $confirmed = @($candidates | Where-Object { $_.Valid })
        if ($confirmed.Count -eq 0) {
            # --- loose pattern: the code alone. Arg1 was not
            # constrained, so anything found here is unconfirmed
            # (a stale stack copy would carry the same values, which
            # is corroboration rather than a false positive, but the
            # label stays honest).
            $looseOut = Invoke-CleanRizinFile -RizinPath $RizinPath -FilePath $ElfPath `
                -Commands '/x 5a00000000000000' -WorkDir $WorkDir
            $looseHits = @(ConvertFrom-CleanRizinSearchHits -Output $looseOut)
            $Lines.Add(('loose KiBugCheckData search: {0} hit(s)' -f $looseHits.Count))
            if ($looseHits.Count -gt 0) {
                # Round 24: validate up to 200 (was 10). Round 23 had
                # 125 loose hits and only the first 10 were ever
                # examined -- a real candidate past position 10 was
                # never seen.
                $take = [Math]::Min(200, $looseHits.Count)
                $reads = [System.Collections.Generic.List[string]]::new()
                for ($i = 0; $i -lt $take; $i++) {
                    foreach ($off in @(0, 8, 16, 24, 32)) {
                        $reads.Add(('pv8 @ 0x{0:x}' -f ($looseHits[$i] + $off)))
                    }
                }
                $vals = @(ConvertFrom-CleanRizinValues -Output (Invoke-CleanRizinFile -RizinPath $RizinPath `
                    -FilePath $ElfPath -Commands ($reads -join '; ') -WorkDir $WorkDir))
                $looseAccepted = 0
                $looseRejected = 0
                for ($i = 0; $i -lt $take; $i++) {
                    if ((5 * $i + 4) -ge $vals.Count) { break }
                    $check = Test-CleanBugCheckCandidate -Code $vals[5 * $i] -Arg1 $vals[5 * $i + 1] `
                        -Arg2 $vals[5 * $i + 2] -Arg3 $vals[5 * $i + 3] -Arg4 $vals[5 * $i + 4]
                    $cand = [pscustomobject]@{
                        Address = $looseHits[$i]
                        Code    = ('0x{0:x}' -f $vals[5 * $i])
                        Arg1    = ('0x{0:x}' -f $vals[5 * $i + 1])
                        Arg2    = ('0x{0:x}' -f $vals[5 * $i + 2])
                        Arg3    = ('0x{0:x}' -f $vals[5 * $i + 3])
                        Arg4    = ('0x{0:x}' -f $vals[5 * $i + 4])
                        Valid   = $check.Valid
                        Reason  = $check.Reason
                        Strict  = $false
                    }
                    $candidates.Add($cand)
                    if ($check.Valid) {
                        # A valid candidate is always logged, wherever
                        # it sits in the hit list -- it is the result.
                        $looseAccepted++
                        $Lines.Add(('RESULT (loose, unconfirmed): BugCheckCode={0} Arg1={1} Arg2={2} Arg3={3} Arg4={4} (from guest memory at 0x{5:x})' -f $cand.Code, $cand.Arg1, $cand.Arg2, $cand.Arg3, $cand.Arg4, $cand.Address))
                    }
                    else {
                        $looseRejected++
                        if ($i -lt 10) { $Lines.Add(('loose candidate at 0x{0:x} rejected: {1}' -f $cand.Address, $check.Reason)) }
                    }
                }
                $Lines.Add(('loose search: examined {0} of {1} hit(s) ({2} accepted, {3} rejected)' -f $take, $looseHits.Count, $looseAccepted, $looseRejected))
            }
        }
        # --- bootlog (round 26): the last driver loaded before the
        # crash. Independent of the parameters above (a cross-check
        # for them): the boot log is the only ordered record of which
        # drivers got as far as loading.
        $null = Invoke-CleanBootlogSearch -RizinPath $RizinPath -ElfPath $ElfPath -WorkDir $WorkDir -Lines $Lines
        $result.Candidates = $candidates.ToArray()
        $confirmed = @($candidates | Where-Object { $_.Valid })
        if ($confirmed.Count -gt 0) {
            $first = $confirmed[0]
            $result.BugCheck = [pscustomobject]@{
                BugCheckCode = $first.Code
                Arg1 = $first.Arg1
                Arg2 = $first.Arg2
                Arg3 = $first.Arg3
                Arg4 = $first.Arg4
            }
        }
        else {
            $Lines.Add('ELF memory scan: no KiBugCheckData candidate validated (no bugcheck parameters in guest memory)')
        }
    }
    catch {
        $Lines.Add(('ELF memory scan failed: {0}' -f $_.Exception.Message))
    }
    return $result
}

function Invoke-CleanBootlogSearch {
    # Round 26: searches the guest-memory ELF for the boot log
    # (ntbtlog.txt) content. The BCD now sets bootlog Yes (round 26,
    # Set-CleanBcdKernelDebug), so the kernel writes "Loaded driver
    # ..." / "Did not load driver ..." lines to X:\Windows\ntbtlog.txt
    # during boot. The file lives on the WIM RAM disk and vanishes
    # when QEMU exits, but the ELF dump taken while the guest is
    # halted on the blue screen still holds its bytes in RAM -- that
    # is the only way to read it. Two ASCII searches; the highest
    # address hit of either is the last log line written before the
    # crash, read back with `ps` (its first lines are the tail of the
    # boot sequence). Returns @{ Found; LoadedCount; NotLoadedCount;
    # LastLines } (Found = $false when neither pattern hit). Never
    # throws: a missing bootlog is itself a finding (logged, not
    # thrown).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $RizinPath,

        [Parameter(Mandatory = $true)]
        [string] $ElfPath,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $Lines
    )

    $result = [pscustomobject]@{ Found = $false; LoadedCount = 0; NotLoadedCount = 0; LastLines = @() }
    # ASCII hex: "Loaded driver" / "Did not load driver".
    $loadedHex = '4c6f6164656420647269766572'
    $notLoadedHex = '446964206e6f74206c6f616420647269766572'
    try {
        $loadedOut = Invoke-CleanRizinFile -RizinPath $RizinPath -FilePath $ElfPath -Commands ("/x $loadedHex") -WorkDir $WorkDir
        $loadedHits = @(ConvertFrom-CleanRizinSearchHits -Output $loadedOut)
        $result.LoadedCount = $loadedHits.Count
        $Lines.Add(('bootlog search: "Loaded driver" {0} hit(s) in guest memory' -f $loadedHits.Count))
        $notOut = Invoke-CleanRizinFile -RizinPath $RizinPath -FilePath $ElfPath -Commands ("/x $notLoadedHex") -WorkDir $WorkDir
        $notHits = @(ConvertFrom-CleanRizinSearchHits -Output $notOut)
        $result.NotLoadedCount = $notHits.Count
        $Lines.Add(('bootlog search: "Did not load driver" {0} hit(s) in guest memory' -f $notHits.Count))
        if ($loadedHits.Count -eq 0 -and $notHits.Count -eq 0) {
            $Lines.Add('bootlog NOT found in guest memory: ntbtlog.txt was never written, or its RAM-disk backing is not in this dump (bootlog Yes may not have taken effect, or the log is not in the captured RAM)')
            return $result
        }
        # The highest address of either pattern is the last log line
        # written before the crash. (Do NOT use Measure-Object
        # -Maximum here: it returns a Double, and "{0:x}" formatting
        # a Double throws FormatException.)
        $lastAddr = [UInt64]0
        $lastKind = ''
        foreach ($h in $loadedHits) { if ($h -gt $lastAddr) { $lastAddr = $h; $lastKind = 'Loaded' } }
        foreach ($h in $notHits) { if ($h -gt $lastAddr) { $lastAddr = $h; $lastKind = 'NotLoaded' } }
        # `ps` reads from there until a NUL (the end of the file's
        # last cluster); its first lines are the tail of the boot
        # sequence.
        $psOut = Invoke-CleanRizinFile -RizinPath $RizinPath -FilePath $ElfPath -Commands ("ps @ 0x{0:x}" -f $lastAddr) -WorkDir $WorkDir
        $tail = @(($psOut -split "`r`n|`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' } | Select-Object -First 15)
        $bootLines = @($tail | Where-Object { $_ -match '^(Loaded driver|Did not load driver)\s' })
        if ($bootLines.Count -gt 0) {
            $result.Found = $true
            $result.LastLines = $bootLines
            $Lines.Add(('bootlog tail (highest hit, 0x{0:x}, {1}): last {2} bootlog line(s) before the crash:' -f $lastAddr, $lastKind, $bootLines.Count))
            foreach ($bl in $bootLines) { $Lines.Add(('  {0}' -f $bl)) }
            $lastLoaded = @($bootLines | Where-Object { $_ -match '^Loaded driver\s' } | Select-Object -Last 1)
            if ($lastLoaded.Count -gt 0) {
                $Lines.Add(('bootlog: last driver loaded before the crash: {0} (the failing driver is likely the next one that never got to log)' -f ($lastLoaded[0] -replace '^Loaded driver\s+', '')))
            }
        }
        else {
            $firstTail = if ($tail.Count -gt 0) { $tail[0] } else { '(empty)' }
            $Lines.Add(('bootlog: highest hit at 0x{0:x} does not read back as bootlog lines (first line: {1}) -- the hit may be the "Loaded driver" format string inside ntoskrnl, not the log buffer' -f $lastAddr, $firstTail))
        }
    }
    catch {
        $Lines.Add(('bootlog search failed: {0}' -f $_.Exception.Message))
    }
    return $result
}

function Add-CleanVolumeList {
    # Appends the volumes visible on the runner to $Lines, so a failed
    # attach says WHAT the runner sees instead of only what it did not
    # see. Round 22 lesson: the round 22 code only listed volumes on
    # the poll-timeout path, so the diskpart-error path (the one round
    # 22 actually hit) wrote no volume listing at all, even though the
    # RESULT line claimed "the diskpart output and volume listing
    # above are the evidence". Every failure path in
    # Invoke-CleanDiskAttach calls this now. Never throws: a listing
    # failure is itself a line.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $Lines
    )

    try {
        $vols = @(Get-Volume -ErrorAction Stop | ForEach-Object { '{0}: {1} {2} ({3:N0} bytes)' -f $_.DriveLetter, $_.FileSystemLabel, $_.FileSystem, $_.Size })
        $Lines.Add(('volumes on the runner: {0}' -f ($vols -join '; ')))
    }
    catch {
        $Lines.Add(('attach: could not list volumes: {0}' -f $_.Exception.Message))
    }
}

function Invoke-CleanDiskAttach {
    # Attaches a VHD/VHDX on the runner and waits for its drive
    # letter. Returns a pscustomobject @{ Letter = <letter>;
    # DiskPath = <path> } or $null. Never throws: every failure mode
    # writes its diagnostics into $Lines (diskpart output, the
    # volumes visible on the runner) so micpe-bugcheck.txt says WHY
    # the disk did not come back, instead of one bare "never
    # appeared" line (round 21). A failed attach detaches the disk
    # again so a retry starts clean. Runs only on the Windows runner
    # (diskpart + Get-Volume); the caller wraps it.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $DiskPath,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $Lines,

        [int] $WaitSec = 30
    )

    $usedBefore = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue |
        ForEach-Object { $_.Name.ToUpperInvariant() })
    $letter = Find-CleanFreeDriveLetter -UsedLetters $usedBefore
    if (-not $letter) {
        $Lines.Add('attach: no free drive letter to attach the crash-dump disk (tried Z Y X W V U T)')
        Add-CleanVolumeList -Lines $Lines
        return $null
    }
    $script = New-CleanDiskpartAttachScript -DiskPath $DiskPath -Letter $letter
    $diskpartOut = ''
    try {
        $diskpartOut = ($script | diskpart | Out-String)
    }
    catch {
        $Lines.Add(('attach: diskpart did not run: {0}' -f $_.Exception.Message))
        return $null
    }
    $flatOut = ($diskpartOut -replace "`r`n|`n", ' | ').Trim()
    $Lines.Add(('attach diskpart output: {0}' -f $flatOut))
    if ($LASTEXITCODE -ne 0) {
        $Lines.Add(('attach: diskpart exited {0}' -f $LASTEXITCODE))
    }
    if ($diskpartOut -match 'DiskPart has encountered an error|There is no volume selected|The system cannot find the file|The specified disk is not found|Virtual Disk Service error') {
        $Lines.Add('attach: diskpart reported an error (see output above); detaching and giving up on this image')
        Add-CleanVolumeList -Lines $Lines
        try { @("select vdisk file=`"$DiskPath`"", 'detach vdisk') -join "`n" | diskpart | Out-Null } catch {}
        return $null
    }
    for ($i = 0; $i -lt $WaitSec; $i++) {
        if (Test-Path -LiteralPath "${letter}:\") {
            return [pscustomobject]@{ Letter = $letter; DiskPath = $DiskPath }
        }
        # Windows may have automounted the volume under a different
        # letter (assign raced it, or assign failed but the volume
        # still came up). Any letter that was not there before the
        # attach is this disk; take it rather than failing.
        $usedNow = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue |
            ForEach-Object { $_.Name.ToUpperInvariant() })
        $newLetters = @($usedNow | Where-Object { $usedBefore -notcontains $_ })
        if ($newLetters.Count -gt 0) {
            $Lines.Add(('attach: drive {0}: never appeared, but a new letter {1}: showed up after the attach; using it' -f $letter, $newLetters[0]))
            return [pscustomobject]@{ Letter = $newLetters[0]; DiskPath = $DiskPath }
        }
        Start-Sleep -Seconds 1
    }
    $Lines.Add(('attach: drive {0}: never appeared within {1} s' -f $letter, $WaitSec))
    Add-CleanVolumeList -Lines $Lines
    try { @("select vdisk file=`"$DiskPath`"", 'detach vdisk') -join "`n" | diskpart | Out-Null } catch {}
    return $null
}

function ConvertTo-CleanDeSparseDisk {
    # Round 23: converts the qcow2 dump disk back to a VHD/VHDX and
    # materializes the result with a plain copy. qemu-img writes the
    # converted file with the NTFS sparse attribute set, and diskpart
    # refuses to attach a sparse virtual disk ("Virtual hard disk
    # files must be uncompressed and unencrypted and must not be
    # sparse" -- round 22, on BOTH the VHDX and the VHD fallback).
    # A plain Copy-Item loses the sparse attribute (verified: Microsoft
    # Q&A, "if you simply copy the file to another name the copy of
    # the file will lose the sparse attribute"; and `fsutil sparse
    # setflag <file> 0` on an already-sparse file may corrupt it, so
    # the copy -- not setflag -- is the fix). The fsutil queryflag
    # output is logged as proof the copy is not sparse; the attach
    # result is still the ground truth. Returns the materialized path.
    # Throws on convert/copy failure (the caller turns it into a
    # RESULT line). The conversion itself is echoed into $Lines: the
    # round 22 log had no qemu-img convert lines at all, so the next
    # check could not see whether the conversion even ran.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $QemuImgPath,

        [Parameter(Mandatory = $true)]
        [string] $Qcow2Path,

        [Parameter(Mandatory = $true)]
        [string] $Format,

        [Parameter(Mandatory = $true)]
        [string] $OutPath,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $Lines
    )

    $tmpPath = $OutPath + '.convert'
    $Lines.Add(('convert: qemu-img convert -f qcow2 -O {0} {1} {2}' -f $Format, $Qcow2Path, $tmpPath))
    & $QemuImgPath convert -f qcow2 -O $Format $Qcow2Path $tmpPath
    if ($LASTEXITCODE -ne 0) { throw "qemu-img convert back to $Format failed ($Qcow2Path -> $tmpPath)" }
    Copy-Item -LiteralPath $tmpPath -Destination $OutPath -Force
    Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
    try {
        $flag = (& fsutil sparse queryflag $OutPath 2>&1 | Out-String).Trim()
        $Lines.Add(('de-sparse: copied to {0}; fsutil sparse queryflag: {1}' -f $OutPath, $flag))
    }
    catch {
        $Lines.Add(('de-sparse: copied to {0}; fsutil sparse queryflag did not run: {1}' -f $OutPath, $_.Exception.Message))
    }
    return $OutPath
}

function Format-CleanVolumeContents {
    # Round 24: formats one line per entry in a directory listing for
    # the crash-dump disk report. Pure function (takes the listing,
    # returns one string). Directories have no .Length property --
    # reading it under Set-StrictMode throws exactly "The property
    # 'Length' cannot be found on this object", which is what killed
    # round 23's capture after a successful attach (a freshly
    # formatted NTFS volume always has "System Volume Information"
    # in its root). Files are shown with their byte size.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.IO.FileSystemInfo[]] $Entries
    )

    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $Entries) {
        if ($entry.PSIsContainer) {
            $parts.Add(('{0} (directory)' -f $entry.Name))
        }
        else {
            $parts.Add(('{0} ({1:N0} bytes)' -f $entry.Name, $entry.Length))
        }
    }
    return ($parts -join '; ')
}

function ConvertFrom-CleanMbrSignature {
    # Round 24: pure parser for a 512-byte MBR image. Returns the
    # 4-byte disk signature at offset 0x1B8 as a [UInt32], or $null
    # when the image is too short or lacks the 0x55AA boot signature
    # (in which case there is no MBR to trust). The returned value is
    # the bytes as stored, little-endian.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [byte[]] $MbrBytes
    )

    if ($MbrBytes.Length -lt 512) { return $null }
    if ($MbrBytes[510] -ne 0x55 -or $MbrBytes[511] -ne 0xAA) { return $null }
    return [BitConverter]::ToUInt32($MbrBytes, 0x1B8)
}

function Get-CleanDiskSignature {
    # Round 24: reads the crash-dump disk's MBR signature from the
    # qcow2 image (qemu-img dd, 512 bytes) and logs it, so the ELF
    # scan can test whether the guest ever read this disk's MBR.
    # Never throws; returns [UInt32] 0 when the signature cannot be
    # determined, and the caller then skips the signature search.
    # Runs at the start of the capture (before the qcow2 is deleted
    # by a successful attach) and uses Invoke-CleanProcessToFile for
    # exact argv passing (round 23: Start-Process -ArgumentList
    # splits on spaces on Linux).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $QemuImgPath,

        [Parameter(Mandatory = $true)]
        [string] $Qcow2Path,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $Lines
    )

    $mbrFile = Join-Path $WorkDir 'micpe-dumpdisk-mbr.bin'
    $outFile = Join-Path $WorkDir 'micpe-dumpdisk-mbr.out'
    $errFile = Join-Path $WorkDir 'micpe-dumpdisk-mbr.err'
    try {
        $run = Invoke-CleanProcessToFile -FilePath $QemuImgPath -ArgumentList @(
            'dd', '-f', 'qcow2', '-O', 'raw', ('if={0}' -f $Qcow2Path), ('of={0}' -f $mbrFile), 'bs=512', 'count=1'
        ) -OutFile $outFile -ErrFile $errFile
        if ($run.ExitCode -ne 0) {
            $err = ''
            if (Test-Path -LiteralPath $errFile) { $err = (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue) }
            if ($err) { $err = $err.Trim(); if ($err.Length -gt 500) { $err = $err.Substring(0, 500) } }
            $Lines.Add(('disk MBR signature: qemu-img dd failed (exit {0}): {1}' -f $run.ExitCode, $err))
            return [UInt32]0
        }
        if (-not (Test-Path -LiteralPath $mbrFile)) {
            $Lines.Add('disk MBR signature: qemu-img dd reported success but wrote no MBR file')
            return [UInt32]0
        }
        $bytes = [System.IO.File]::ReadAllBytes($mbrFile)
        $sig = ConvertFrom-CleanMbrSignature -MbrBytes $bytes
        if ($null -eq $sig) {
            $Lines.Add('disk MBR signature: no valid MBR (image too short or missing 0x55AA)')
            return [UInt32]0
        }
        $Lines.Add(('disk MBR signature: 0x{0:x8}' -f $sig))
        return $sig
    }
    catch {
        $Lines.Add(('disk MBR signature: could not read the MBR: {0}' -f $_.Exception.Message))
        return [UInt32]0
    }
    finally {
        foreach ($f in @($mbrFile, $outFile, $errFile)) {
            if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        }
    }
}

function Get-CleanCdbPath {
    # Round 26: locate cdb.exe (the console debugger from the
    # Windows SDK / Debugging Tools for Windows). The windows-2025
    # runner image installs the Windows Desktop Debuggers component
    # (cdb.exe) with the Windows 11 SDK -- actions/runner-images
    # Install-VisualStudio.ps1 enables OptionId.WindowsDesktopDebuggers
    # -- so the standard SDK path is checked first and the PATH
    # second (a manual SDK install). Returns $null (never throws)
    # when cdb is not found: the KD session is best-effort and its
    # absence is a finding in micpe-bugcheck.txt, not a failure.
    [CmdletBinding()]
    param()

    $candidates = @(
        'C:\Program Files (x86)\Windows Kits\10\Debuggers\x64\cdb.exe'
        'C:\Program Files\Windows Kits\10\Debuggers\x64\cdb.exe'
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    $cmd = Get-Command -Name 'cdb.exe' -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and $cmd.Source) { return $cmd.Source }
    return $null
}

function Write-CleanKdInitScript {
    # Round 27: writes the kd-init.txt the -c "$$>..." token runs
    # at the initial break-in. Idempotent: the probe and the real
    # session share it.
    # Round 30: the script echoed its own progress -- rounds 28-29
    # left no trace of whether the script ran at all (the log went
    # straight from the kernel banner to the transport retry storm).
    # The markers say exactly where it stopped: START means the -c
    # script began executing; BU ISSUED means the `bu` line ran (and
    # `bl` right after it shows whether the breakpoint resolved to
    # an address or stayed deferred); G ISSUED prints on the NEXT
    # break-in after `g` resumes the target. Round 20 disproved the
    # old reading that its absence means `g` never got through:
    # BU ISSUED present, G ISSUED absent, yet the target resumed
    # and the shutdown breakpoint fired -- BU ISSUED sits on the
    # line right before `g`, so reaching it means the script
    # reached `g`. The markers are plain .echo lines, so
    # ConvertFrom-CleanKdLog can read them without parsing
    # debugger output.
    # Round 34: the breakpoint is BACK (round 27-32 order). The
    # round 33 minimal script never ran at all -- START is absent
    # from the round 33 micpe-kd.log, so the minimal round proved
    # nothing about `bu`; it proved the drop is in the transport,
    # before any script content. Round 34 changes the transport
    # (kdnet), so once the script runs, the breakpoint must be there
    # in the same round to catch the parameters -- no extra round
    # spent re-adding it. The `bu` design is unchanged from the
    # Start-CleanKdSession header comment (deferred breakpoint via
    # the export table, `du` on Arg2/Arg3, `?` on Arg4).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $InitScriptPath
    )
    # Round 36: the breakpoint command now prints the KeBugCheckEx
    # entry registers explicitly (rcx = code, rdx = Arg1, r8 = Arg2,
    # r9 = Arg3, [rsp+0x20] = Arg4) with one `?` per register, in
    # that fixed order, so ConvertFrom-CleanKdLog can read the true
    # parameters positionally. Round 35 proved the old assumption
    # wrong: for 0x4C (0xC000021A) Arg2/Arg3 are NOT UNICODE_STRING
    # pointers, so `du poi(@r8+8)` / `du poi(@r9+8)` only print
    # `????????...` -- noise, not parameters. The `du` lines stay
    # (they are the 0x5A service/driver strings when the code IS
    # 0x5A, and the parser already ignores `????` lines), but no
    # verdict may wait on them anymore. NO `.if` here: a breakpoint
    # command that fails to parse would swallow `g` and freeze the
    # guest at KeBugCheckEx -- the unconditional `?` lines cannot
    # fail that way.
    # Round 18 (seed rerun 18): two shutdown breakpoints. The r17
    # black-screen run never bugchecked -- the guest powered itself
    # off (both passes stopped at
    # ntkrnlmp!HalpPowerWriteResetCommand+0xf3, kernel base
    # 0xfffff804`29c00000, no KeBugCheckEx, no dump), so the
    # KeBugCheckEx breakpoint alone captures nothing about the
    # failure. NtShutdownSystem is the shutdown entry (exported, so
    # `bu` resolves at once): it dumps the call stack, the registers,
    # and the process list (is smss/csrss/winlogon running?). Round
    # 20 showed the stack alone does NOT name the requester -- it
    # ends in two unsigned user-mode frames
    # (0x00007fff`a5ef2654, 0x00007ff6`dc133905) -- so round 21 adds
    # `!thread` (names the owning process of the calling thread)
    # and `!peb` (the module list, so the check record can attribute
    # the user-mode return address to its module) before `!process`.
    # Both are kernel-mode, no-argument extensions: either one
    # printing an error line still leaves `g` to run.
    # HalpPowerWriteResetCommand is the
    # backstop (the kernel itself may shut down without going through
    # NtShutdownSystem): it is NOT exported, so `bu` stays deferred
    # until the pre-staged ntkrnlmp.pdb loads, and its command is
    # minimal (stack + registers only -- the system is mid-shutdown,
    # interrupts off, when it runs). Both commands end with `g`, so
    # the shutdown proceeds and the round's verdict is unchanged;
    # the evidence lands in micpe-kd.log for the next round.
    # Round 22: a third shutdown breakpoint, one level up.
    # Offline symbol work (wininit.pdb from the Microsoft Symbol
    # Server, GUID 3F925932-B174-FFA8-C402-D012C0574C8C age 1,
    # resolved with pdbparse) named the round 21 caller: the
    # shutdown thread is wininit's SystemProcessDeathWorker (Win32
    # Start Address 0x00007ff6db1be4d0), and the user-mode return
    # address 0x00007ff6`db1c3905 sits +0x245 inside
    # wininit!InitiatePanicSystemShutdown (entry RVA 0x436c0,
    # takes exactly TWO arguments, both PUNICODE_STRING -- round
    # 25 mechanism note: the r22 `(PUNICODE_STRING,
    # PUNICODE_STRING, ULONG, ULONG)` reading was wrong; the
    # disassembly shows r8/r9 are only ever written inside the
    # function, never read as inputs).
    # So the guest shuts down because wininit believes a critical
    # system process died -- the panic path, NOT a Win32 shutdown
    # request (ExitWindowsEx / InitiateSystemShutdownEx route
    # through winlogon, never through the death worker, so no
    # breakpoint on them is added). This breakpoint fires BEFORE
    # NtShutdownSystem and dumps the stack (which frame called
    # it), the registers, the two UNICODE_STRING arguments (the
    # dead process name / message -- `du poi(@rcx+8)`: rcx is a
    # PUNICODE_STRING, the characters live at Buffer, offset 8),
    # then the calling thread and the process list (which process
    # is MISSING is itself evidence), then `g`. wininit.exe exports
    # nothing, so `bu` resolves this name ONLY from wininit.pdb
    # -- Invoke-CleanWininitSymbolPrestage warms the same local
    # cache with it; if that fetch fails the breakpoint stays
    # deferred and the round keeps the round 21 behaviour.
    # Round 23: the round 22 breakpoint NEVER BOUND -- the `bl`
    # in the init script already showed `e Disable Clear u`
    # (unresolved, no address), and it stayed that way for the
    # whole session, so PANICSYSTEMSHUTDOWN HIT never appeared.
    # The PDB was cached (symchk exit 0, PDB Matched TRUE), so
    # the failure is not the symbols: the r22 micpe-kd.log has
    # ZERO module-load notifications for any user-mode image
    # (only two `refs.sys loaded.` driver lines, 0 ModLoad lines,
    # 0 reload/sxe lines) -- a deferred `bu` only resolves when
    # a module-load event reaches the debugger, and no such event
    # ever arrived. Microsoft Learn (Controlling Exceptions and
    # Events) gives the explicit mechanism: `sxe ld[:Module]`
    # breaks when the named module loads, and `sxe -c "Cmd"` runs
    # a command (semicolon-separated) when the event fires. So
    # the init script now arms `sxe ld:wininit` BEFORE the `bu`:
    # when wininit.exe loads, the -c command echoes the marker,
    # loads the symbols (`ld wininit`, PDB pre-staged), prints
    # the binding state (`bl` -- breakpoint 3 shows an address
    # when it bound, `u` when it did not), then `g`. The `g` is
    # required: the driver has no mechanism to resume the target
    # after a mid-session break, so the -c command must continue
    # itself. A bare `ld wininit` after the `bu` covers the
    # already-loaded branch: if wininit.exe is already in the
    # debugger's module list when the script runs, `ld` loads its
    # PDB now and the deferred `bu` resolves at once; if it is
    # not loaded yet, `ld` only prints an error line and the
    # script carries on (a failed command never swallows `g`,
    # same principle as round 36). `!gflag +ksl` is deliberately
    # NOT used: Microsoft Learn says ksl (FLG_ENABLE_
    # KDEBUG_SYMBOL_LOAD) loads kernel symbols into kernel memory
    # at the NEXT boot -- a boot-time flag, unrelated to
    # user-mode load events; the forum claim that it enables sxe
    # to report them has no Microsoft documentation behind it.
    # Round 31: the trap and the panic breakpoint are DELETED
    # (nine rounds deferred, zero产出 -- no user-mode load event
    # ever reached the debugger; see the Round 31 comment
    # below). The r23 narrative above is the history of why the
    # trap was added, not the current design.
    # Round 24: the round 23 trap never fired either -- the r22
    # AND r23 kd.logs have ZERO user-mode module-load
    # notifications (0 ModLoad / reload / sxe lines; only two
    # `refs.sys loaded.` driver lines each), so the deferred `bu`
    # and the `sxe ld:wininit` trap both starve. Microsoft Learn
    # (Controlling Exceptions and Events) explains why: the `epr`
    # process-exit event "applies only to user-mode debugging.
    # This event does not occur in kernel mode", and an exact `ld`
    # name "is immediately resolved to a base address by using the
    # current debugger module list" -- in kernel mode that list is
    # the kernel module list, so a user-mode image is never in it.
    # The fix stops chasing load events and takes two paths that
    # do not need them. (1) A KERNEL breakpoint on process exit:
    # `bu nt!PspExitProcess` -- the same mechanism as the three
    # working kernel breakpoints (ntkrnlmp.pdb resolves
    # PspExitProcess to RVA 0x69c594, cross-checked against the
    # live `bu` addresses of the other three, which the same
    # method reproduces exactly). Every process exit funnels
    # through PspExitProcess(flag, PEPROCESS) -- round 25
    # mechanism note: the r24 reading had the arguments
    # backwards. The disassembly (ntoskrnl.exe + ntkrnlmp.pdb,
    # r25-diag/mechanism-note.md) shows rcx is only ever read by
    # its low byte (a BOOLEAN terminate flag: TRUE takes the
    # telemetry + debug-port flush branch) while rdx is saved to
    # rbx and used as the EPROCESS throughout, so `!process @rdx
    # 0` names the dead process deterministically. The TPI
    # cross-check finds exactly one 2-argument procedure type
    # with a `*_EPROCESS` second argument in the whole PDB:
    # (T_ULONG, *_EPROCESS).
    # (2) The NtShutdownSystem command now reloads the user-mode
    # symbols (`.reload /user` -- Microsoft Learn: needed while
    # performing kernel debugging, user-mode symbols "will not be
    # loaded unless this command is executed") and runs `k` a
    # second time, so the user-mode frames resolve live to
    # wininit!InitiatePanicSystemShutdown+0x245. A failed reload
    # only prints an error line and never swallows `g`.
    # Round 26: two evidence upgrades, both verified in
    # r26-diag/mechanism-note.md. (1) The PspExitProcess command
    # now dumps the kernel stack (`k` -- who called
    # PspExitProcess: NtTerminateProcess on the stack means a
    # kill, a thread-exit path means self-termination) and
    # `!thread` (the Owning Process of the terminating thread --
    # the direct answer to WHO killed the exiting process: the
    # `k` stack alone does not name the process), before
    # `!process @rdx 0` names the exiting process. Round 25
    # named the dead process (lsass.exe) but not its killer.
    # (2) [Round 26, removed in round 27 -- see below] The
    # NtShutdownSystem command read the panic strings off the
    # trap frame: `.trap @rsp+8` sets the register context to the
    # trap frame (rsp+8 at the hit, verified exactly +8 in the
    # round 24 AND round 25 logs), then `du poi(@rdi+8)` /
    # `du poi(@rsi+8)` read the two PUNICODE_STRING Buffers
    # (wininit.exe disassembly: the panic function saves rcx->rdi,
    # rdx->rsi at entry and never overwrites them before the
    # NtShutdownSystem call, and the ntdll syscall stub touches
    # only r10/rax). Microsoft Learn (.trap): kernel mode only,
    # "sets the register context", and the context persists until
    # the target executes -- the trailing `g` clears it and
    # resumes. A `du` on a NULL / unreadable pointer only prints
    # an error line and never swallows `g` (the panic function
    # tolerates a NULL first argument). This replaces the deferred
    # panic breakpoint's `du` read (four rounds, never bound)
    # with the same two strings read at the breakpoint that DOES
    # fire.
    # Round 27: the (2) wiring above is REMOVED -- the round 26
    # log falsified it (r27-diag/mechanism-note.md). `.trap
    # @rsp+8` prints `NOTE: The trap frame does not contain all
    # registers` and zeroes the registers, the following `du`
    # was mis-parsed as part of the trap-frame address expression
    # (`Memory access error`), and rdi was already 0 at the hit
    # (the first PUNICODE_STRING is NULL). No replacement read is
    # added: no alternative was verified, so the panic strings
    # stay uncollected from the shutdown hit and the parser's
    # ShutdownStrings scan only fires when a `.trap` block
    # actually appears in a log. The LSA Security Packages value
    # is deliberately NOT fixed this round: the lsasrv.dll
    # disassembly shows LoadParameters falls back to its hardcoded
    # default table and returns STATUS_SUCCESS for the `""` value,
    # and LoadPackages skips per-entry load failures (the
    # reference itself boots with pku2u.dll / cloudap.dll
    # missing) -- the hypothesis is weakened, not confirmed, so
    # no .reg change is made on it.
    # Round 30: the round 29 read is reworked, because the live
    # round 29 log disproved its core assumption. (1) `@teb` is
    # NOT usable in a kernel-mode breakpoint command: the r29
    # kd.log:107 shows `Bad register error at '@teb+0x68); g'`
    # even though `!thread` in the same command printed a valid
    # Teb address -- Microsoft Learn (Pseudo-Register Syntax)
    # guarantees `$thread` in kernel mode (the ETHREAD address)
    # but states no kernel-mode guarantee for `$teb`, and warns
    # an unavailable pseudo-register is a syntax error. The read
    # now goes through the kernel structures: `poi(@$thread+0xf0)`
    # is KTHREAD.Teb (offset 0xF0) and `poi(...+0x68)` is
    # _TEB.LastErrorValue (offset 0x68) -- both offsets verified
    # against ntkrnlmp.pdb (GUID
    # 4738AC02284CCC451E86A727E513D1131, the r146 kernel),
    # r30-diag/mechanism-note.md. (2) A `?` that errors DOES
    # swallow `g`: the round 29 guest froze at the
    # NtTerminateProcess entry because the error terminated the
    # whole breakpoint command program -- Microsoft Learn
    # (.catch): "If .catch is not used, an error will terminate
    # the entire debugger command program." Both reads are now
    # wrapped in `.catch { ... }`, after which execution resumes
    # at `g` whether the read succeeded or failed. The round 29
    # comment claiming otherwise was wrong and is corrected
    # here; no `.if` anywhere (it would carry the same hazard).
    # Round 27: the PspExitProcess command now runs `.reload
    # /user; k` after the first `k`, the same mechanism round 24
    # proved at the shutdown hit. Round 26 showed lsass exits by
    # calling ExitProcess(0xC0000001) -- the offline resolution
    # (ntdll.pdb, r27-diag/mechanism-note.md) names the two
    # user-mode frames ntdll!RtlExitUserProcess+0xb8 and
    # ntdll!NtTerminateProcess+0x14 -- but the frame above
    # RtlExitUserProcess was lost (the walk stopped at the
    # garbage return address 0xC0000001 with no user symbols
    # loaded). The second `k` at the exit hit resolves the
    # lsass-internal caller (which wmain init sub-call returned
    # STATUS_UNSUCCESSFUL). lsass.pdb is pre-staged into the same
    # cache before the session (Invoke-CleanLsassSymbolPrestage,
    # same shape as the round 22 wininit pre-stage) so the reload
    # does not stall on a live msdl download.
    # Round 31: two deletions and one addition, all argued in
    # r31-diag/mechanism-note.md §6-§7. (1) The wininit panic
    # breakpoint, the `sxe ld:wininit` trap and the bare `ld
    # wininit` are DELETED: nine rounds deferred, zero产出 -- a
    # user-mode module-load event never reaches a kernel
    # debugger (r22-r30 kd.logs: 0 ModLoad lines), so the
    # deferred `bu` can never bind and the trap can never fire.
    # What the panic breakpoint alone could add (dead-process
    # name) is already covered by the verdict's PROCESS EXIT
    # scan, and the panic caller is already resolved live by
    # the NtShutdownSystem command's `.reload /user; k`. The
    # wininit.pdb pre-stage stays (that command's reload needs
    # it). (2) The PspExitProcess LASTERROR read is DELETED:
    # five rounds, five `Memory access error`s (the exiting
    # thread's Teb is 0 by then) -- zero产出, and the value it
    # would have read is the same overwritten TEB value the
    # round 30 mechanism note already disqualified. The exit
    # breakpoint itself stays: the exit stack is the dead
    # process evidence. (3) The NtTerminateProcess breakpoint
    # gains the LSA error-history reads: after the LastError
    # read it runs `.reload /user` (lsasrv is a user-mode
    # module -- the same reload the exit and shutdown commands
    # already rely on) and reads lsasrv's LsapSetErrorInfo
    # history -- count at lsasrv+0x177c48, array pointer at
    # lsasrv+0x177c40. The history is written at failure time
    # inside LsapInitLsa and the exit path never calls
    # LsapSetErrorInfo, so the status it holds is the true init
    # failure, not an overwritten TEB value. Each read is
    # `.catch`-guarded (a failed read must never swallow `g` --
    # round 29). The offset arithmetic is fully parenthesised:
    # the MASM expression evaluator has NO operator precedence
    # (strict left-to-right), so `A + (B - 1) * 0x10` would
    # compute `(A + B - 1) * 0x10`. Round 32: the command reads
    # the WHOLE history (fixed entries 0..4 plus the last
    # entry), not just the last one -- round 31 read only the
    # last entry and got the wrapper record 'LsapInitLsa
    # failed' with no sub-call named
    # (r32-diag/mechanism-note.md §1: the wrapper record is
    # the last entry; the sub-call that failed is an earlier
    # entry). The debugger command language has no loop, so
    # the fixed entries are spelled out with literal hex
    # offsets (the index is a constant, so no MASM precedence
    # question arises there); the last entry keeps the
    # parenthesised count arithmetic. Five fixed + last covers
    # count <= 6 fully; a longer history loses its middle
    # entries (documented limit -- the parser keeps the first
    # five and the last, which is where the root cause lives).
    # Count 0 still runs every read (the command has no
    # branch) -- they read array[-16] and uninitialised-slot
    # garbage, and the parser must ignore them when the count
    # is 0 (or at/above the count).
    $ntTerminateFragments = @(
        '.echo *** NTTERMINATE HIT ***'
        '!thread'
        '? @rcx'
        '? @rdx'
        '.catch { ? poi(poi(@$thread+0xf0)+0x68) }'
        # Round 44: `.reload /user` + the LSAERR block move BEFORE
        # the probes (r44-diag/mechanism-note.md §2). LSAERR is
        # readable in lsass context (r32, r36-r39); r43 lost it
        # only because the transport died during the MININT-CCSNS
        # probe, before the LSAERR block ever ran. The transport
        # died four times mid-command-string, always inside one
        # slow read -- so the decision-critical reads go first
        # (same survival logic round 38 used for the probes).
        # `.reload /user` must stay before LSAERR: the
        # `lsasrv+0x177c40/48` addresses need lsasrv's symbols
        # loaded (r34: without it, 14 `Couldn't resolve error`
        # lines in smss context).
        '.reload /user'
        '.echo *** LSAERR ***'
        '.catch { ? dwo(lsasrv+0x177c48) }'
        '.catch { ? poi(lsasrv+0x177c40) }'
    )
    for ($entryIndex = 0; $entryIndex -le 4; $entryIndex++) {
        $statusOffset = '0x{0:x}' -f ($entryIndex * 0x10)
        $messageOffset = '0x{0:x}' -f ($entryIndex * 0x10 + 0x8)
        $ntTerminateFragments += ".echo *** LSAERR $entryIndex ***"
        $ntTerminateFragments += ".catch { ? poi(poi(lsasrv+0x177c40) + $statusOffset) }"
        $ntTerminateFragments += ".catch { du poi(poi(lsasrv+0x177c40) + $messageOffset) }"
    }
    $ntTerminateFragments += '.echo *** LSAERR LAST ***'
    $ntTerminateFragments += '.catch { ? poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10)) }'
    $ntTerminateFragments += '.catch { du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8)) }'
    # Round 44: the registry probes move AFTER the LSAERR block
    # (supporting evidence, already proven 3/3 in r43) and shrink
    # from six to four. MININT-CCSNS is deleted: three rounds of
    # "Could not find key", ruled not-trustworthy in r39
    # (`!reg querykey` does not follow the CurrentControlSet
    # symlink) -- and it is the probe that killed r43's third
    # hit (transport lost mid-traversal). MININT-FINDKCB is
    # deleted: three rounds of "Sorry" only, zero output. The
    # four that stay: MININT-NS (live MiniNT proof),
    # MININT-POSNS (positive control), MININT-SELECTNS (live
    # Select), MININT-HIVELIST (registry reachability).
    $ntTerminateFragments += '.echo *** MININT-NS ***'
    $ntTerminateFragments += '.catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT}'
    $ntTerminateFragments += '.echo *** MININT-POSNS ***'
    $ntTerminateFragments += '.catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\CrashControl}'
    $ntTerminateFragments += '.echo *** MININT-SELECTNS ***'
    $ntTerminateFragments += '.catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\Select}'
    $ntTerminateFragments += '.echo *** MININT-HIVELIST ***'
    $ntTerminateFragments += '.catch { !reg hivelist }'
    $ntTerminateFragments += 'g'
    $ntTerminateCommand = 'bu nt!NtTerminateProcess "' + ($ntTerminateFragments -join '; ') + '"'
    $initLines = @(
        '.echo *** KD-INIT START ***'
        'bu nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; ? @rcx; ? @rdx; ? @r8; ? @r9; ? poi(@rsp+0x20); du poi(@r8+8); du poi(@r9+8); g"'
        'bu nt!NtShutdownSystem ".echo *** NTSHUTDOWNSYSTEM HIT ***; k; r; .reload /user; k; !thread; !peb; !process 0 0; g"'
        'bu nt!HalpPowerWriteResetCommand ".echo *** HALPPOWERWRITERESETCOMMAND HIT ***; k; r; g"'
        'bu nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; g"'
        $ntTerminateCommand
        # Round 46: the NtLoadKey entry breakpoint records the file
        # name and the key name, prints `!thread` so the calling
        # process is visible (r43: two hits, different addresses,
        # caller never printed) -- and now also arms a live
        # one-shot return breakpoint (r46-diag/mechanism-note.md
        # §2). After `.reload /user` it sets `bp /1
        # kernelbase+0xb704d "<RET command>"`, reading @rax
        # (RegLoadKeyW's NTSTATUS) when the helper returns. `bp`
        # evaluates the address immediately -- unlike the deleted
        # static `bu`, which could never resolve -- and `/1`
        # deletes it after the first hit, so each entry hit
        # re-arms its own return breakpoint. No `/p`: KernelBase
        # is a KnownDll, one absolute address serves wininit and
        # lsass (r45 kd.log: both hits' stacks show 0x8476704d,
        # and the module table lists KERNELBASE.dll at
        # 7ffd846b0000; 0x846b0000 + 0xb704d = 0x8476704d). The
        # address is evaluated live at hit time (ASLR
        # re-randomises the base every boot, so r45's value must
        # not be baked in). The RET command is minimal (echo,
        # `? @rax`, `!thread`, `g`) and needs no reload; the
        # `bp` and both RET reads are `.catch`-guarded (round
        # 29: a failed command must never swallow the trailing
        # `g`). The inner command string is escaped `\"...\"`
        # (kd parses `bu "..."` with C-style escapes, round 36).
        # Round 47: three path probes before the reload
        # (r47-diag/mechanism-note.md §3). r46 fixed the
        # verdict at C (RegLoadKeyW fails 0xC000003A) but the
        # file exists in the image, so the next question is
        # which segment of `\??\X:\MICPE\system32\config\software`
        # is missing at runtime. `!object \??\X:` says whether
        # the X: drive letter is in the DOS namespace;
        # `!object \SystemRoot` says which device the live
        # SOFTWARE hive loaded from (compare with X:'s target);
        # `? poi(@rcx+0x08)` reads the TargetKey
        # OBJECT_ATTRIBUTES RootDirectory handle (non-zero
        # closes candidate (c), zero reopens it). All three are
        # `.catch`-guarded and run before `.reload /user`
        # (the slowest step -- the decisive reads print even
        # if the transport dies in the reload). Backslashes are
        # doubled in the source (round 36: kd unescapes `\\`
        # to `\`), so the file carries `\\??\\X:` and
        # `\\SystemRoot`. (b) and (c) are answered offline in
        # the r47 note: the TargetOS read-back reads PE-SOFT
        # (the staged SOFTWARE hive), not PE-SYS; and the
        # KernelBase helper builds TargetKey with RootDirectory
        # = the real HKLM handle (disassembly of r162's
        # KernelBase.dll).
        # Round 48: the SYSROOT probe is deleted and replaced
        # by a DOSDIR probe (r48-diag/mechanism-note.md §2).
        # r47 split the (a1) reading: XDRIVE said `Object ??\X:
        # not found` but SYSROOT said `Object SystemRoot not
        # found` too, and the judgment table had no row for a
        # missing SystemRoot -- so it is unknown whether X: is
        # really absent or `!object` cannot see symlinks at
        # this point. `!object \??` does not resolve any single
        # symlink name: it opens the DOS namespace directory
        # itself and lists its contents, so X:'s presence is
        # read off the list. SYSROOT proved non-discriminating
        # (same "not found" shape as XDRIVE) and is deleted
        # rather than kept as a second non-answer. The RET
        # command drops its `!thread` (the entry `!thread`
        # already named the caller; r45/r46: all four RET hits'
        # `!thread` matched their entry process) -- the ~20
        # saved lines pay for the DOSDIR listing, so the entry
        # command's total output is no larger than round 47's.
        # The `bp /1` mechanism itself is untouched.
        # Round 49: the DOSDIR probe is deleted and replaced
        # by two `dt` probes (r49-diag/mechanism-note.md §2).
        # r48 proved DOSDIR fails as a method: `!object \??`
        # cannot resolve even the `\??` directory object itself
        # at the NtLoadKey entry, so another `!object` path
        # probe would repeat the same failure in a new shape.
        # The new probes resolve no path: they read the calling
        # process's DeviceMap with `dt nt!_DEVICE_MAP` -- DEVMAP
        # reads DriveMap (bit 23 = X: assigned; X is drive
        # letter 23, A=0) and DEVDIR reads DosDevicesDirectory
        # (the directory object address, or 0). The DeviceMap
        # address comes from the EPROCESS: `poi(@$proc+0x588)`
        # is the EX_FAST_REF value (_EPROCESS.DeviceMap = 0x588,
        # verified offline from the target kernel's
        # ntkrnlmp.pdb, GUID
        # 4738AC02284CCC451E86A727E513D1131; the PDB's
        # _KTHREAD.Teb = 0xF0 matches round 30's live-verified
        # offset, so the layout is trusted), masked with
        # `& 0xfffffffffffffff0` to clear the low RefCnt bits.
        # XDRIVE stays (the direct read, for the DriveMap
        # cross-check) and TGTROOT stays ((c) re-check). The RET
        # command is untouched (the round 48 slimming stays).
        # Round 50: the four probes are REORDERED, not deleted
        # (r50-diag/mechanism-note.md §2). r49 died in the first
        # probe (wininit XDRIVE), so the DeviceMap reads -- the
        # (a1) answer -- sat behind the suspected killer and never
        # printed. The probe set and the output volume are
        # unchanged (same four probes, same .catch count): only
        # the order changes, so the experiment isolates the
        # command, not the volume. DEVMAP+DEVDIR move to first
        # place (right after `!thread`), TGTROOT stays third,
        # XDRIVE moves to last among the probes (after TGTROOT,
        # before `.reload /user`). XDRIVE is NOT deleted this
        # round: deleting it would conflate "removed `!object`"
        # with "shortened the command" and destroy the
        # attribution -- if the death follows `!object` to its
        # new last place, that is the evidence; if it follows
        # the first position instead, `!object` is exonerated.
        # Probe splitting (`.if` / dual breakpoint) is NOT done:
        # `.if` cannot be validated locally (MockKd never
        # executes breakpoint command strings) and the reorder
        # already banks the (a1) answer before the suspected
        # killer runs (r49 §5.2 reasons still hold).
        # The register map is corrected (r42, live-confirmed in
        # r43): NtLoadKey takes only two POBJECT_ATTRIBUTES
        # (TargetKey in rcx, SourceFile in rdx); r40's `du
        # poi(@r8+8)` read a nonexistent third parameter and
        # failed with Memory access error in r41. Entry reads
        # the file name (rdx, should read
        # `\??\X:\MICPE\system32\config\software`) and the key
        # name (rcx, should read TargetSoftware). No `.if`.
        # Round 44 DELETES the static `bu KernelBase+0xb704d`
        # return breakpoint (r44-diag/mechanism-note.md §1). r43
        # proved it never resolves in a kernel kdnet session:
        # `bl` showed it `u`, and the log carried 189 `Unable
        # to resolve unqualified symbol` lines. KernelBase.dll
        # is user-mode, not in the kernel debugger's module
        # table, and user-mode module load events never reach
        # the debugger (r22-r30) -- so a module-relative `bu`
        # has no event that can ever resolve it. The offset
        # itself was right (0xb704d, verified by disassembly of
        # r162's KernelBase.dll: the call at 0xb7046 is `48 ff
        # 15 ...`, 7 bytes, return address 0xb7046+7; the next
        # real instruction is `mov %eax,%ebx`, so @rax still
        # holds the NTSTATUS there); the parse timing was the
        # failure, not the offset. Do not re-add a module-
        # relative `bu` on a user-mode DLL as the sole RET
        # source -- round 46 reads the return with a live `bp`
        # instead.
        'bu nt!NtLoadKey ".echo *** NTLOADKEY ***; !thread; .echo *** NTLOADKEY DEVMAP ***; .catch { dt nt!_DEVICE_MAP (poi(@$proc+0x588) & 0xfffffffffffffff0) DriveMap }; .echo *** NTLOADKEY DEVDIR ***; .catch { dt nt!_DEVICE_MAP (poi(@$proc+0x588) & 0xfffffffffffffff0) DosDevicesDirectory }; .echo *** NTLOADKEY TGTROOT ***; .catch { ? poi(@rcx+0x08) }; .echo *** NTLOADKEY XDRIVE ***; .catch { !object \\??\\X: }; .reload /user; .catch { bp /1 kernelbase+0xb704d \".echo *** NTLOADKEY RET ***; .catch { ? @rax }; g\" }; .catch { du poi(poi(@rdx+0x10)+8) }; .catch { du poi(poi(@rcx+0x10)+8) }; g"'
        'bl'
        '.echo *** KD-INIT BU ISSUED ***'
        'g'
        '.echo *** KD-INIT G ISSUED ***'
    )
    $initLines | Set-Content -LiteralPath $InitScriptPath -Encoding ASCII
}

function Get-CleanKdArgList {
    # Round 27: builds the exact cdb/kd argv for one launch variant.
    # Pure function (no process, no network): the probe and the real
    # session share it, so a variant that survives the probe is
    # launched verbatim against QEMU. Every variant is a single
    # variable change from 'baseline' (the round 26 command line), so
    # the first surviving variant identifies the trigger. Variants:
    # baseline | baud | nosymbols | nologo | inline-c | noc. ('kd' is
    # not an argv variant: it is the same argv with kd.exe as the
    # binary, selected by the caller.) 'noc' drops -c entirely and is
    # probe-only: without -c nothing issues `g`, so the guest would
    # halt at the initial breakpoint. Round 33: the -k connect string
    # is back to TCP ('com:ipport=50001, port=127.0.0.1') -- the
    # round 31-32 pipe experiment is over (round 32: the pipe
    # connected but the transport dropped the same way, and the
    # control QEMU died again). The 'baud' variant is back with it:
    # a baud rate is meaningless on a pipe but real on TCP.
    # Round 34: a second transport, kdnet. -Transport 'kdnet'
    # builds '-k net:port=<KdPort>,key=<KdNetKey>' instead of the
    # com: string: kd.exe listens on that UDP port and the guest's
    # kdnet sends OFFER packets to it (hostip is a BCD-side setting,
    # not part of the host connect string -- the target sends the
    # OFFER every 3 s once hostip is set, so no target= is needed).
    # 'baud' is ignored for kdnet (a baud rate is meaningless on
    # UDP). The probe never calls this with kdnet (no fake kdnet
    # peer exists); only the real session does.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $KdPort,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [Parameter(Mandatory = $true)]
        [string] $KdLogPath,

        [Parameter(Mandatory = $true)]
        [string] $InitScriptPath,

        [ValidateSet('baseline', 'baud', 'nosymbols', 'nologo', 'inline-c', 'noc')]
        [string] $Variant = 'baseline',

        [ValidateSet('serial', 'kdnet')]
        [string] $Transport = 'serial',

        [string] $KdNetKey = '1.2.3.4',

        # Round 20 (seed rerun 20): break into the target at
        # connect time (see the body -- -bonc and -d). Opt-in: the
        # round 34 eight-element kdnet argv and the serial probe
        # argv are unchanged unless the caller asks.
        [switch] $BreakOnConnect
    )
    $symPath = ('SRV*{0}\kd-symbols*https://msdl.microsoft.com/download/symbols' -f $WorkDir)
    $args = [System.Collections.Generic.List[string]]::new()
    $args.Add('-k')
    if ($Transport -eq 'kdnet') {
        $com = ('net:port={0},key={1}' -f $KdPort, $KdNetKey)
    }
    else {
        $com = ('com:ipport={0},port=127.0.0.1' -f $KdPort)
        if ($Variant -eq 'baud') { $com += ',baud=115200' }
    }
    $args.Add($com)
    if ($BreakOnConnect) {
        # Round 20 (seed rerun 20): -bonc breaks into the target as
        # soon as the session begins; -d breaks as soon as a kernel
        # module is loaded (Microsoft Learn, KD Command-Line
        # Options). Either one gives the -c script its first
        # break-in, which kdnet on its own never delivers (r17-r19:
        # connect at uptime ~2.5 s, target keeps running, no
        # break-in, no markers -- the -c script only ever ran when
        # a bugcheck or a CI failure broke in later, r35/r36/r16
        # attempt 3). -b is documented as no longer supported, so
        # it is not used. Both flags are inert once the script has
        # run (the first break-in already happened); they sit after
        # the -k pair so the round 34 argv positions (argv[0] -k,
        # argv[1] connect string) do not move.
        $args.Add('-d')
        $args.Add('-bonc')
    }
    if ($Variant -ne 'nosymbols') {
        $args.Add('-y')
        $args.Add($symPath)
    }
    if ($Variant -ne 'nologo') {
        $args.Add('-logo')
        $args.Add($KdLogPath)
    }
    if ($Variant -ne 'noc') {
        $args.Add('-c')
        if ($Variant -eq 'inline-c') {
            $args.Add('bu nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; ? @rcx; ? @rdx; ? @r8; ? @r9; ? poi(@rsp+0x20); du poi(@r8+8); du poi(@r9+8); g"; g')
        }
        else {
            $args.Add(('$$><{0}' -f $InitScriptPath))
        }
    }
    return $args.ToArray()
}

function Get-CleanKdPath {
    # Round 27: kd.exe lives next to cdb.exe in the SDK Debuggers
    # directory. Returns $null when it is not there (the 'kd'
    # probe variant is then skipped, not failed).
    [CmdletBinding()]
    param(
        [string] $CdbPath
    )
    if (-not $CdbPath) { return $null }
    $dir = [System.IO.Path]::GetDirectoryName($CdbPath)
    if (-not $dir) { return $null }
    $kd = [System.IO.Path]::Combine($dir, 'kd.exe')
    if (Test-Path -LiteralPath $kd) { return $kd }
    return $null
}

function Get-CleanDebuggerVersion {
    # Round 27: file version of the debugger binary, for the log.
    # Round 26 never recorded WHICH cdb ran. Returns $null when the
    # file is missing or carries no version resource (never throws).
    [CmdletBinding()]
    param(
        [string] $Path
    )
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $info = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
        if ($null -ne $info -and $info.FileVersion) { return $info.FileVersion }
    }
    catch {}
    return $null
}

function Get-CleanSymchkPath {
    # Round 30: locates symchk.exe in the same SDK Debuggers
    # directory as cdb.exe (it ships with the debugger package), or
    # $null when cdb.exe is missing or symchk.exe is not next to it.
    # Pure lookup, never throws -- the pre-stage degrades to a
    # warning without it.
    [CmdletBinding()]
    param(
        [string] $CdbPath
    )
    if (-not $CdbPath) { return $null }
    $dir = Split-Path -Parent $CdbPath
    if (-not $dir) { return $null }
    $symchk = Join-Path $dir 'symchk.exe'
    if (Test-Path -LiteralPath $symchk -PathType Leaf) { return $symchk }
    return $null
}

function Get-CleanWimlibPath {
    # Round 30: locates wimlib-imagex (choco install, on PATH in CI)
    # or $null when it is not installed. Never throws.
    [CmdletBinding()]
    param()
    foreach ($name in @('wimlib-imagex.exe', 'wimlib-imagex')) {
        $found = (Get-Command $name -ErrorAction SilentlyContinue).Source
        if ($found) { return $found }
    }
    return $null
}

function Get-CleanCachedKernelPdb {
    # Round 32: returns the kernel PDB already in the local symbol
    # cache, or $null. The file is ntkrnlmp.pdb, NOT ntoskrnl.pdb:
    # symchk stores the PDB under the name recorded in the binary's
    # debug directory, and ntoskrnl.exe (multiprocessor kernel)
    # records ntkrnlmp.pdb (round 31: symchk exit 0, PDB Matched
    # TRUE, PdbFilename ...\kd-symbols\ntkrnlmp.pdb\...\ntkrnlmp.pdb
    # -- while the round 30 check looked for ntoskrnl.pdb and
    # reported a false 'not cached'). ntoskrnl.pdb stays as a
    # fallback for a uniprocessor kernel image. Pure lookup, never
    # throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $CacheDir
    )
    if (-not (Test-Path -LiteralPath $CacheDir -PathType Container)) { return $null }
    foreach ($name in @('ntkrnlmp.pdb', 'ntoskrnl.pdb')) {
        $pdb = Get-ChildItem -LiteralPath $CacheDir -Filter $name -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $pdb) { return $pdb }
    }
    return $null
}

function Get-CleanCachedWininitPdb {
    # Round 22: returns the wininit PDB already in the local symbol
    # cache, or $null. The file is wininit.pdb: symchk stores it
    # under a GUID-named subfolder of wininit.pdb (the offline
    # resolution found GUID 3F925932-B174-FFA8-C402-D012C0574C8C
    # age 1 for this build's wininit.exe), so the search is
    # recursive; a flat copy beside the cache root (the pre-stage
    # fallback, see Invoke-CleanWininitSymbolPrestage) is found
    # the same way. Pure lookup, never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $CacheDir
    )
    if (-not (Test-Path -LiteralPath $CacheDir -PathType Container)) { return $null }
    $pdb = Get-ChildItem -LiteralPath $CacheDir -Filter 'wininit.pdb' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $pdb) { return $pdb }
    return $null
}

function Test-CleanSymbolCache {
    # Round 30: $true when the local symbol cache already holds the
    # kernel PDB (symchk stores it under a GUID-named subfolder, so
    # the check is recursive). Round 32: the file is ntkrnlmp.pdb
    # (see Get-CleanCachedKernelPdb). Pure predicate, never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $CacheDir
    )
    return ($null -ne (Get-CleanCachedKernelPdb -CacheDir $CacheDir))
}

function Test-CleanWininitSymbolCache {
    # Round 22: $true when the local symbol cache already holds
    # wininit.pdb (symchk stores it under a GUID-named subfolder
    # of wininit.pdb, so the check is recursive -- see
    # Get-CleanCachedWininitPdb). Pure predicate, never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $CacheDir
    )
    return ($null -ne (Get-CleanCachedWininitPdb -CacheDir $CacheDir))
}

function Get-CleanCachedLsassPdb {
    # Round 27: returns the lsass PDB already in the local symbol
    # cache, or $null. Same shape as Get-CleanCachedWininitPdb
    # (round 22): symchk stores lsass.pdb under a GUID-named
    # subfolder of lsass.pdb -- the offline resolution found GUID
    # 7BEED7B9-FDFA-544C-0B45-5A46ADE3DB4C age 1 for this build's
    # lsass.exe -- so the search is recursive; a flat copy beside
    # the cache root (the pre-stage fallback, see
    # Invoke-CleanLsassSymbolPrestage) is found the same way.
    # Pure lookup, never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $CacheDir
    )
    if (-not (Test-Path -LiteralPath $CacheDir -PathType Container)) { return $null }
    $pdb = Get-ChildItem -LiteralPath $CacheDir -Filter 'lsass.pdb' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $pdb) { return $pdb }
    return $null
}

function Test-CleanLsassSymbolCache {
    # Round 27: $true when the local symbol cache already holds
    # lsass.pdb (symchk stores it under a GUID-named subfolder of
    # lsass.pdb, so the check is recursive -- see
    # Get-CleanCachedLsassPdb). Same shape as
    # Test-CleanWininitSymbolCache (round 22). Pure predicate,
    # never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $CacheDir
    )
    return ($null -ne (Get-CleanCachedLsassPdb -CacheDir $CacheDir))
}

function Expand-CleanNtoskrnlFromWim {
    # Round 30: extracts \Windows\System32\ntoskrnl.exe from the
    # built boot.wim into $DestDir via wimlib-imagex and returns the
    # extracted path, or $null when wimlib is missing, the WIM is
    # missing, or the extract fails. Never throws -- the caller logs
    # the reason and continues without pre-staged symbols.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $BootWimPath,

        [Parameter(Mandatory = $true)]
        [string] $WimlibPath,

        [Parameter(Mandatory = $true)]
        [string] $DestDir,

        [int] $TimeoutSec = 60
    )
    if (-not (Test-Path -LiteralPath $BootWimPath -PathType Leaf)) {
        Write-Host ('symbol pre-stage: boot.wim not found at {0}' -f $BootWimPath)
        return $null
    }
    if (-not (Test-Path -LiteralPath $WimlibPath -PathType Leaf)) {
        Write-Host ('symbol pre-stage: wimlib-imagex not found at {0}' -f $WimlibPath)
        return $null
    }
    if (-not (Test-Path -LiteralPath $DestDir -PathType Container)) {
        New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
    }
    $outFile = Join-Path $DestDir 'wimlib-extract.out'
    $errFile = Join-Path $DestDir 'wimlib-extract.err'
    try {
        $proc = Invoke-CleanProcessToFile -FilePath $WimlibPath `
            -ArgumentList @('extract', $BootWimPath, '1', '\Windows\System32\ntoskrnl.exe', ('--dest-dir={0}' -f $DestDir)) `
            -OutFile $outFile -ErrFile $errFile -TimeoutSec $TimeoutSec
        if ($proc.ExitCode -ne 0) {
            Write-Host ('symbol pre-stage: wimlib-imagex extract exited {0} (see {1})' -f $proc.ExitCode, $errFile)
            return $null
        }
    }
    catch {
        Write-Host ('symbol pre-stage: wimlib-imagex extract failed: {0}' -f $_.Exception.Message)
        return $null
    }
    $ntoskrnl = Join-Path $DestDir 'ntoskrnl.exe'
    if (Test-Path -LiteralPath $ntoskrnl -PathType Leaf) { return $ntoskrnl }
    Write-Host ('symbol pre-stage: wimlib-imagex exited 0 but no ntoskrnl.exe appeared in {0}' -f $DestDir)
    return $null
}

function Expand-CleanWininitFromWim {
    # Round 22: extracts \Windows\System32\wininit.exe from the
    # built boot.wim into $DestDir via wimlib-imagex and returns the
    # extracted path, or $null when wimlib is missing, the WIM is
    # missing, or the extract fails. Same shape as
    # Expand-CleanNtoskrnlFromWim (round 30). Never throws -- the
    # caller logs the reason and continues without pre-staged
    # wininit symbols (the panic breakpoint then stays deferred
    # and the round keeps the round 21 behaviour).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $BootWimPath,

        [Parameter(Mandatory = $true)]
        [string] $WimlibPath,

        [Parameter(Mandatory = $true)]
        [string] $DestDir,

        [int] $TimeoutSec = 60
    )
    if (-not (Test-Path -LiteralPath $BootWimPath -PathType Leaf)) {
        Write-Host ('wininit symbol pre-stage: boot.wim not found at {0}' -f $BootWimPath)
        return $null
    }
    if (-not (Test-Path -LiteralPath $WimlibPath -PathType Leaf)) {
        Write-Host ('wininit symbol pre-stage: wimlib-imagex not found at {0}' -f $WimlibPath)
        return $null
    }
    if (-not (Test-Path -LiteralPath $DestDir -PathType Container)) {
        New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
    }
    $outFile = Join-Path $DestDir 'wimlib-extract.out'
    $errFile = Join-Path $DestDir 'wimlib-extract.err'
    try {
        $proc = Invoke-CleanProcessToFile -FilePath $WimlibPath `
            -ArgumentList @('extract', $BootWimPath, '1', '\Windows\System32\wininit.exe', ('--dest-dir={0}' -f $DestDir)) `
            -OutFile $outFile -ErrFile $errFile -TimeoutSec $TimeoutSec
        if ($proc.ExitCode -ne 0) {
            Write-Host ('wininit symbol pre-stage: wimlib-imagex extract exited {0} (see {1})' -f $proc.ExitCode, $errFile)
            return $null
        }
    }
    catch {
        Write-Host ('wininit symbol pre-stage: wimlib-imagex extract failed: {0}' -f $_.Exception.Message)
        return $null
    }
    $wininit = Join-Path $DestDir 'wininit.exe'
    if (Test-Path -LiteralPath $wininit -PathType Leaf) { return $wininit }
    Write-Host ('wininit symbol pre-stage: wimlib-imagex exited 0 but no wininit.exe appeared in {0}' -f $DestDir)
    return $null
}

function Expand-CleanLsassFromWim {
    # Round 27: extracts \Windows\System32\lsass.exe from the
    # built boot.wim into $DestDir via wimlib-imagex and returns
    # the extracted path, or $null when wimlib is missing, the WIM
    # is missing, or the extract fails. Same shape as
    # Expand-CleanWininitFromWim (round 22). Never throws -- the
    # caller logs the reason and continues without pre-staged
    # lsass symbols (the exit stack's user-mode frames then stay
    # unresolved and the round keeps the round 26 behaviour).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $BootWimPath,

        [Parameter(Mandatory = $true)]
        [string] $WimlibPath,

        [Parameter(Mandatory = $true)]
        [string] $DestDir,

        [int] $TimeoutSec = 60
    )
    if (-not (Test-Path -LiteralPath $BootWimPath -PathType Leaf)) {
        Write-Host ('lsass symbol pre-stage: boot.wim not found at {0}' -f $BootWimPath)
        return $null
    }
    if (-not (Test-Path -LiteralPath $WimlibPath -PathType Leaf)) {
        Write-Host ('lsass symbol pre-stage: wimlib-imagex not found at {0}' -f $WimlibPath)
        return $null
    }
    if (-not (Test-Path -LiteralPath $DestDir -PathType Container)) {
        New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
    }
    $outFile = Join-Path $DestDir 'wimlib-extract.out'
    $errFile = Join-Path $DestDir 'wimlib-extract.err'
    try {
        $proc = Invoke-CleanProcessToFile -FilePath $WimlibPath `
            -ArgumentList @('extract', $BootWimPath, '1', '\Windows\System32\lsass.exe', ('--dest-dir={0}' -f $DestDir)) `
            -OutFile $outFile -ErrFile $errFile -TimeoutSec $TimeoutSec
        if ($proc.ExitCode -ne 0) {
            Write-Host ('lsass symbol pre-stage: wimlib-imagex extract exited {0} (see {1})' -f $proc.ExitCode, $errFile)
            return $null
        }
    }
    catch {
        Write-Host ('lsass symbol pre-stage: wimlib-imagex extract failed: {0}' -f $_.Exception.Message)
        return $null
    }
    $lsass = Join-Path $DestDir 'lsass.exe'
    if (Test-Path -LiteralPath $lsass -PathType Leaf) { return $lsass }
    Write-Host ('lsass symbol pre-stage: wimlib-imagex exited 0 but no lsass.exe appeared in {0}' -f $DestDir)
    return $null
}

function Invoke-CleanSymbolPrestage {
    # Round 30: warms the local symbol cache with the ntoskrnl PDB
    # BEFORE the KD session starts, so the `bu nt!KeBugCheckEx`
    # breakpoint resolves from disk instead of stalling on a live
    # msdl download. Evidence: the round 29 micpe-kd.log ends with
    # 'DBGHELP: Timeout to store: ...\kd-symbols*https://msdl...'
    # and the transport dropped right after the connection, before
    # the init script printed anything. The real session keeps its
    # round 26 SRV* symbol path unchanged (same argv, same cache
    # directory) -- a warm cache simply means the download never
    # happens. Steps: (1) skip when already cached; (2) extract
    # ntoskrnl.exe from boot.wim; (3) symchk /v it against the SRV*
    # store; (4) verify the PDB landed in the cache. Best-effort:
    # any step may fail and the run continues with the round 29
    # behaviour; the summary file (micpe-symbol-prestage.txt) always
    # records the outcome so the check round can see whether the
    # cache was warm. Returns @{ Success; Reason; PdbPath; CacheDir;
    # SummaryPath }. Never throws.
    [CmdletBinding()]
    param(
        [string] $BootWimPath,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [string] $SymchkPath,

        [string] $WimlibPath,

        [int] $TimeoutSec = 120
    )
    $cacheDir = Join-Path $WorkDir 'kd-symbols'
    $summaryPath = Join-Path $WorkDir 'micpe-symbol-prestage.txt'
    $finish = {
        param($success, $reason, $pdbPath, $details)
        $summary = [System.Collections.Generic.List[string]]::new()
        $summary.Add('symbol pre-stage (round 34: ntkrnlmp.pdb into the local KD symbol cache)')
        $summary.Add(('outcome: {0}' -f $(if ($success) { 'cached' } else { 'not cached' })))
        $summary.Add(('reason: {0}' -f $reason))
        $summary.Add(('cache: {0}' -f $cacheDir))
        $summary.Add(('kernel pdb: {0}' -f $(if ($pdbPath) { $pdbPath } else { 'none' })))
        # Round 31: the symchk diagnostics (command line, exit
        # code, input size, output tails). Round 30 reported only
        # 'exited 0 but no PDB' with no evidence of what symchk
        # actually did; the next check round needs these lines to
        # tell a wrong path from a wrong cache directory from a
        # silent no-op. Only the symchk branches pass $details.
        if ($null -ne $details -and $details.Count -gt 0) {
            $summary.Add('--- symchk diagnostics (round 34) ---')
            foreach ($d in $details) { $summary.Add($d) }
        }
        $summary | Set-Content -LiteralPath $summaryPath -Encoding ASCII
        return [pscustomobject]@{
            Success = $success; Reason = $reason; PdbPath = $pdbPath
            CacheDir = $cacheDir; SummaryPath = $summaryPath
        }
    }
    try {
        if (Test-CleanSymbolCache -CacheDir $cacheDir) {
            $pdb = Get-CleanCachedKernelPdb -CacheDir $cacheDir
            $pdbPath = if ($pdb) { $pdb.FullName } else { $null }
            return (& $finish $true 'kernel PDB already in the local cache (no download needed)' $pdbPath)
        }
        if (-not $BootWimPath -or -not (Test-Path -LiteralPath $BootWimPath -PathType Leaf)) {
            return (& $finish $false 'no boot.wim path (pre-stage skipped; the session keeps the SRV* symbol path)' $null)
        }
        $symchk = $SymchkPath
        if (-not $symchk) {
            $cdb = Get-CleanCdbPath
            $symchk = Get-CleanSymchkPath -CdbPath $cdb
        }
        if (-not $symchk) {
            return (& $finish $false 'symchk.exe not found (no Windows SDK Debuggers next to cdb.exe)' $null)
        }
        $wimlib = $WimlibPath
        if (-not $wimlib) { $wimlib = Get-CleanWimlibPath }
        if (-not $wimlib) {
            return (& $finish $false 'wimlib-imagex not found (cannot extract ntoskrnl.exe from boot.wim)' $null)
        }
        $extractDir = Join-Path $WorkDir 'kd-symbol-prestage'
        $ntoskrnl = Expand-CleanNtoskrnlFromWim -BootWimPath $BootWimPath -WimlibPath $wimlib -DestDir $extractDir -TimeoutSec 60
        if (-not $ntoskrnl) {
            return (& $finish $false 'could not extract ntoskrnl.exe from boot.wim (see wimlib-extract.err in kd-symbol-prestage)' $null)
        }
        # Round 31: the extracted file's size, for the diagnostics
        # below (a 0-byte or truncated extract explains a symchk
        # that exits 0 without producing a PDB).
        $ntoskrnlBytes = (Get-Item -LiteralPath $ntoskrnl -ErrorAction SilentlyContinue).Length
        $symPath = ('SRV*{0}*https://msdl.microsoft.com/download/symbols' -f $cacheDir)
        $outFile = Join-Path $WorkDir 'micpe-symbol-prestage-symchk.out'
        $errFile = Join-Path $WorkDir 'micpe-symbol-prestage-symchk.err'
        $proc = $null
        try {
            $proc = Invoke-CleanProcessToFile -FilePath $symchk `
                -ArgumentList @('/v', $ntoskrnl, '/s', $symPath) `
                -OutFile $outFile -ErrFile $errFile -TimeoutSec $TimeoutSec
        }
        catch {
            return (& $finish $false ('symchk failed to run (timeout {0} s or launch error: {1})' -f $TimeoutSec, $_.Exception.Message) $null)
        }
        # Round 31: record what symchk actually did before judging
        # the result. The summary file is the only evidence the
        # check round gets (the .out/.err files are not uploaded),
        # so the command line, exit code, input size and both
        # output tails go here.
        $symchkDetails = [System.Collections.Generic.List[string]]::new()
        $symchkDetails.Add(('symchk command: {0} /v {1} /s {2}' -f $symchk, $ntoskrnl, $symPath))
        $symchkDetails.Add(('symchk exit code: {0}' -f $proc.ExitCode))
        $symchkDetails.Add(('ntoskrnl.exe bytes: {0}' -f $(if ($null -ne $ntoskrnlBytes) { $ntoskrnlBytes } else { 'unknown' })))
        $outTail = @()
        if (Test-Path -LiteralPath $outFile) { $outTail = @(Get-Content -LiteralPath $outFile -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 30) }
        $symchkDetails.Add(('symchk stdout (last {0} non-empty lines):' -f $outTail.Count))
        if ($outTail.Count -gt 0) { foreach ($t in $outTail) { $symchkDetails.Add(('  {0}' -f $t)) } } else { $symchkDetails.Add('  (empty)') }
        $errTail = @()
        if (Test-Path -LiteralPath $errFile) { $errTail = @(Get-Content -LiteralPath $errFile -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 30) }
        $symchkDetails.Add(('symchk stderr (last {0} non-empty lines):' -f $errTail.Count))
        if ($errTail.Count -gt 0) { foreach ($t in $errTail) { $symchkDetails.Add(('  {0}' -f $t)) } } else { $symchkDetails.Add('  (empty)') }
        if ($proc.ExitCode -ne 0) {
            return (& $finish $false ('symchk exited {0} (see micpe-symbol-prestage-symchk.err)' -f $proc.ExitCode) $null $symchkDetails)
        }
        if (Test-CleanSymbolCache -CacheDir $cacheDir) {
            $pdb = Get-CleanCachedKernelPdb -CacheDir $cacheDir
            $pdbPath = if ($pdb) { $pdb.FullName } else { $null }
            return (& $finish $true 'symchk fetched the kernel PDB (ntkrnlmp.pdb) into the local cache (the KD session will not download it live)' $pdbPath $symchkDetails)
        }
        return (& $finish $false 'symchk exited 0 but no ntkrnlmp.pdb/ntoskrnl.pdb appeared in the cache' $null $symchkDetails)
    }
    catch {
        try { return (& $finish $false ('pre-stage aborted: {0}' -f $_.Exception.Message) $null) } catch {}
        return [pscustomobject]@{
            Success = $false; Reason = ('pre-stage aborted: {0}' -f $_.Exception.Message); PdbPath = $null
            CacheDir = $cacheDir; SummaryPath = $summaryPath
        }
    }
    finally {
        # The extracted ntoskrnl.exe is a scratch copy; the cache
        # holds the PDB. Best-effort cleanup, never throws.
        try {
            $extractDir = Join-Path $WorkDir 'kd-symbol-prestage'
            if (Test-Path -LiteralPath $extractDir -PathType Container) {
                Remove-Item -LiteralPath $extractDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        catch {}
    }
}

function Invoke-CleanWininitSymbolPrestage {
    # Round 22: warms the SAME local symbol cache with wininit.pdb
    # BEFORE the KD session starts, so the `bu
    # wininit!InitiatePanicSystemShutdown` breakpoint resolves from
    # disk instead of staying deferred forever. wininit.exe exports
    # NOTHING, so without its PDB the name cannot resolve at all --
    # the offline resolution (wininit.pdb GUID
    # 3F925932-B174-FFA8-C402-D012C0574C8C age 1, from the Microsoft
    # Symbol Server) is what named the round 21 caller, and the
    # same PDB must be in the cache for the live session. Steps:
    # (1) skip when already cached; (2) extract wininit.exe from
    # boot.wim; (3) symchk /v it against the SRV* store; (4)
    # verify the PDB landed in the cache -- or, failing that, copy
    # a wininit.pdb that turned up beside the extracted binary
    # into the cache (a symchk that writes next to its input
    # instead of into the store; the real symchk never does this,
    # so the copy is a fallback for the warm-check only and KD's
    # own lookup still uses the GUID subfolder). Best-effort: any
    # step may fail and the run continues with the round 21
    # behaviour; the summary section is APPENDED to the same
    # micpe-symbol-prestage.txt the kernel pre-stage writes, so
    # the check round sees both outcomes. Returns @{ Success;
    # Reason; PdbPath; CacheDir; SummaryPath }. Never throws.
    [CmdletBinding()]
    param(
        [string] $BootWimPath,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [string] $SymchkPath,

        [string] $WimlibPath,

        [int] $TimeoutSec = 120
    )
    $cacheDir = Join-Path $WorkDir 'kd-symbols'
    $summaryPath = Join-Path $WorkDir 'micpe-symbol-prestage.txt'
    $finish = {
        param($success, $reason, $pdbPath, $details)
        $summary = [System.Collections.Generic.List[string]]::new()
        $summary.Add('=== wininit symbol pre-stage (round 22) ===')
        $summary.Add(('wininit outcome: {0}' -f $(if ($success) { 'cached' } else { 'not cached' })))
        $summary.Add(('wininit reason: {0}' -f $reason))
        $summary.Add(('wininit cache: {0}' -f $cacheDir))
        $summary.Add(('wininit pdb: {0}' -f $(if ($pdbPath) { $pdbPath } else { 'none' })))
        if ($null -ne $details -and $details.Count -gt 0) {
            $summary.Add('--- wininit symchk diagnostics (round 22) ---')
            foreach ($d in $details) { $summary.Add($d) }
        }
        $summary | Add-Content -LiteralPath $summaryPath -Encoding ASCII
        return [pscustomobject]@{
            Success = $success; Reason = $reason; PdbPath = $pdbPath
            CacheDir = $cacheDir; SummaryPath = $summaryPath
        }
    }
    try {
        if (Test-CleanWininitSymbolCache -CacheDir $cacheDir) {
            $pdb = Get-CleanCachedWininitPdb -CacheDir $cacheDir
            $pdbPath = if ($pdb) { $pdb.FullName } else { $null }
            return (& $finish $true 'wininit PDB already in the local cache (no download needed)' $pdbPath)
        }
        if (-not $BootWimPath -or -not (Test-Path -LiteralPath $BootWimPath -PathType Leaf)) {
            return (& $finish $false 'no boot.wim path (pre-stage skipped; the panic breakpoint stays deferred)' $null)
        }
        $symchk = $SymchkPath
        if (-not $symchk) {
            $cdb = Get-CleanCdbPath
            $symchk = Get-CleanSymchkPath -CdbPath $cdb
        }
        if (-not $symchk) {
            return (& $finish $false 'symchk.exe not found (no Windows SDK Debuggers next to cdb.exe)' $null)
        }
        $wimlib = $WimlibPath
        if (-not $wimlib) { $wimlib = Get-CleanWimlibPath }
        if (-not $wimlib) {
            return (& $finish $false 'wimlib-imagex not found (cannot extract wininit.exe from boot.wim)' $null)
        }
        $extractDir = Join-Path $WorkDir 'kd-symbol-prestage-wininit'
        $wininit = Expand-CleanWininitFromWim -BootWimPath $BootWimPath -WimlibPath $wimlib -DestDir $extractDir -TimeoutSec 60
        if (-not $wininit) {
            return (& $finish $false 'could not extract wininit.exe from boot.wim (see wimlib-extract.err in kd-symbol-prestage-wininit)' $null)
        }
        $wininitBytes = (Get-Item -LiteralPath $wininit -ErrorAction SilentlyContinue).Length
        $symPath = ('SRV*{0}*https://msdl.microsoft.com/download/symbols' -f $cacheDir)
        $outFile = Join-Path $WorkDir 'micpe-symbol-prestage-wininit-symchk.out'
        $errFile = Join-Path $WorkDir 'micpe-symbol-prestage-wininit-symchk.err'
        $proc = $null
        try {
            $proc = Invoke-CleanProcessToFile -FilePath $symchk `
                -ArgumentList @('/v', $wininit, '/s', $symPath) `
                -OutFile $outFile -ErrFile $errFile -TimeoutSec $TimeoutSec
        }
        catch {
            return (& $finish $false ('symchk failed to run (timeout {0} s or launch error: {1})' -f $TimeoutSec, $_.Exception.Message) $null)
        }
        $symchkDetails = [System.Collections.Generic.List[string]]::new()
        $symchkDetails.Add(('symchk command: {0} /v {1} /s {2}' -f $symchk, $wininit, $symPath))
        $symchkDetails.Add(('symchk exit code: {0}' -f $proc.ExitCode))
        $symchkDetails.Add(('wininit.exe bytes: {0}' -f $(if ($null -ne $wininitBytes) { $wininitBytes } else { 'unknown' })))
        $outTail = @()
        if (Test-Path -LiteralPath $outFile) { $outTail = @(Get-Content -LiteralPath $outFile -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 30) }
        $symchkDetails.Add(('symchk stdout (last {0} non-empty lines):' -f $outTail.Count))
        if ($outTail.Count -gt 0) { foreach ($t in $outTail) { $symchkDetails.Add(('  {0}' -f $t)) } } else { $symchkDetails.Add('  (empty)') }
        $errTail = @()
        if (Test-Path -LiteralPath $errFile) { $errTail = @(Get-Content -LiteralPath $errFile -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 30) }
        $symchkDetails.Add(('symchk stderr (last {0} non-empty lines):' -f $errTail.Count))
        if ($errTail.Count -gt 0) { foreach ($t in $errTail) { $symchkDetails.Add(('  {0}' -f $t)) } } else { $symchkDetails.Add('  (empty)') }
        if ($proc.ExitCode -ne 0) {
            return (& $finish $false ('symchk exited {0} (see micpe-symbol-prestage-wininit-symchk.err)' -f $proc.ExitCode) $null $symchkDetails)
        }
        if (Test-CleanWininitSymbolCache -CacheDir $cacheDir) {
            $pdb = Get-CleanCachedWininitPdb -CacheDir $cacheDir
            $pdbPath = if ($pdb) { $pdb.FullName } else { $null }
            return (& $finish $true 'symchk fetched wininit.pdb into the local cache (the KD session will not download it live)' $pdbPath $symchkDetails)
        }
        # symchk exited 0 but the cache is still cold: a PDB beside
        # the input binary (not in the store) is the only other
        # place it can be. Copy it into the cache so the warm-check
        # -- and a second pre-stage call -- see it; KD's own lookup
        # still needs the GUID subfolder, so this is a fallback,
        # not a substitute for a real store download.
        $besideExe = Join-Path (Split-Path $wininit -Parent) 'wininit.pdb'
        if (Test-Path -LiteralPath $besideExe -PathType Leaf) {
            try {
                $flatDir = Join-Path $cacheDir 'wininit.pdb'
                if (-not (Test-Path -LiteralPath $flatDir -PathType Container)) {
                    New-Item -ItemType Directory -Path $flatDir -Force | Out-Null
                }
                Copy-Item -LiteralPath $besideExe -Destination (Join-Path $flatDir 'wininit.pdb') -Force
                $symchkDetails.Add(('wininit.pdb copied from beside the binary into the cache (flat copy, no GUID subfolder): {0}' -f $besideExe))
            }
            catch {
                $symchkDetails.Add(('wininit.pdb copy into the cache failed: {0}' -f $_.Exception.Message))
            }
        }
        if (Test-CleanWininitSymbolCache -CacheDir $cacheDir) {
            $pdb = Get-CleanCachedWininitPdb -CacheDir $cacheDir
            $pdbPath = if ($pdb) { $pdb.FullName } else { $null }
            return (& $finish $true 'wininit.pdb found beside the binary and copied into the local cache' $pdbPath $symchkDetails)
        }
        return (& $finish $false 'symchk exited 0 but no wininit.pdb appeared in the cache' $null $symchkDetails)
    }
    catch {
        try { return (& $finish $false ('pre-stage aborted: {0}' -f $_.Exception.Message) $null) } catch {}
        return [pscustomobject]@{
            Success = $false; Reason = ('pre-stage aborted: {0}' -f $_.Exception.Message); PdbPath = $null
            CacheDir = $cacheDir; SummaryPath = $summaryPath
        }
    }
    finally {
        # The extracted wininit.exe is a scratch copy; the cache
        # holds the PDB. Best-effort cleanup, never throws.
        try {
            $extractDir = Join-Path $WorkDir 'kd-symbol-prestage-wininit'
            if (Test-Path -LiteralPath $extractDir -PathType Container) {
                Remove-Item -LiteralPath $extractDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        catch {}
    }
}

function Invoke-CleanLsassSymbolPrestage {
    # Round 27: warms the SAME local symbol cache with lsass.pdb
    # BEFORE the KD session starts, so the `.reload /user; k` at
    # the PspExitProcess hit resolves the lsass-internal caller
    # from disk instead of stalling on a live msdl download.
    # Same shape as Invoke-CleanWininitSymbolPrestage (round 22):
    # (1) skip when already cached; (2) extract lsass.exe from
    # boot.wim; (3) symchk /v it against the SRV* store; (4)
    # verify the PDB landed in the cache -- or, failing that, copy
    # a lsass.pdb that turned up beside the extracted binary
    # into the cache (same fallback as wininit). The offline
    # resolution (lsass.pdb GUID 7BEED7B9-FDFA-544C-0B45-
    # 5A46ADE3DB4C age 1, from the Microsoft Symbol Server) is
    # what named the round 26 exit frames
    # (ntdll!RtlExitUserProcess+0xb8, ntdll!NtTerminateProcess
    # +0x14), and the same PDB must be in the cache for the live
    # session to name the frame above them. Best-effort: any step
    # may fail and the run continues with the round 26 behaviour;
    # the summary section is APPENDED to the same
    # micpe-symbol-prestage.txt the kernel and wininit
    # pre-stages write, so the check round sees all three
    # outcomes. Returns @{ Success; Reason; PdbPath; CacheDir;
    # SummaryPath }. Never throws.
    [CmdletBinding()]
    param(
        [string] $BootWimPath,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [string] $SymchkPath,

        [string] $WimlibPath,

        [int] $TimeoutSec = 120
    )
    $cacheDir = Join-Path $WorkDir 'kd-symbols'
    $summaryPath = Join-Path $WorkDir 'micpe-symbol-prestage.txt'
    $finish = {
        param($success, $reason, $pdbPath, $details)
        $summary = [System.Collections.Generic.List[string]]::new()
        $summary.Add('=== lsass symbol pre-stage (round 27) ===')
        $summary.Add(('lsass outcome: {0}' -f $(if ($success) { 'cached' } else { 'not cached' })))
        $summary.Add(('lsass reason: {0}' -f $reason))
        $summary.Add(('lsass cache: {0}' -f $cacheDir))
        $summary.Add(('lsass pdb: {0}' -f $(if ($pdbPath) { $pdbPath } else { 'none' })))
        if ($null -ne $details -and $details.Count -gt 0) {
            $summary.Add('--- lsass symchk diagnostics (round 27) ---')
            foreach ($d in $details) { $summary.Add($d) }
        }
        $summary | Add-Content -LiteralPath $summaryPath -Encoding ASCII
        return [pscustomobject]@{
            Success = $success; Reason = $reason; PdbPath = $pdbPath
            CacheDir = $cacheDir; SummaryPath = $summaryPath
        }
    }
    try {
        if (Test-CleanLsassSymbolCache -CacheDir $cacheDir) {
            $pdb = Get-CleanCachedLsassPdb -CacheDir $cacheDir
            $pdbPath = if ($pdb) { $pdb.FullName } else { $null }
            return (& $finish $true 'lsass PDB already in the local cache (no download needed)' $pdbPath)
        }
        if (-not $BootWimPath -or -not (Test-Path -LiteralPath $BootWimPath -PathType Leaf)) {
            return (& $finish $false 'no boot.wim path (pre-stage skipped; the exit stack keeps the round 26 behaviour)' $null)
        }
        $symchk = $SymchkPath
        if (-not $symchk) {
            $cdb = Get-CleanCdbPath
            $symchk = Get-CleanSymchkPath -CdbPath $cdb
        }
        if (-not $symchk) {
            return (& $finish $false 'symchk.exe not found (no Windows SDK Debuggers next to cdb.exe)' $null)
        }
        $wimlib = $WimlibPath
        if (-not $wimlib) { $wimlib = Get-CleanWimlibPath }
        if (-not $wimlib) {
            return (& $finish $false 'wimlib-imagex not found (cannot extract lsass.exe from boot.wim)' $null)
        }
        $extractDir = Join-Path $WorkDir 'kd-symbol-prestage-lsass'
        $lsass = Expand-CleanLsassFromWim -BootWimPath $BootWimPath -WimlibPath $wimlib -DestDir $extractDir -TimeoutSec 60
        if (-not $lsass) {
            return (& $finish $false 'could not extract lsass.exe from boot.wim (see wimlib-extract.err in kd-symbol-prestage-lsass)' $null)
        }
        $lsassBytes = (Get-Item -LiteralPath $lsass -ErrorAction SilentlyContinue).Length
        $symPath = ('SRV*{0}*https://msdl.microsoft.com/download/symbols' -f $cacheDir)
        $outFile = Join-Path $WorkDir 'micpe-symbol-prestage-lsass-symchk.out'
        $errFile = Join-Path $WorkDir 'micpe-symbol-prestage-lsass-symchk.err'
        $proc = $null
        try {
            $proc = Invoke-CleanProcessToFile -FilePath $symchk `
                -ArgumentList @('/v', $lsass, '/s', $symPath) `
                -OutFile $outFile -ErrFile $errFile -TimeoutSec $TimeoutSec
        }
        catch {
            return (& $finish $false ('symchk failed to run (timeout {0} s or launch error: {1})' -f $TimeoutSec, $_.Exception.Message) $null)
        }
        $symchkDetails = [System.Collections.Generic.List[string]]::new()
        $symchkDetails.Add(('symchk command: {0} /v {1} /s {2}' -f $symchk, $lsass, $symPath))
        $symchkDetails.Add(('symchk exit code: {0}' -f $proc.ExitCode))
        $symchkDetails.Add(('lsass.exe bytes: {0}' -f $(if ($null -ne $lsassBytes) { $lsassBytes } else { 'unknown' })))
        $outTail = @()
        if (Test-Path -LiteralPath $outFile) { $outTail = @(Get-Content -LiteralPath $outFile -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 30) }
        $symchkDetails.Add(('symchk stdout (last {0} non-empty lines):' -f $outTail.Count))
        if ($outTail.Count -gt 0) { foreach ($t in $outTail) { $symchkDetails.Add(('  {0}' -f $t)) } } else { $symchkDetails.Add('  (empty)') }
        $errTail = @()
        if (Test-Path -LiteralPath $errFile) { $errTail = @(Get-Content -LiteralPath $errFile -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 30) }
        $symchkDetails.Add(('symchk stderr (last {0} non-empty lines):' -f $errTail.Count))
        if ($errTail.Count -gt 0) { foreach ($t in $errTail) { $symchkDetails.Add(('  {0}' -f $t)) } } else { $symchkDetails.Add('  (empty)') }
        if ($proc.ExitCode -ne 0) {
            return (& $finish $false ('symchk exited {0} (see micpe-symbol-prestage-lsass-symchk.err)' -f $proc.ExitCode) $null $symchkDetails)
        }
        if (Test-CleanLsassSymbolCache -CacheDir $cacheDir) {
            $pdb = Get-CleanCachedLsassPdb -CacheDir $cacheDir
            $pdbPath = if ($pdb) { $pdb.FullName } else { $null }
            return (& $finish $true 'symchk fetched lsass.pdb into the local cache (the KD session will not download it live)' $pdbPath $symchkDetails)
        }
        # symchk exited 0 but the cache is still cold: a PDB beside
        # the input binary (not in the store) is the only other
        # place it can be. Copy it into the cache so the warm-check
        # -- and a second pre-stage call -- see it; KD's own lookup
        # still needs the GUID subfolder, so this is a fallback,
        # not a substitute for a real store download.
        $besideExe = Join-Path (Split-Path $lsass -Parent) 'lsass.pdb'
        if (Test-Path -LiteralPath $besideExe -PathType Leaf) {
            try {
                $flatDir = Join-Path $cacheDir 'lsass.pdb'
                if (-not (Test-Path -LiteralPath $flatDir -PathType Container)) {
                    New-Item -ItemType Directory -Path $flatDir -Force | Out-Null
                }
                Copy-Item -LiteralPath $besideExe -Destination (Join-Path $flatDir 'lsass.pdb') -Force
                $symchkDetails.Add(('lsass.pdb copied from beside the binary into the cache (flat copy, no GUID subfolder): {0}' -f $besideExe))
            }
            catch {
                $symchkDetails.Add(('lsass.pdb copy into the cache failed: {0}' -f $_.Exception.Message))
            }
        }
        if (Test-CleanLsassSymbolCache -CacheDir $cacheDir) {
            $pdb = Get-CleanCachedLsassPdb -CacheDir $cacheDir
            $pdbPath = if ($pdb) { $pdb.FullName } else { $null }
            return (& $finish $true 'lsass.pdb found beside the binary and copied into the local cache' $pdbPath $symchkDetails)
        }
        return (& $finish $false 'symchk exited 0 but no lsass.pdb appeared in the cache' $null $symchkDetails)
    }
    catch {
        try { return (& $finish $false ('pre-stage aborted: {0}' -f $_.Exception.Message) $null) } catch {}
        return [pscustomobject]@{
            Success = $false; Reason = ('pre-stage aborted: {0}' -f $_.Exception.Message); PdbPath = $null
            CacheDir = $cacheDir; SummaryPath = $summaryPath
        }
    }
    finally {
        # The extracted lsass.exe is a scratch copy; the cache
        # holds the PDB. Best-effort cleanup, never throws.
        try {
            $extractDir = Join-Path $WorkDir 'kd-symbol-prestage-lsass'
            if (Test-Path -LiteralPath $extractDir -PathType Container) {
                Remove-Item -LiteralPath $extractDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        catch {}
    }
}

function Test-CleanTcpPort {
    # Round 27: is anything listening on 127.0.0.1:$Port? A short
    # TCP connect with a timeout; returns $false on refusal, timeout
    # or any error. Used before the real KD session to prove (or
    # disprove) that QEMU's serial listener is up when cdb starts --
    # round 26 never proved it. Never throws.
    # Round 33: back from the round 31-32 pipe pre-check. The pipe
    # check only enumerated \\.\pipe\ (a pipe accepts one client
    # only, so a probe connect would steal the debugger's slot);
    # the TCP check CONNECTS -- and that is safe here for the same
    # reason the round 27-30 check was safe: it runs right after
    # the monitor comes up, while the guest is still in firmware,
    # so no KD packet can be stolen (the kernel's first packet is
    # ~100 s away), and QEMU's TCP chardev re-listens after the
    # pre-check disconnects (rounds 27-30 proved it: the session
    # connected fine after the check every time).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Port,

        [int] $TimeoutSec = 5
    )
    $client = $null
    try {
        $client = [System.Net.Sockets.TcpClient]::new()
        $task = $client.ConnectAsync('127.0.0.1', [int]$Port)
        if (-not $task.Wait([timespan]::FromSeconds($TimeoutSec))) { return $false }
        if ($task.IsFaulted -or $task.IsCanceled) { return $false }
        return $client.Connected
    }
    catch { return $false }
    finally {
        if ($null -ne $client) { try { $client.Dispose() } catch {} }
    }
}

function Test-CleanUdpPortFree {
    # Round 43: is UDP $Port free to bind? A real bind test, not a
    # weak check: an IPv6 dual-mode socket bound to [::]:$Port also
    # reserves the IPv4 side, so it detects an occupant on either
    # stack -- the same two binds kd.exe does when it starts
    # (r42: `Port 50002 in use by OS` twice, IPv6 then IPv4).
    # Returns $true when free, $false when another socket holds
    # the port. Never throws: an inconclusive check fails OPEN
    # (returns $true) -- the check is advisory, kd.exe's own start
    # is the real test, and a check failure must not itself block
    # a session. IPv6 unavailable falls back to an IPv4-only bind.
    # Round 43 gotcha: the parameterless UdpClient constructor
    # builds an IPv4 socket on this .NET, and setting DualMode on
    # it throws `This protocol version is not supported` -- the
    # socket must be built explicitly as InterNetworkV6.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int] $Port
    )
    try {
        $udp = [System.Net.Sockets.UdpClient]::new([System.Net.Sockets.AddressFamily]::InterNetworkV6)
        try {
            $udp.Client.DualMode = $true
        }
        catch {}
        try {
            $udp.Client.Bind([System.Net.IPEndPoint]::new([System.Net.IPAddress]::IPv6Any, $Port))
            return $true
        }
        catch [System.Net.Sockets.SocketException] {
            if ($_.Exception.SocketErrorCode -eq [System.Net.Sockets.SocketError]::AddressAlreadyInUse) { return $false }
            # IPv6 not usable on this host: fall through to the
            # IPv4-only bind below instead of failing open.
            if ($_.Exception.SocketErrorCode -ne [System.Net.Sockets.SocketError]::AddressFamilyNotSupported) { return $true }
        }
        finally {
            try { $udp.Dispose() } catch {}
        }
    }
    catch { return $true }
    try {
        $udp4 = [System.Net.Sockets.UdpClient]::new([System.Net.Sockets.AddressFamily]::InterNetwork)
        try {
            $udp4.Client.Bind([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, $Port))
            return $true
        }
        catch [System.Net.Sockets.SocketException] {
            if ($_.Exception.SocketErrorCode -eq [System.Net.Sockets.SocketError]::AddressAlreadyInUse) { return $false }
            return $true
        }
        finally {
            try { $udp4.Dispose() } catch {}
        }
    }
    catch { return $true }
}

function Test-CleanTcpPortFree {
    # Round 50: is TCP $Port free to bind on 127.0.0.1? A real bind
    # test (the TCP sibling of Test-CleanUdpPortFree, round 43):
    # QEMU's serial chardev binds tcp:127.0.0.1:$Port, so the probe
    # binds the same address with the same strictness (no address
    # reuse -- a TIME_WAIT socket blocks it, exactly as it blocks
    # QEMU). Returns $true when free, $false when another socket
    # holds the port. Never throws: an inconclusive check fails
    # OPEN (returns $true) -- the check is advisory, QEMU's own
    # bind is the real test, and a check failure must not itself
    # block a pass. Round 49: the control QEMU died at once because
    # TCP 50001 was held (50001 sits inside Windows' default
    # dynamic range 49152-65535, the same class as round 43's UDP
    # 50002); the run log had no port check at all before the
    # start, so the next round could not tell who held it.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int] $Port
    )
    $listener = $null
    try {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
        try { $listener.ExclusiveAddressUse = $true } catch {}
        try {
            $listener.Start()
            return $true
        }
        catch [System.Net.Sockets.SocketException] {
            if ($_.Exception.SocketErrorCode -eq [System.Net.Sockets.SocketError]::AddressAlreadyInUse) { return $false }
            return $true
        }
        finally {
            try { $listener.Stop() } catch {}
        }
    }
    catch { return $true }
}

function Write-CleanTcpPortOccupant {
    # Round 50: best-effort "who holds TCP $Port" for the job log
    # (r49 §十二 #2: the control pass died on a 50001 bind failure
    # and the log had no port-occupancy check at all). Runs only
    # when the pre-flight says busy. Uses Get-NetTCPConnection when
    # available (Windows); never throws and never changes the start
    # flow -- a failed lookup just logs that it is unavailable.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int] $Port
    )
    try {
        $conns = Get-NetTCPConnection -LocalPort $Port -ErrorAction Stop | Where-Object { $_.State -in 'Listen', 'TimeWait', 'Established' }
        if (-not $conns) {
            Write-Host ('TCP port {0}: no listener or connection found (the holder may already be gone)' -f $Port)
            return
        }
        foreach ($c in $conns) {
            $name = ''
            try { $name = (Get-Process -Id $c.OwningProcess -ErrorAction Stop).ProcessName } catch {}
            Write-Host ('TCP port {0} held by PID {1} ({2}), state {3}, local {4}, remote {5}' -f $Port, $c.OwningProcess, $name, $c.State, $c.LocalAddress, $c.RemoteAddress)
        }
    }
    catch {
        Write-Host ('TCP port {0}: occupant lookup unavailable ({1})' -f $Port, $_.Exception.Message)
    }
}

function Save-CleanKdConsoleOutput {
    # Round 27: drains the ReadToEndAsync tasks a background cdb
    # session leaves on its Process object (KdOutTask/KdErrTask note
    # properties, attached by Start-CleanKdSession) and writes them
    # to the console files. Never throws and never waits long: a task
    # that does not complete within the bound is skipped (the -logo
    # transcript is the primary evidence; the console files are the
    # backstop for a session that died before the log file was opened).
    [CmdletBinding()]
    param(
        $Process,

        [string] $OutFile,

        [string] $ErrFile,

        [int] $WaitSec = 10
    )
    if ($null -eq $Process) { return }
    $outTask = $null
    $errTask = $null
    $outProp = $Process.PSObject.Properties['KdOutTask']
    if ($null -ne $outProp) { $outTask = $outProp.Value }
    $errProp = $Process.PSObject.Properties['KdErrTask']
    if ($null -ne $errProp) { $errTask = $errProp.Value }
    if ($null -ne $outTask -and $OutFile) {
        try {
            if ($outTask.Wait([timespan]::FromSeconds($WaitSec)) -and $outTask.IsCompleted -and -not $outTask.IsFaulted -and -not $outTask.IsCanceled) {
                [System.IO.File]::WriteAllText($OutFile, ($outTask.Result -as [string]))
            }
        }
        catch {}
    }
    if ($null -ne $errTask -and $ErrFile) {
        try {
            if ($errTask.Wait([timespan]::FromSeconds($WaitSec)) -and $errTask.IsCompleted -and -not $errTask.IsFaulted -and -not $errTask.IsCanceled) {
                [System.IO.File]::WriteAllText($ErrFile, ($errTask.Result -as [string]))
            }
        }
        catch {}
    }
}

function New-CleanKdProcessStartInfo {
    # Round 19: one place that builds the kd.exe ProcessStartInfo.
    # stdin is redirected -- the only channel the break-in can use
    # to send `.break` after the connect appears (r18: stdin was
    # never redirected, so there was no way to force a break-in at
    # all). stdout/stderr were already redirected for the console
    # drain. Extracted as a pure function so a test can assert the
    # redirection without launching a debugger.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $DebuggerPath,

        [Parameter(Mandatory = $true)]
        [string[]] $ArgumentList
    )
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $DebuggerPath
    foreach ($a in $ArgumentList) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    return $psi
}

function Invoke-CleanKdBreakIn {
    # Round 19: the KD break-in. The -c $$><kd-init.txt> token only
    # runs at the initial breakpoint, which kdnet misses: the target
    # is already running when the connect completes (r18: the kernel
    # had been up 12.559 s when kd connected, and micpe-kd.log shows
    # no KD-INIT marker at all), so the breakpoints never get set.
    # This helper spends a fixed budget -- one of the boot-wait
    # sleeps it replaces -- polling micpe-kd.log for the connect,
    # then writes `.break` to kd's stdin to force a break-in and let
    # the -c script run. If the script still has not run after
    # -InitTimeoutSec, it replays the init lines directly through
    # stdin (a bu/g typed at the prompt behaves the same as one run
    # from the -c script). It always spends the full budget: the
    # caller replaced a Start-Sleep with this call, and the
    # screenshot schedule must not shift. It never throws: a KD
    # failure is a diagnostic, not the run's verdict. The caller
    # keeps one $State hashtable across the four boot waits, so the
    # .break is sent exactly once per run and the replay deadline
    # (measured from BreakSentAt) survives across calls.
    [CmdletBinding()]
    param(
        [System.Diagnostics.Process] $Process,

        [Parameter(Mandatory = $true)]
        [string] $KdLogPath,

        [string] $InitScriptPath,

        [hashtable] $State,

        [int] $BudgetSec = 300,

        [int] $PollIntervalSec = 2,

        [int] $InitTimeoutSec = 60
    )
    if ($null -eq $State) { $State = @{} }
    if (-not $State.ContainsKey('Connected')) { $State['Connected'] = $false }
    if (-not $State.ContainsKey('BreakSent')) { $State['BreakSent'] = $false }
    if (-not $State.ContainsKey('BreakSentAt')) { $State['BreakSentAt'] = $null }
    if (-not $State.ContainsKey('Replayed')) { $State['Replayed'] = $false }
    if (-not $State.ContainsKey('Done')) { $State['Done'] = $false }
    if (-not $State.ContainsKey('InitScriptRan')) { $State['InitScriptRan'] = $false }
    if (-not $State.ContainsKey('BuIssued')) { $State['BuIssued'] = $false }
    if (-not $State.ContainsKey('Reason')) { $State['Reason'] = '' }
    if (-not $State.ContainsKey('TargetGone')) { $State['TargetGone'] = $false }
    $deadline = [System.DateTime]::UtcNow.AddSeconds($BudgetSec)
    if ($null -eq $Process) {
        # Control pass: no debugger to talk to, just spend the budget.
        $left = ($deadline - [System.DateTime]::UtcNow).TotalSeconds
        if ($left -gt 0) { Start-Sleep -Seconds $left }
        $State['Reason'] = 'no KD session (control pass)'
        return $State
    }
    while ([System.DateTime]::UtcNow -lt $deadline) {
        $content = ''
        try { $content = Get-Content -LiteralPath $KdLogPath -Raw -ErrorAction Stop } catch {}
        $connected = ($content -match 'Connected to Windows')
        if ($connected -and -not $State['Connected']) {
            $State['Connected'] = $true
            Write-Host 'KD break-in: connected to target'
        }
        # Anchored marker matches, same shapes as the log parser:
        # the `kd> .echo ...` command echo must not count as the
        # marker -- only the .echo output line does.
        $ran = ($content -match '(?m)^\s*\*\*\* KD-INIT START \*\*\*\s*$')
        $bu = ($content -match '(?m)^\s*\*\*\* KD-INIT BU ISSUED \*\*\*\s*$')
        if ($ran) { $State['InitScriptRan'] = $true }
        if ($bu) { $State['BuIssued'] = $true }
        if ($ran -and $bu) {
            $State['Done'] = $true
            $State['Reason'] = 'init script ran; breakpoints set'
            Write-Host 'KD break-in: init script ran, breakpoints set'
            $left = ($deadline - [System.DateTime]::UtcNow).TotalSeconds
            if ($left -gt 0) { Start-Sleep -Seconds $left }
            return $State
        }
        if (-not $State['TargetGone'] -and ($content -match 'Shutdown occurred')) {
            # Round 20: the guest powered itself off (r19: attempts
            # 3 and 4 ran against a guest that had already shut down
            # at 00:32:19). Stop sending -- a .break, a replay, or
            # a `g` to a dead target is meaningless -- but keep
            # spending the budget below so the screenshot timetable
            # does not shift.
            $State['TargetGone'] = $true
            $State['Reason'] = 'target shut down; no further break attempts'
            Write-Host 'KD break-in: target shut down, no further break attempts'
        }
        if ($connected -and -not $State['BreakSent'] -and -not $ran -and -not $State['TargetGone']) {
            # The script has not run yet: force a break-in so the
            # -c script gets its chance. When $ran is already true
            # the script is running (lucky timing: the initial
            # breakpoint happened after the connect) -- sending
            # .break then would stop the target for no reason.
            try {
                $Process.StandardInput.WriteLine('.break')
                $Process.StandardInput.Flush()
                $State['BreakSent'] = $true
                $State['BreakSentAt'] = [System.DateTime]::UtcNow
                Write-Host 'KD break-in: .break sent'
            }
            catch {
                Write-Host "!!! KD break-in: cannot write .break to kd stdin: $($_.Exception.Message)"
                $State['Reason'] = 'stdin write failed'
            }
        }
        if ($State['BreakSent'] -and -not $State['Replayed'] -and $State['BreakSentAt'] -and -not $State['TargetGone'] -and
            (([System.DateTime]::UtcNow - $State['BreakSentAt']).TotalSeconds -ge $InitTimeoutSec)) {
            # The forced break did not run the -c script (the token
            # only fires at the true initial breakpoint). Replay the
            # init lines directly at the prompt instead of giving up.
            try {
                $initLines = Get-Content -LiteralPath $InitScriptPath -ErrorAction Stop
                foreach ($line in $initLines) {
                    $Process.StandardInput.WriteLine($line)
                }
                $Process.StandardInput.Flush()
                $State['Replayed'] = $true
                Write-Host 'KD break-in: init script replayed via stdin'
            }
            catch {
                Write-Host "!!! KD break-in: cannot replay init script: $($_.Exception.Message)"
                $State['Reason'] = 'init replay failed'
            }
        }
        $left = ($deadline - [System.DateTime]::UtcNow).TotalSeconds
        if ($left -le 0) { break }
        Start-Sleep -Seconds ([Math]::Min($PollIntervalSec, $left))
    }
    if (-not $State['Done']) {
        if ($State['BreakSent'] -and -not $State['Replayed'] -and -not $State['TargetGone']) {
            # Last resort: the target may be sitting stopped at the
            # break prompt with the script still unread -- resume it
            # so the guest keeps running.
            try {
                $Process.StandardInput.WriteLine('g')
                $Process.StandardInput.Flush()
                Write-Host 'KD break-in: resumed target with g'
            }
            catch {}
        }
        if (-not $State['Connected']) {
            # Round 22: the first boot waits run before the kernel
            # starts, so kd has not connected yet -- that is not a
            # failure of the break-in mechanism, and must not be
            # reported as FAILED (round 21: two FAILED lines before
            # the 04:57:26 connect, while kd.log proved by 04:57:30
            # the script had run and the breakpoints had fired).
            # The next wait retries; only a connected session that
            # never shows the markers is a real failure.
            $State['Reason'] = 'kd not connected yet (kernel still booting)'
            Write-Host ('KD break-in: not connected yet ({0}); will retry in the next wait' -f $State['Reason'])
        }
        else {
            if ($State['Reason'] -eq '' -or $State['Reason'] -eq 'kd not connected yet (kernel still booting)') {
                # The not-connected reason is stale (an earlier
                # wait ended before the connect) -- the session is
                # connected now and the markers are what is missing.
                $State['Reason'] = 'init script markers not seen within budget'
            }
            Write-Host ('KD break-in: FAILED ({0}); breakpoints not confirmed' -f $State['Reason'])
        }
    }
    return $State
}

function Start-CleanKdSession {
    # Round 26: start cdb.exe as a background process attached to
    # the guest's KD serial port (QEMU -serial tcp:127.0.0.1:$KdPort,
    # round 33: back to the TCP chardev after the round 31-32 pipe
    # experiment), with a log file and a script file that continues
    # the target past the initial breakpoint. Returns the Process
    # object, or $null when cdb is missing or could not start
    # (best-effort: the caller logs the reason and continues without
    # live KD). The caller kills the process in the finally block
    # (it exits on its own when QEMU quits and the TCP connection
    # drops, but never rely on that).
    #
    # Round 33 note on the minimal script (why there is no `bu`
    # this round): rounds 28-32 prove the script NEVER runs at all
    # -- the START echo is absent from micpe-kd.log,
    # micpe-kd-console.out and the full run log in all five rounds,
    # and kd.exe goes straight from the kernel banner into the retry
    # storm. The -c timing is now verified (Microsoft Learn, WinDbg
    # Command-Line Options: `-c` executes "after the debugger is
    # attached"; the script runs at the initial break-in), so the
    # script and the drop are the same event: the first question is
    # whether ANY debugger command gets through, not whether the
    # breakpoint resolves. The round 33 script is only `.echo
    # START`, `g`, `.echo G ISSUED`. Once `g` is proven to get
    # through, round 34 puts the breakpoint back: `bu
    # nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; ? @rcx;
    # ? @rdx; ? @r8; ? @r9; ? poi(@rsp+0x20); du poi(@r8+8); du
    # poi(@r9+8); g"` + `bl` + `.echo BU ISSUED` before the `g`
    # (the round 27-32 order). `bu` (not `bp`) is a deferred
    # breakpoint: at the initial break-in the symbols may not be
    # ready yet, and `bu` resolves via the export table
    # (KeBugCheckEx is exported by ntoskrnl) and stays pending until
    # it can bind. `r` prints the registers (rcx = bugcheck code,
    # rdx = Arg1, r8 = Arg2, r9 = Arg3); the five `?` print the same
    # entry values one per line, in that fixed order, so the parser
    # can read the true parameters even when the code is not 0x5A
    # (round 36: for 0x4C Arg2/Arg3 are not UNICODE_STRING pointers,
    # so `du` only prints `????`); the two `du` print the
    # UNICODE_STRING contents Arg2/Arg3 point at (service registry
    # path, driver image path) when the code IS 0x5A; the trailing
    # `g` continues into the bugcheck, where cdb breaks again and
    # logs the bugcheck banner.
    # No `!analyze -v` (needs interactive work at the bugcheck
    # break; a later round can add it). The bp commands use only
    # `r`/`du`/`?`/`.echo`, none of which needs PDBs -- but round 29
    # showed the assumption "a slow symbol download can only delay
    # `g`" is wrong in practice: the log went straight from the
    # kernel banner to the transport retry storm with no script
    # output at all, so the download stall (DBGHELP timeout on the
    # SRV* store) coincides with the transport dropping. Round 30
    # therefore pre-stages the ntoskrnl PDB into the local cache
    # before the session (Invoke-CleanSymbolPrestage) and the script
    # echoes its own progress, so the log now shows exactly where
    # the session stopped.
    #
    # The debugger commands live in $InitScriptPath (a file, not a
    # -c string): -c "$$><path>" is a single quote-free token, so no
    # quoting layer can mangle the command list. The argv is built
    # with ProcessStartInfo.ArgumentList, so each element is exactly
    # one argument on any host (round 23 lesson: Start-Process
    # -ArgumentList splits arguments on spaces on Linux). The init
    # script this round (see Write-CleanKdInitScript):
    #   .echo *** KD-INIT START ***
    #   bu nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; ? @rcx; ? @rdx; ? @r8; ? @r9; ? poi(@rsp+0x20); du poi(@r8+8); du poi(@r9+8); g"
    #   bu nt!NtShutdownSystem ".echo *** NTSHUTDOWNSYSTEM HIT ***; k; r; !process 0 0; g"
    #   bu nt!HalpPowerWriteResetCommand ".echo *** HALPPOWERWRITERESETCOMMAND HIT ***; k; r; g"
    #   bl
    #   .echo *** KD-INIT BU ISSUED ***
    #   g
    #   .echo *** KD-INIT G ISSUED ***
    # (Round 18: the two shutdown breakpoints catch a guest that
    # powers itself off without bugchecking -- r17 stopped at
    # HalpPowerWriteResetCommand+0xf3 with no KeBugCheckEx.)
    #
    # Round 34 note (kdnet): the transport changes, the session
    # shape does not. -Transport 'kdnet' builds the '-k
    # net:port=<KdPort>,key=<KdNetKey>' argv (Get-CleanKdArgList);
    # kd.exe then binds that UDP port and waits for the guest's
    # OFFER packets -- there is no TCP endpoint to poll first, so
    # the caller skips the round 31-33 port wait for kdnet. The
    # probe does not run for kdnet (no fake kdnet peer exists), so
    # the caller passes kd.exe + 'baseline' directly (cdb.exe
    # rejects -k outright, round 27). The breakpoint is back in the
    # init script this round (see Write-CleanKdInitScript), so the
    # round 33 minimal-script note above is history, not the
    # current script.
    #
    # Round 27: the argv comes from Get-CleanKdArgList (shared with
    # the probe, so a variant that survives the probe is launched
    # verbatim here); -DebuggerPath/-Variant select it (defaults
    # keep the round 26 behaviour). stdout/stderr are redirected and
    # drained asynchronously (the Invoke-CleanProcessToFile pattern):
    # round 26 inherited the console and the failing cdb printed
    # nothing anywhere, so the exit code was the only evidence. The
    # drain tasks ride on the returned Process object (KdOutTask /
    # KdErrTask) and are written to the console files by the caller
    # (finally block) or here on immediate exit.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $KdPort,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [Parameter(Mandatory = $true)]
        [string] $KdLogPath,

        [Parameter(Mandatory = $true)]
        [string] $InitScriptPath,

        [string] $DebuggerPath,

        [ValidateSet('baseline', 'baud', 'nosymbols', 'nologo', 'inline-c', 'noc')]
        [string] $Variant = 'baseline',

        # Round 34: kdnet transport (see Get-CleanKdArgList). The
        # key must match the BCD key (Set-CleanBcdKernelDebug).
        [ValidateSet('serial', 'kdnet')]
        [string] $Transport = 'serial',

        [string] $KdNetKey = '1.2.3.4',

        [string] $ConsoleOutPath,

        [string] $ConsoleErrPath,

        [int] $StartupWaitSec = 5,

        # Round 43: kdnet port-conflict retries. UDP 50002 sits
        # inside Windows' default dynamic range 49152-65535, so an
        # outbound socket can transiently claim it and kd.exe dies
        # at once (r42). Pre-flight + retry, then an explicit throw
        # instead of the old silent `continuing without live KD`.
        [int] $PortStartAttempts = 3,

        [int] $PortRetryWaitSec = 10
    )

    $debugger = $DebuggerPath
    if (-not $debugger) { $debugger = Get-CleanCdbPath }
    if ($null -eq $debugger) {
        Write-Host 'live KD session skipped: cdb.exe not found (no Windows SDK Debuggers on this host); continuing without live KD'
        return $null
    }
    $version = Get-CleanDebuggerVersion -Path $debugger
    $verText = if ($version) { $version } else { 'unknown' }
    Write-Host ('live KD session: debugger {0} (version {1}), variant {2}' -f $debugger, $verText, $Variant)
    if ($Variant -eq 'noc') {
        Write-Host 'live KD session refused: the noc variant is probe-only (without -c nothing issues `g`, so the guest would halt at the initial breakpoint)'
        return $null
    }
    Write-CleanKdInitScript -InitScriptPath $InitScriptPath
    $argv = Get-CleanKdArgList -KdPort $KdPort -WorkDir $WorkDir -KdLogPath $KdLogPath -InitScriptPath $InitScriptPath -Variant $Variant -Transport $Transport -KdNetKey $KdNetKey -BreakOnConnect:($Transport -eq 'kdnet')
    Write-Host ('live KD session argv: {0} {1}' -f $debugger, ($argv -join ' '))
    # Round 43: retry loop for a kdnet port conflict. The
    # pre-flight check and the kd.exe start both run inside it, so
    # a transiently held UDP port retries instead of voiding the
    # round (r42: kd.exe died at once on `Port 50002 in use by OS`
    # and the old code silently ran both QEMU passes with no live
    # KD). Every path inside returns or throws; the loop never
    # falls through.
    $attempts = [Math]::Max(1, $PortStartAttempts)
    for ($attempt = 1; $attempt -le $attempts; $attempt++) {
        if ($Transport -eq 'kdnet') {
            # Round 43 pre-flight: do not start kd.exe into a
            # port the OS already holds -- that start is certain
            # to die at once (r42 proved it). Wait once, re-check,
            # then retry on the next attempt or throw on the last.
            if (-not (Test-CleanUdpPortFree -Port ([int]$KdPort))) {
                Write-Host ('live KD session: UDP port {0} is busy, waiting {1}s before starting {2} (attempt {3} of {4})' -f $KdPort, $PortRetryWaitSec, [System.IO.Path]::GetFileName($debugger), $attempt, $attempts)
                Start-Sleep -Seconds $PortRetryWaitSec
                if (-not (Test-CleanUdpPortFree -Port ([int]$KdPort))) {
                    if ($attempt -eq $attempts) {
                        throw ('live KD session failed to start: UDP port {0} is in use by the OS (kd.exe would fail with ''Port {0} in use by OS'', HRESULT 0x80004005); the port is inside Windows'' default dynamic range 49152-65535, so an outbound socket can transiently claim it -- see micpe-kd.log' -f $KdPort)
                    }
                    continue
                }
            }
            else {
                # Round 44: the free path logs too. Round 43 only
                # logged the busy branch, so a free pre-flight left
                # no log line and the round could only prove the
                # check ran indirectly ("kd.exe started at the
                # first try"). One line per attempt, no behavior
                # change: the check still fails open (a check error
                # returns "free" and kd.exe's start is the real
                # proof the port was free).
                Write-Host ('live KD session: UDP port {0} is free (pre-flight check passed, attempt {1} of {2})' -f $KdPort, $attempt, $attempts)
            }
        }
        # Round 19: stdin is redirected by New-CleanKdProcessStartInfo
        # so the break-in can send `.break` after the connect appears.
        $psi = New-CleanKdProcessStartInfo -DebuggerPath $debugger -ArgumentList $argv
        $proc = [System.Diagnostics.Process]::new()
        $proc.StartInfo = $psi
        try {
            $null = $proc.Start()
        }
        catch {
            Write-Host "live KD session failed to start $debugger ($($_.Exception.Message))"
            return $null
        }
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $proc | Add-Member -NotePropertyName 'KdOutTask' -NotePropertyValue $outTask -Force
        $proc | Add-Member -NotePropertyName 'KdErrTask' -NotePropertyValue $errTask -Force
        # Round 29: remember which debugger binary this session runs, so
        # the bugcheck report names it -- the round 28 report still said
        # "round 26, cdb.exe" while the session actually ran kd.exe.
        $proc | Add-Member -NotePropertyName 'KdDebuggerName' -NotePropertyValue ([System.IO.Path]::GetFileName($debugger)) -Force
        # Give the debugger a moment to connect or fail fast on bad
        # arguments; a process that already exited here never attached
        # to anything.
        Start-Sleep -Seconds $StartupWaitSec
        if ($proc.HasExited) {
            Save-CleanKdConsoleOutput -Process $proc -OutFile $ConsoleOutPath -ErrFile $ConsoleErrPath
            $consoleHint = ''
            if ($ConsoleOutPath -or $ConsoleErrPath) {
                $consoleHint = ('; console output in {0} / {1}' -f $ConsoleOutPath, $ConsoleErrPath)
            }
            # Round 43: the r42 failure -- kd.exe died at once
            # because the OS held the UDP port. The port message
            # lands in the console output and in micpe-kd.log;
            # either is evidence. A port conflict retries (and
            # throws when the attempts run out); any other
            # immediate exit keeps the round 31/34 behaviour (log
            # it, return $null, do not throw).
            $kdText = ''
            foreach ($f in @($ConsoleOutPath, $ConsoleErrPath, $KdLogPath)) {
                if ($f -and (Test-Path -LiteralPath $f)) {
                    try { $kdText += [System.IO.File]::ReadAllText($f) + "`n" } catch {}
                }
            }
            if ($kdText -match 'in use by OS') {
                $exitCode = $proc.ExitCode
                try { $proc.Dispose() } catch {}
                if ($attempt -eq $attempts) {
                    throw ('live KD session failed to start: UDP port {0} is in use by the OS ({1} exited immediately, exit {2}, ''Port {0} in use by OS'', HRESULT 0x80004005); the port is inside Windows'' default dynamic range 49152-65535, so an outbound socket can transiently claim it -- see micpe-kd.log' -f $KdPort, [System.IO.Path]::GetFileName($debugger), $exitCode)
                }
                Write-Host ('live KD session: UDP port {0} is in use by the OS ({1} exited immediately, exit {2}); retrying (attempt {3} of {4})' -f $KdPort, [System.IO.Path]::GetFileName($debugger), $exitCode, ($attempt + 1), $attempts)
                Start-Sleep -Seconds $PortRetryWaitSec
                continue
            }
            Write-Host ('live KD session: {0} exited immediately (exit {1}){2}' -f [System.IO.Path]::GetFileName($debugger), $proc.ExitCode, $consoleHint)
            return $null
        }
        if ($Transport -eq 'kdnet') {
            Write-Host ('live KD session started: {0} (pid {1}) listening for kdnet OFFER on UDP port {2}, log {3}' -f [System.IO.Path]::GetFileName($debugger), $proc.Id, $KdPort, $KdLogPath)
        }
        else {
            Write-Host ('live KD session started: {0} (pid {1}) attached to 127.0.0.1:{2}, log {3}' -f [System.IO.Path]::GetFileName($debugger), $proc.Id, $KdPort, $KdLogPath)
        }
        return $proc
    }
    return $null
}

function Invoke-CleanKdProbeAttempt {
    # Round 27: one probe variant against the fake KD peer. Starts
    # an async wait for the debugger's connect, runs the debugger
    # with the exact argv via Invoke-CleanProcessToFile (stdout/
    # stderr to files, killed at the timeout), and reports whether
    # it was still alive at the end of the observation window. A
    # timeout means ALIVE (the process had to be killed); a return
    # means it exited, with the exit code and the console files as
    # evidence. Never throws for a debugger failure; only a broken
    # listener setup throws.
    # Round 33: back to the TCP listener (round 31-32 used a named
    # pipe server per attempt; the pipe experiment is over -- the
    # real session is TCP again, so the probe must present the same
    # kind of peer). The listener is shared across attempts: each
    # attempt starts its own AcceptTcpClientAsync and consumes the
    # accepted connection (if the debugger connected) so the next
    # attempt starts clean; a still-pending accept is left alone
    # (the listener stays up for the next variant; the probe's
    # finally block observes every accept task when it stops).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $DebuggerPath,

        [Parameter(Mandatory = $true)]
        [string[]] $ArgumentList,

        [Parameter(Mandatory = $true)]
        [System.Net.Sockets.TcpListener] $Listener,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [Parameter(Mandatory = $true)]
        [string] $Label,

        [int] $ObserveSeconds = 10
    )
    $outFile = Join-Path $WorkDir ('micpe-kd-probe-{0}.out' -f $Label)
    $errFile = Join-Path $WorkDir ('micpe-kd-probe-{0}.err' -f $Label)
    $acceptTask = $null
    $accepted = $null
    try { $acceptTask = $Listener.AcceptTcpClientAsync() } catch {}
    $alive = $false
    $exitCode = $null
    $errorText = ''
    try {
        $run = Invoke-CleanProcessToFile -FilePath $DebuggerPath `
            -ArgumentList $ArgumentList -OutFile $outFile -ErrFile $errFile `
            -TimeoutSec $ObserveSeconds
        $exitCode = $run.ExitCode
    }
    catch {
        if ($_.Exception.Message -match 'timed out') { $alive = $true }
        else { $errorText = $_.Exception.Message }
    }
    # Consume the accepted connection (if the debugger connected) so
    # the next attempt starts clean; a still-pending accept is left
    # alone (the listener stays up for the next variant; the probe's
    # finally block observes every accept task when it stops).
    if ($null -ne $acceptTask) {
        try {
            if ($acceptTask.Wait(500)) {
                if (-not $acceptTask.IsFaulted -and -not $acceptTask.IsCanceled) {
                    $accepted = $acceptTask.Result
                }
            }
        }
        catch {}
    }
    if ($null -ne $accepted) { try { $accepted.Close() } catch {} }
    return [pscustomobject]@{
        Label = $Label; Alive = $alive; ExitCode = $exitCode
        OutFile = $outFile; ErrFile = $errFile; Error = $errorText
        AcceptTask = $acceptTask
    }
}

function Invoke-CleanKdProbe {
    # Round 27: pre-flight probe (see round27-design.md). Runs the
    # cdb variants against a fake TCP listener (a silent peer: the
    # debugger must sit waiting for the target's initial breakpoint)
    # and returns the first variant that stays alive, or a result
    # with Variant $null when none does. Writes micpe-kd-probe.txt
    # (per-variant outcomes) and micpe-kd-probe-<variant>.out/.err
    # (each attempt's console). Returns $null when cdb is missing or
    # the listener cannot start (probe inconclusive: the caller falls
    # back to the round 26 behaviour). Never throws for a debugger
    # failure; only a broken listener setup returns $null.
    # Round 33: back to the TCP listener (round 31-32 used a named
    # pipe server; the pipe experiment is over -- the real session
    # is TCP again, so the probe must present the same kind of
    # peer). The listener is shared across attempts (see
    # Invoke-CleanKdProbeAttempt); starting it here only proves the
    # port is free on this host before the variants run.
    # Round 28: the returned Variant is the ARGV variant for the
    # real session, never a probe label. The variants table splits
    # Label from Variant on purpose -- 'kd' wins with the baseline
    # argv and kd.exe as the binary -- and round 27 returned the
    # label instead, which Start-CleanKdSession's Variant
    # ValidateSet correctly rejected ('kd' is a binary choice, not
    # an argv shape). Label carries the winning probe label for the
    # summary and the call-site log only.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [Parameter(Mandatory = $true)]
        [string] $KdLogPath,

        [Parameter(Mandatory = $true)]
        [string] $InitScriptPath,

        [int] $ProbePort = 50099,

        [int] $ObserveSeconds = 10,

        [string] $CdbPath
    )
    $cdb = $CdbPath
    if (-not $cdb) { $cdb = Get-CleanCdbPath }
    if ($null -eq $cdb) {
        Write-Host 'KD probe skipped: cdb.exe not found (no Windows SDK Debuggers on this host); continuing without live KD'
        return $null
    }
    $version = Get-CleanDebuggerVersion -Path $cdb
    $verText = if ($version) { $version } else { 'unknown' }
    Write-Host ('KD probe: debugger {0} (version {1}), fake listener on 127.0.0.1:{2}' -f $cdb, $verText, $ProbePort)
    Write-CleanKdInitScript -InitScriptPath $InitScriptPath
    $listener = $null
    try {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $ProbePort)
        $listener.Start()
    }
    catch {
        Write-Host ('KD probe inconclusive: cannot listen on 127.0.0.1:{0} ({1})' -f $ProbePort, $_.Exception.Message)
        return $null
    }
    $attempts = @()
    $winner = $null
    $winnerLabel = $null
    $winnerDebugger = $null
    try {
        $kdExe = Get-CleanKdPath -CdbPath $cdb
        $variants = @(
            @{ Label = 'baseline'; Debugger = $cdb; Variant = 'baseline' }
            @{ Label = 'baud'; Debugger = $cdb; Variant = 'baud' }
            @{ Label = 'kd'; Debugger = $kdExe; Variant = 'baseline' }
            @{ Label = 'nosymbols'; Debugger = $cdb; Variant = 'nosymbols' }
            @{ Label = 'nologo'; Debugger = $cdb; Variant = 'nologo' }
            @{ Label = 'inline-c'; Debugger = $cdb; Variant = 'inline-c' }
            @{ Label = 'noc'; Debugger = $cdb; Variant = 'noc' }
        )
        foreach ($v in $variants) {
            if ($null -eq $v.Debugger) {
                Write-Host ('KD probe: variant {0} skipped (debugger binary not found)' -f $v.Label)
                continue
            }
            $probeLog = Join-Path $WorkDir ('micpe-kd-probe-{0}.log' -f $v.Label)
            $argv = Get-CleanKdArgList -KdPort ([string]$ProbePort) -WorkDir $WorkDir -KdLogPath $probeLog -InitScriptPath $InitScriptPath -Variant $v.Variant
            $attempt = Invoke-CleanKdProbeAttempt -DebuggerPath $v.Debugger -ArgumentList $argv -Listener $listener -WorkDir $WorkDir -Label $v.Label -ObserveSeconds $ObserveSeconds
            $attempts += $attempt
            if ($attempt.Alive) {
                if ($v.Label -eq 'noc') {
                    Write-Host 'KD probe: only the no--c variant stays alive -- the -c token is the trigger (probe-only, never used for the real session)'
                }
                else {
                    # Round 28: keep the ARGV variant, not the probe
                    # label. 'kd' wins with the baseline argv and
                    # kd.exe as the binary; handing the label 'kd'
                    # to Start-CleanKdSession was the round 27
                    # failure (its Variant ValidateSet rightly
                    # rejects a binary label as an argv shape).
                    $winner = $v.Variant
                    $winnerLabel = $v.Label
                    $winnerDebugger = $v.Debugger
                    Write-Host ('KD probe: variant {0} stays alive ({1} s); using it for the real session' -f $v.Label, $ObserveSeconds)
                }
                break
            }
            $outTail = @()
            $errTail = @()
            if (Test-Path -LiteralPath $attempt.OutFile) { $outTail = @(Get-Content -LiteralPath $attempt.OutFile -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 5) }
            if (Test-Path -LiteralPath $attempt.ErrFile) { $errTail = @(Get-Content -LiteralPath $attempt.ErrFile -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 5) }
            $detail = ''
            if ($attempt.Error) { $detail = ('launch error: {0}' -f $attempt.Error) }
            elseif ($null -ne $attempt.ExitCode) { $detail = ('exit {0}' -f $attempt.ExitCode) }
            $consoleBits = @()
            if ($outTail.Count -gt 0) { $consoleBits += ('stdout: {0}' -f ($outTail -join ' | ')) }
            if ($errTail.Count -gt 0) { $consoleBits += ('stderr: {0}' -f ($errTail -join ' | ')) }
            if ($consoleBits.Count -eq 0) { $consoleBits += 'no console output at all' }
            Write-Host ('KD probe: variant {0} failed ({1}); {2}' -f $v.Label, $detail, ($consoleBits -join '; '))
        }
    }
    finally {
        try { $listener.Stop() } catch {}
        foreach ($a in $attempts) {
            if ($null -ne $a.AcceptTask) {
                try { $null = $a.AcceptTask.Wait(1000) } catch {}
            }
        }
    }
    $summaryPath = Join-Path $WorkDir 'micpe-kd-probe.txt'
    $summary = [System.Collections.Generic.List[string]]::new()
    $summary.Add('KD launch probe (round 27, fake TCP listener -- the debugger must sit waiting for the target initial breakpoint)')
    $summary.Add(('debugger: {0} (version {1})' -f $cdb, $verText))
    $summary.Add(('fake listener: 127.0.0.1:{0}; observation window: {1} s per variant' -f $ProbePort, $ObserveSeconds))
    foreach ($a in $attempts) {
        if ($a.Alive) { $summary.Add(('variant {0}: ALIVE at {1} s (still running when killed)' -f $a.Label, $ObserveSeconds)) }
        elseif ($a.Error) { $summary.Add(('variant {0}: FAILED to launch ({1})' -f $a.Label, $a.Error)) }
        else { $summary.Add(('variant {0}: EXITED fast (exit {1}); console: {2} / {3}' -f $a.Label, $a.ExitCode, $a.OutFile, $a.ErrFile)) }
    }
    if ($winner) { $summary.Add(('result: variant {0} ({1}) selected for the real session' -f $winnerLabel, $winnerDebugger)) }
    elseif (@($attempts | Where-Object { $_.Alive }).Count -gt 0) { $summary.Add('result: only the no--c variant stays alive -- the -c token is the trigger; the real KD session is disabled this run') }
    else { $summary.Add('result: no variant stays alive; the real KD session is disabled this run') }
    $summary | Set-Content -LiteralPath $summaryPath -Encoding ASCII
    Write-Host ('KD probe summary: {0}' -f $summaryPath)
    return [pscustomobject]@{
        Variant = $winner; Label = $winnerLabel; DebuggerPath = $winnerDebugger
        Attempts = $attempts; SummaryPath = $summaryPath
    }
}

function ConvertFrom-CleanKdLog {
    # Round 26: parses a cdb -logo session transcript for the 0x5A
    # bugcheck. The transcript holds (a) the bugcheck banner the
    # kernel prints when the debugger breaks in on KeBugCheckEx, and
    # (b) the two `du` lines from the `bu nt!KeBugCheckEx` breakpoint
    # (the UNICODE_STRING contents: service registry path and driver
    # image path). The register dump and the `?` output (Arg4 from
    # the stack) are in the log for manual cross-check but are not
    # parsed -- the banner is authoritative (it comes from the
    # kernel). Pure parser, unit-testable. Returns
    # @{ BugCheck; Arg2String; Arg3String; Connected; BrokeIn;
    # InitStarted; InitBuIssued; InitGIssued; Reason } -- BugCheck is
    # $null when the log has no bugcheck banner (KD never connected,
    # never broke in, or the guest never bugchecked); Reason then
    # says which, from the log's own lines, so the caller reports the
    # failure instead of inventing parameters. The banner is
    # authoritative (it comes from the kernel); the registers are
    # corroboration only. The `?` output (Arg4 from the stack) is in
    # the log for manual cross-check.
    # Round 30: also reads the init script's .echo progress markers
    # (KD-INIT START / BU ISSUED / G ISSUED) into InitStarted /
    # InitBuIssued / InitGIssued, so the caller can tell whether the
    # -c script ran at all and whether `g` got through. Logs from
    # before round 30 have no markers, so all three stay $false and
    # the Reason falls back to the round 26 wording.
    # Round 18 (seed rerun 18): also reads the shutdown breakpoints'
    # .echo markers into ShutdownRequested (NtShutdownSystem hit)
    # and PowerWriteHit (HalpPowerWriteResetCommand hit), so the
    # caller can tell a guest-initiated shutdown from a black-screen
    # boot stall.
    # Round 34: -Transport tells the Reason strings which side
    # failed (serial TCP port vs kdnet UDP OFFER), and the round 33
    # minimal-script branch is gone -- `bu` is back in the script,
    # so a log with G ISSUED but no BU ISSUED means the breakpoint
    # section never echoed, not "no breakpoint this round".
    # Round 36: the init script now prints the KeBugCheckEx entry
    # registers explicitly, one `?` per register in fixed order
    # (rcx = code, rdx = Arg1, r8 = Arg2, r9 = Arg3, [rsp+0x20] =
    # Arg4) -- see Write-CleanKdInitScript. The parser reads those
    # five `Evaluate expression:` lines positionally into
    # KeBugCheckExArgs, the TRUE parameters of the KeBugCheckEx call.
    # They differ from the banner's parameters on purpose: the
    # banner (NtRaiseHardError) carries the hard-error arguments
    # (round 35: bugcheck 0xc000021a with Arg2 0xffffffffc0000428),
    # while the registers carry the KeBugCheckEx call itself (code
    # 0x4c, Arg1 0xc000021a). Do NOT mix the two. Only a log with
    # all five `?` lines yields args -- older logs have just the one
    # `? poi(@rsp+0x20)` line (Arg4), and mapping that single line
    # positionally would mislabel it as the code, so they keep the
    # old behaviour (KeBugCheckExArgs stays $null).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string] $Content,

        [ValidateSet('serial', 'kdnet')]
        [string] $Transport = 'serial'
    )

    $result = [pscustomobject]@{
        BugCheck        = $null
        KeBugCheckExArgs = $null
        Arg2String      = $null
        Arg3String      = $null
        Connected       = $false
        BrokeIn         = $false
        InitStarted     = $false
        InitBuIssued    = $false
        InitGIssued     = $false
        ShutdownRequested = $false
        PowerWriteHit   = $false
        ShutdownCallerProcess = $null
        ShutdownStrings = @()
        ProcessExitHit = $false
        ProcessExitImages = @()
        ProcessExitKillers = @()
        ProcessExitStacks = @()
        DeadProcess = $null
        DeadProcessKiller = $null
        NtTerminateHit = $false
        NtTerminateBlocks = @()
        LastErrorValue = $null
        LastErrorSource = $null
        # Round 31: the lsasrv LSA error-history reads (see
        # Write-CleanKdInitScript). LsaErrorRecorded = a ***
        # LSAERR *** block yielded a count reading at all;
        # LsaErrorCount = the history entry count (0 means the
        # history is empty, i.e. the failure is NOT in
        # LsapInitLsa); LsaErrorArray = the history array
        # pointer; LsaErrorStatus / LsaErrorMessage = the last
        # entry, only when the count is > 0 (at count 0 the
        # status/message reads return array[-16] garbage and
        # must be ignored). Round 32: LsaErrorEntries = the
        # fixed entries (index, status, message) the command
        # read, filtered to indices below the count -- the
        # last entry doubles as LsaErrorStatus/Message, so the
        # history line names the earlier entries. The panic /
        # wininit-load fields are deleted with the round 31
        # init-script change (the panic breakpoint and the load
        # trap are gone).
        LsaErrorRecorded = $false
        LsaErrorCount = $null
        LsaErrorArray = $null
        LsaErrorStatus = $null
        LsaErrorMessage = $null
        LsaErrorEntries = @()
        PanicCallerResolved = $false
        Reason          = 'KD log is empty (cdb produced no output)'
    }
    if ([string]::IsNullOrWhiteSpace($Content)) { return $result }
    $lines = ($Content -split "`r`n|`n")
    if ($Content -match 'Connected to Windows') { $result.Connected = $true }
    $markerIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        # The .echo output line itself (*** KEBUGCHECKEX HIT ***), not
        # the `kd> bu ...` command echo, which contains the same text
        # inside its quotes.
        if ($lines[$i] -match '^\s*\*\*\* KEBUGCHECKEX HIT \*\*\*\s*$') { $markerIdx = $i; break }
    }
    # Round 30 init-script progress markers (see
    # Write-CleanKdInitScript). The .echo output lines are exact
    # lines of their own, so the anchored match cannot hit the
    # command echo inside the `bu` line.
    foreach ($l in $lines) {
        if ($l -match '^\s*\*\*\* KD-INIT START \*\*\*\s*$') { $result.InitStarted = $true }
        if ($l -match '^\s*\*\*\* KD-INIT BU ISSUED \*\*\*\s*$') { $result.InitBuIssued = $true }
        if ($l -match '^\s*\*\*\* KD-INIT G ISSUED \*\*\*\s*$') { $result.InitGIssued = $true }
        # Round 18 (seed rerun 18): the shutdown breakpoints (see
        # Write-CleanKdInitScript). The .echo output lines are exact
        # lines of their own, so the anchored match cannot hit the
        # command echo inside the `bu` line (that line starts with
        # `kd>`). ShutdownRequested = the guest asked to shut down
        # (NtShutdownSystem, e.g. winlogon); PowerWriteHit = the HAL
        # actually wrote the power command (the kernel itself may
        # shut down without NtShutdownSystem).
        if ($l -match '^\s*\*\*\* NTSHUTDOWNSYSTEM HIT \*\*\*\s*$') { $result.ShutdownRequested = $true }
        if ($l -match '^\s*\*\*\* HALPPOWERWRITERESETCOMMAND HIT \*\*\*\s*$') { $result.PowerWriteHit = $true }
        # Round 31: the PANICSYSTEMSHUTDOWN HIT, WININIT LOADED
        # and `bl` binding matches are DELETED with the panic
        # breakpoint and the load trap (nine rounds deferred,
        # zero产出 -- r31-diag/mechanism-note.md §7). A log
        # carrying the old markers must not resurrect the
        # fields, which are deleted from the result object.
        # Round 24: the resolved panic-caller frame. After
        # `.reload /user` the second `k` prints the user-mode
        # frames with symbols (wininit!InitiatePanicSystemShutdown
        # +0x245). The `+0x` offset is the discriminator: the `bu`
        # definition line and the `wininit!...:` break banner carry
        # the name with no offset.
        if ($l -match 'wininit!InitiatePanicSystemShutdown\+0x[0-9a-fA-F]+') { $result.PanicCallerResolved = $true }
    }
    # Round 24 (seed rerun 24): process-exit blocks. The
    # PspExitProcess breakpoint echoes `*** PROCESS EXIT ***`
    # then `!process @rdx 0` prints the exiting process's PROCESS
    # block, whose `Image:` line names it. Collect every exit
    # image in log order; the dead process is the last exit BEFORE
    # the NTSHUTDOWNSYSTEM HIT -- exits after the shutdown break
    # belong to the shutdown itself, not the trigger. With no
    # shutdown hit, the last exit overall is the dead process;
    # with no exits at all it stays empty, never guessed. The
    # scan window (100 lines since round 28; see below) and the
    # break on the next `***`
    # marker keep a shutdown dump's own `Image:` lines out of the
    # exit list -- those live inside a HIT block, behind a marker.
    # Round 25: the scan takes ONLY the exit block's own `Image:`
    # line. The old `!process @rcx 0` command (rcx is a BOOLEAN
    # flag, not the EPROCESS) printed `TYPE mismatch ...` on a
    # TRUE entry and a fallback full `!process 0 0` dump on a
    # FALSE entry (rcx = 0) -- and the scan walked straight into
    # that dump and took its first line, `Image: System`, as the
    # dead process (round 24 verdict bug: System PID 4 was still
    # alive). So the scan also stops at a `**** NT ACTIVE PROCESS
    # DUMP ****` header (FOUR stars -- the 3-star marker regex
    # does not match it) and at a `TYPE mismatch` line: a block
    # with no `Image:` line of its own contributes nothing, and
    # the dead process stays unknown instead of guessed.
    $exitPairs = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\*\*\* PROCESS EXIT \*\*\*\s*$') {
            # Round 26: the exit command now also runs `k` (the
            # kernel stack: who called PspExitProcess) and
            # `!thread` (the Owning Process of the terminating
            # thread) before `!process @rdx 0`. Collect the `k`
            # Call Site column and the killer while scanning
            # toward the `Image:` line; the window grows 20 -> 50
            # lines to fit them. The break conditions are
            # unchanged: a block with no `Image:` line of its own
            # (TYPE mismatch, fallback dump) contributes nothing.
            # Round 28: the round 27 exit command runs a SECOND
            # `k` after `.reload /user`, which stretches each
            # block further -- the real round 27 log has
            # marker-to-Image distances 47/43/47/61/52 lines, so
            # the 61-line smss cleanup block and the 52-line
            # lsass block both fell past the 50-line window and
            # the verdict named smss.exe instead of lsass.exe
            # (round 27 verdict bug). The window grows 50 -> 100
            # lines: it is only a runaway-scan guard (the true
            # block end is the next `***` marker / dump header /
            # TYPE mismatch), and the longest real block is 61.
            # The `k` frame regex takes the last column (a symbol
            # like nt!NtTerminateProcess+0x45 or a bare user-mode
            # address); the header line (` # Child-SP ...`) starts
            # with `#` and cannot match, and the `!thread` /
            # PROCESS block lines never start with a bare hex
            # number followed by two address columns.
            $stack = [System.Collections.Generic.List[string]]::new()
            $killer = $null
            for ($j = $i + 1; $j -lt $lines.Count -and ($j - $i) -le 100; $j++) {
                if ($lines[$j] -match '^\s*\*\*\* .* \*\*\*\s*$') { break }
                if ($lines[$j] -match '^\s*\*\*\*\* NT ACTIVE PROCESS DUMP \*\*\*\*\s*$') { break }
                if ($lines[$j] -match 'TYPE mismatch for process object') { break }
                $km = [regex]::Match($lines[$j], '^\s*[0-9a-fA-F]+\s+\S+\s+\S+\s+(\S+)\s*$')
                if ($km.Success) { $stack.Add($km.Groups[1].Value); continue }
                if ($null -eq $killer) {
                    $tm = [regex]::Match($lines[$j], 'Owning Process\s+\S+\s+Image:\s+(\S+)')
                    if ($tm.Success) { $killer = $tm.Groups[1].Value; continue }
                }
                $im = [regex]::Match($lines[$j], '^\s*Image:\s+(\S+)\s*$')
                if ($im.Success) { $exitPairs.Add(@{ Index = $i; Image = $im.Groups[1].Value; Killer = $killer; Stack = $stack.ToArray() }); break }
            }
        }
    }
    if ($exitPairs.Count -gt 0) {
        $result.ProcessExitHit = $true
        $result.ProcessExitImages = @($exitPairs | ForEach-Object { $_.Image })
        $result.ProcessExitKillers = @($exitPairs | ForEach-Object { $_.Killer })
        $result.ProcessExitStacks = @($exitPairs | ForEach-Object { ($_.Stack -join '; ') })
        $shutdownIdx = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*\*\*\* NTSHUTDOWNSYSTEM HIT \*\*\*\s*$') { $shutdownIdx = $i; break }
        }
        $before = @($exitPairs | Where-Object { $shutdownIdx -lt 0 -or $_.Index -lt $shutdownIdx })
        if ($before.Count -gt 0) {
            $result.DeadProcess = $before[$before.Count - 1].Image
            $result.DeadProcessKiller = $before[$before.Count - 1].Killer
        }
    }
    # Round 30: the NTTERMINATE block is recorded once it has
    # >= 2 Evaluate lines (handle + exit code); the LastErrorValue
    # is $null when the read failed inside `.catch` (round 29
    # dropped the whole block at >= 3, so NtTerminateHit stayed
    # false even though the breakpoint HAD fired -- evidence
    # lost). Only a block with Process lsass.exe AND exit-code
    # low 32 bits 0xC0000001 AND a non-null value may set the
    # result: round 29 proved the breakpoint fires for EVERY
    # NtTerminateProcess call (first hit: smss exit 0), so a
    # stale value off any other process -- or lsass with any
    # other exit code -- is recorded on its block but never
    # becomes the verdict value. Round 31: the PspExitProcess
    # fallback is DELETED with its read (five rounds of `Memory
    # access error`, zero产出) -- LastErrorValue now comes only
    # from an eligible NtTerminateProcess block. poi() reads 8
    # bytes but LastErrorValue is a ULONG, so only the low 32
    # bits are kept (the high 4 bytes are
    # CountOfOwnedCriticalSections). The lsass block wins when
    # several processes terminated (lsass is the one that matters);
    # otherwise nothing is taken (no fallback to the last block).
    # Round 32: the LSA history accumulators -- the fixed entry
    # list and the last-entry status/message -- live outside the
    # scan loop so the entry and LAST blocks can add to them;
    # they are settled (count filter, LAST promotion) after the
    # loop, once the whole log has been seen.
    $lsaEntries = [System.Collections.Generic.List[pscustomobject]]::new()
    $ntBlocks = [System.Collections.Generic.List[pscustomobject]]::new()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\*\*\* NTTERMINATE HIT \*\*\*\s*$') {
            $evals = [System.Collections.Generic.List[pscustomobject]]::new()
            $owner = $null
            for ($j = $i + 1; $j -lt $lines.Count; $j++) {
                if ($lines[$j] -match '^\s*\*\*\* .* \*\*\*\s*$') { break }
                $m = [regex]::Match($lines[$j], 'Evaluate expression:\s*(-?\d+)\s*=\s*([0-9a-fA-F`]+)')
                if ($m.Success) {
                    $evals.Add([pscustomobject]@{ Dec = $m.Groups[1].Value; Hex = $m.Groups[2].Value.Replace('`', '').ToLowerInvariant() })
                    continue
                }
                if ($null -eq $owner) {
                    $tm = [regex]::Match($lines[$j], 'Owning Process\s+\S+\s+Image:\s+(\S+)')
                    if ($tm.Success) { $owner = $tm.Groups[1].Value; continue }
                }
            }
            if ($evals.Count -ge 2) {
                $exitHex = $evals[1].Hex
                if ($exitHex.Length -ge 8) { $exitHex = $exitHex.Substring($exitHex.Length - 8) }
                $lastError = $null
                if ($evals.Count -ge 3) {
                    $lowHex = $evals[2].Hex
                    if ($lowHex.Length -ge 8) { $lowHex = $lowHex.Substring($lowHex.Length - 8) }
                    $lastError = [long]([Convert]::ToUInt32($lowHex, 16))
                }
                $ntBlocks.Add([pscustomobject]@{
                    Index = $i
                    Process = $owner
                    Handle = [long]$evals[0].Dec
                    ExitCode = [long]$evals[1].Dec
                    ExitCode32 = [long]([Convert]::ToUInt32($exitHex, 16))
                    LastErrorValue = $lastError
                })
            }
        }
        elseif ($lines[$i] -match '^\s*\*\*\* LSAERR \*\*\*\s*$') {
            # Round 31: the lsasrv error-history header block. It
            # holds the count (dwo) and the array pointer (poi),
            # and -- in the round 31 command shape only -- the
            # last entry's status and message (a third Evaluate
            # line + one `du` line) in the same block. The round
            # 32 command spells the entries out in separate
            # `*** LSAERR n ***` / `*** LSAERR LAST ***` blocks
            # below, so a header with exactly two Evaluate lines
            # leaves the last entry to the LAST block. The scan
            # breaks on the next `***` marker, like the
            # NTTERMINATE scan. A block with no Evaluate line
            # (every read failed inside `.catch`, e.g. lsasrv
            # not loaded in this process) records nothing and
            # must not clear an earlier recorded block -- the
            # last RECORDED block wins. Count 0 means the history
            # is empty: the status/message reads still ran (the
            # command has no branch) and returned array[-16]
            # garbage, so both are ignored even when the log
            # carries them. A newly recorded header starts a new
            # history: the entry list is reset, so entries from
            # an earlier hit never leak into the last hit's
            # record.
            $evals = [System.Collections.Generic.List[pscustomobject]]::new()
            $msg = $null
            for ($j = $i + 1; $j -lt $lines.Count; $j++) {
                if ($lines[$j] -match '^\s*\*\*\* .* \*\*\*\s*$') { break }
                $m = [regex]::Match($lines[$j], 'Evaluate expression:\s*(-?\d+)\s*=\s*([0-9a-fA-F`]+)')
                if ($m.Success) {
                    $evals.Add([pscustomobject]@{ Dec = $m.Groups[1].Value; Hex = $m.Groups[2].Value.Replace('`', '').ToLowerInvariant() })
                    continue
                }
                # Round 33: `du` wraps a message longer than 32
                # UTF-16 chars onto a continuation line (0x40
                # bytes later), each chunk in its own quotes --
                # the first line alone truncates the message
                # (r32: entry 0 showed only
                # "LsapCheckIfMachineIsSecureByDefa"). Join every
                # `du` output line in this block into one
                # message; a message of exactly 32 chars prints
                # an empty continuation (""), which appends
                # nothing. Only address-prefixed `du` lines
                # match, so Evaluate lines and "Couldn't resolve
                # error" lines never contribute.
                $duMatch = [regex]::Match($lines[$j], '^\s*[0-9a-fA-F`]+\s+"([^"]*)"\s*$')
                if ($duMatch.Success) {
                    if ($null -eq $msg) { $msg = $duMatch.Groups[1].Value }
                    else { $msg += $duMatch.Groups[1].Value }
                }
            }
            if ($evals.Count -ge 1) {
                $count = [long]$evals[0].Dec
                $array = $null
                if ($evals.Count -ge 2) {
                    $array = [long]([Convert]::ToUInt64($evals[1].Hex, 16))
                }
                $status = $null
                $message = $null
                if ($count -gt 0 -and $evals.Count -ge 3) {
                    $lowHex = $evals[2].Hex
                    if ($lowHex.Length -ge 8) { $lowHex = $lowHex.Substring($lowHex.Length - 8) }
                    $status = [long]([Convert]::ToUInt32($lowHex, 16))
                    $message = $msg
                }
                $result.LsaErrorRecorded = $true
                $result.LsaErrorCount = $count
                $result.LsaErrorArray = $array
                $result.LsaErrorStatus = $status
                $result.LsaErrorMessage = $message
                $lsaEntries.Clear()
            }
        }
        elseif ($lines[$i] -match '^\s*\*\*\* LSAERR (\d+) \*\*\*\s*$') {
            # Round 32: one fixed history entry (index $Matches[1]).
            # The block holds the entry's status (one Evaluate
            # line) and its message (one `du` line in double
            # quotes). A block with no Evaluate line (the status
            # read failed inside `.catch`) records nothing -- the
            # entry stays absent, never guessed. A failed `du`
            # keeps the status with an empty message. The scan
            # breaks on the next `***` marker, like the header
            # scan. The count filter runs after the whole log
            # has been scanned (the count may sit in a later
            # block), so entries at or above the count are kept
            # here and dropped there.
            $entryIndex = [int]$Matches[1]
            $evals = [System.Collections.Generic.List[pscustomobject]]::new()
            $msg = $null
            for ($j = $i + 1; $j -lt $lines.Count; $j++) {
                if ($lines[$j] -match '^\s*\*\*\* .* \*\*\*\s*$') { break }
                $m = [regex]::Match($lines[$j], 'Evaluate expression:\s*(-?\d+)\s*=\s*([0-9a-fA-F`]+)')
                if ($m.Success) {
                    $evals.Add([pscustomobject]@{ Dec = $m.Groups[1].Value; Hex = $m.Groups[2].Value.Replace('`', '').ToLowerInvariant() })
                    continue
                }
                # Round 33: `du` wraps a message longer than 32
                # UTF-16 chars onto a continuation line (0x40
                # bytes later), each chunk in its own quotes --
                # the first line alone truncates the message
                # (r32: entry 0 showed only
                # "LsapCheckIfMachineIsSecureByDefa"). Join every
                # `du` output line in this block into one
                # message; a message of exactly 32 chars prints
                # an empty continuation (""), which appends
                # nothing. Only address-prefixed `du` lines
                # match, so Evaluate lines and "Couldn't resolve
                # error" lines never contribute.
                $duMatch = [regex]::Match($lines[$j], '^\s*[0-9a-fA-F`]+\s+"([^"]*)"\s*$')
                if ($duMatch.Success) {
                    if ($null -eq $msg) { $msg = $duMatch.Groups[1].Value }
                    else { $msg += $duMatch.Groups[1].Value }
                }
            }
            if ($evals.Count -ge 1) {
                $lowHex = $evals[0].Hex
                if ($lowHex.Length -ge 8) { $lowHex = $lowHex.Substring($lowHex.Length - 8) }
                $lsaEntries.Add([pscustomobject]@{
                    Index = $entryIndex
                    Status = [long]([Convert]::ToUInt32($lowHex, 16))
                    Message = $msg
                })
            }
        }
        elseif ($lines[$i] -match '^\s*\*\*\* LSAERR LAST \*\*\*\s*$') {
            # Round 32: the last history entry (index count-1).
            # Same shape as a fixed entry block; its status and
            # message are the authoritative last entry and
            # override the round 31 shape's in-block values when
            # both appear (they cannot -- one command shape per
            # log -- but last-recorded-wins is the standing
            # rule). A block with no Evaluate line records
            # nothing; the fixed entry for index count-1 then
            # promotes to the last entry after the scan.
            $evals = [System.Collections.Generic.List[pscustomobject]]::new()
            $msg = $null
            for ($j = $i + 1; $j -lt $lines.Count; $j++) {
                if ($lines[$j] -match '^\s*\*\*\* .* \*\*\*\s*$') { break }
                $m = [regex]::Match($lines[$j], 'Evaluate expression:\s*(-?\d+)\s*=\s*([0-9a-fA-F`]+)')
                if ($m.Success) {
                    $evals.Add([pscustomobject]@{ Dec = $m.Groups[1].Value; Hex = $m.Groups[2].Value.Replace('`', '').ToLowerInvariant() })
                    continue
                }
                # Round 33: `du` wraps a message longer than 32
                # UTF-16 chars onto a continuation line (0x40
                # bytes later), each chunk in its own quotes --
                # the first line alone truncates the message
                # (r32: entry 0 showed only
                # "LsapCheckIfMachineIsSecureByDefa"). Join every
                # `du` output line in this block into one
                # message; a message of exactly 32 chars prints
                # an empty continuation (""), which appends
                # nothing. Only address-prefixed `du` lines
                # match, so Evaluate lines and "Couldn't resolve
                # error" lines never contribute.
                $duMatch = [regex]::Match($lines[$j], '^\s*[0-9a-fA-F`]+\s+"([^"]*)"\s*$')
                if ($duMatch.Success) {
                    if ($null -eq $msg) { $msg = $duMatch.Groups[1].Value }
                    else { $msg += $duMatch.Groups[1].Value }
                }
            }
            if ($evals.Count -ge 1) {
                $lowHex = $evals[0].Hex
                if ($lowHex.Length -ge 8) { $lowHex = $lowHex.Substring($lowHex.Length - 8) }
                $result.LsaErrorStatus = [long]([Convert]::ToUInt32($lowHex, 16))
                $result.LsaErrorMessage = $msg
            }
        }
    }
    # Round 32: settle the LSA error history once the whole log
    # has been scanned. The count is the authority: entries at
    # or above it are garbage the fixed reads returned anyway
    # (the command has no branch) and are dropped. Count 0
    # empties everything (the LAST reads returned array[-16]
    # garbage). When the count is unknown (no count reading at
    # all -- every read failed), the entries are left alone:
    # count and entries live or die together, so this is a
    # residual, not a case the command can produce. When the
    # LAST block never arrived (the round 31 shape has no LAST
    # block; a round 32 LAST read failed inside `.catch`), the
    # last entry promotes from the fixed entries -- the fixed
    # block for index count-1 read the same slot.
    if ($null -ne $result.LsaErrorCount) {
        if ($result.LsaErrorCount -eq 0) {
            $result.LsaErrorStatus = $null
            $result.LsaErrorMessage = $null
            $lsaEntries.Clear()
        }
        else {
            $kept = @($lsaEntries | Where-Object { $_.Index -lt $result.LsaErrorCount })
            $lsaEntries.Clear()
            foreach ($keptEntry in $kept) { $lsaEntries.Add($keptEntry) }
            if ($null -eq $result.LsaErrorStatus) {
                $promote = @($lsaEntries | Where-Object { $_.Index -eq ($result.LsaErrorCount - 1) })
                if ($promote.Count -gt 0) {
                    $result.LsaErrorStatus = $promote[0].Status
                    $result.LsaErrorMessage = $promote[0].Message
                }
            }
        }
    }
    $result.LsaErrorEntries = @($lsaEntries | Sort-Object Index)
    $eligibleNt = @()
    if ($ntBlocks.Count -gt 0) {
        $result.NtTerminateHit = $true
        $result.NtTerminateBlocks = @($ntBlocks)
        # Round 30: only lsass + exit 0xC0000001 (3221225473) +
        # a value actually read. Anything else is evidence on
        # its block, never the result.
        $eligibleNt = @($ntBlocks | Where-Object { $_.Process -eq 'lsass.exe' -and $_.ExitCode32 -eq 3221225473 -and $null -ne $_.LastErrorValue })
    }
    if ($eligibleNt.Count -gt 0) {
        $chosenNt = $eligibleNt[$eligibleNt.Count - 1]
        $result.LastErrorValue = $chosenNt.LastErrorValue
        $result.LastErrorSource = 'ntterminate'
    }
    # Round 38: the NTTERMINATE hit -- not the PROCESS EXIT
    # block -- names the dead process. Round 37 proved the
    # PROCESS EXIT scan is structurally blind to a death whose
    # exit block never reached the log: the verdict read
    # smss/winlogon (the last PROCESS EXIT block, r37 kd.log
    # line 371) while the last two NTTERMINATE hits (lines
    # 434/521) were lsass self-terminating (RtlExitUserProcess
    # calls NtTerminateProcess twice, handle 0 then -1, exit
    # 0xC0000001) and their PROCESS EXIT block never arrived --
    # the transport was lost during the fourth hit's command,
    # before the target resumed into PspExitProcess. The
    # NTTERMINATE hit fires at the call, before the exit
    # completes, so it is the earlier and more robust
    # termination event. Rule: the last NTTERMINATE block
    # before the shutdown hit (or the last overall when there
    # is none) decides -- but only when it is a self-termination
    # (handle 0 or -1) with a NONZERO exit code, the shape of
    # an abnormal death. An exit-code-0 call is a normal exit
    # (smss session 0) or a kernel-thread artifact (the round 30
    # bad-read fixture: System, handle -1, exit 0), not
    # evidence of the trigger death. A cross-process kill (any
    # other handle) keeps the PROCESS EXIT derivation, which
    # names the victim via `!process @rdx 0`; with no
    # NTTERMINATE block at all the PROCESS EXIT derivation
    # stands (round 26: wininit terminating lsass has no
    # NTTERMINATE block in its log).
    if ($ntBlocks.Count -gt 0) {
        $shutdownIdxNt = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*\*\*\* NTSHUTDOWNSYSTEM HIT \*\*\*\s*$') { $shutdownIdxNt = $i; break }
        }
        $beforeNt = @($ntBlocks | Where-Object { $shutdownIdxNt -lt 0 -or $_.Index -lt $shutdownIdxNt })
        if ($beforeNt.Count -gt 0) {
            $lastNt = $beforeNt[$beforeNt.Count - 1]
            if ($null -ne $lastNt.Process -and ($lastNt.Handle -eq 0 -or $lastNt.Handle -eq -1) -and $lastNt.ExitCode32 -ne 0) {
                $result.DeadProcess = $lastNt.Process
                $result.DeadProcessKiller = $lastNt.Process
            }
        }
    }
    # Round 21 (seed rerun 21): name the shutdown caller. The
    # NtShutdownSystem breakpoint now runs `!thread`, whose output
    # has an `Owning Process <addr> Image: <name.exe>` line for the
    # calling thread (Microsoft Learn, !thread: "Owning Process"
    # is the process the thread belongs to). Scan only the block
    # from the HIT marker to the `!process` dump header: the `kd>
    # bu ...` command echo contains no such line, and the process
    # dump's own `Image:` lines are a different shape. The `!peb`
    # module list is evidence for the check record (which module
    # the user-mode return address belongs to), not parsed here.
    # No such line (the extension errored) leaves the field empty
    # -- the caller stays unnamed, never guessed.
    if ($result.ShutdownRequested) {
        $shutdownIdx = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*\*\*\* NTSHUTDOWNSYSTEM HIT \*\*\*\s*$') { $shutdownIdx = $i; break }
        }
        if ($shutdownIdx -ge 0) {
            for ($i = $shutdownIdx + 1; $i -lt $lines.Count; $i++) {
                if ($lines[$i] -match '^\s*\*\*\*\* NT ACTIVE PROCESS DUMP \*\*\*\*') { break }
                $m = [regex]::Match($lines[$i], 'Owning Process\s+\S+\s+Image:\s+(\S+)')
                if ($m.Success) { $result.ShutdownCallerProcess = $m.Groups[1].Value; break }
            }
        }
    }
    # Round 26: the panic strings, read at the shutdown hit. The
    # NtShutdownSystem command ends with `.trap @rsp+8; du
    # poi(@rdi+8); du poi(@rsi+8)` -- the trap frame (rsp+8 at the
    # hit, verified in the round 24 and 25 logs) holds the
    # user-mode rdi/rsi, which InitiatePanicSystemShutdown saved
    # from its two PUNICODE_STRING arguments and never overwrites
    # before the NtShutdownSystem call (wininit.exe disassembly,
    # r26-diag/mechanism-note.md). `.trap` sets the register
    # context to the trap frame (Microsoft Learn, .trap: kernel
    # mode only, "sets the register context"), so the two `du`
    # lines print the panic strings -- the same two strings the
    # (deferred) panic breakpoint was meant to read. The scan
    # anchors on the `.trap` output's first line (`ErrCode = `),
    # then takes the same single-token lines the panic scan takes
    # (at most two, in log order). A `du` on a NULL/unreadable
    # pointer prints an error line (spaces) or `????...` --
    # skipped, never guessed. The `.trap` register lines all
    # carry `=` or spaces and cannot match the single-token rule.
    if ($result.ShutdownRequested) {
        $shutdownIdx = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*\*\*\* NTSHUTDOWNSYSTEM HIT \*\*\*\s*$') { $shutdownIdx = $i; break }
        }
        if ($shutdownIdx -ge 0) {
            $trapIdx = -1
            for ($i = $shutdownIdx + 1; $i -lt $lines.Count -and ($i - $shutdownIdx) -le 150; $i++) {
                if ($lines[$i] -match '^\s*\*\*\* .* HIT \*\*\*\s*$') { break }
                if ($lines[$i] -match '^ErrCode = ') { $trapIdx = $i; break }
            }
            if ($trapIdx -ge 0) {
                $strings = [System.Collections.Generic.List[string]]::new()
                for ($i = $trapIdx + 1; $i -lt $lines.Count -and ($i - $trapIdx) -le 20; $i++) {
                    $t = $lines[$i]
                    if ($t -match '^\s*\*\*\* .* HIT \*\*\*\s*$') { break }
                    $s = $t.Trim()
                    if ($strings.Count -lt 2 -and $s -match '^\S+$' -and $s -notmatch '!' -and $s -notmatch '^\?+$' -and $s -notmatch '^\*\*\*' -and $s -notmatch '^0x' -and $s -notmatch '=') {
                        $strings.Add($s)
                    }
                }
                $result.ShutdownStrings = $strings.ToArray()
            }
        }
    }
    # Round 31: the panic-trigger extraction above is DELETED
    # with the panic breakpoint itself (nine rounds deferred,
    # zero产出 -- r31-diag/mechanism-note.md §7). The dead
    # process is already named by the PROCESS EXIT scan and the
    # panic caller by the shutdown block's second `k`.
    $result.BrokeIn = ($markerIdx -ge 0)
    # Bugcheck banner (cdb prints it when it breaks in on the bugcheck):
    #   *** Fatal System Error: 0x0000005a
    #         (0x0000000000000001,0xffff...,0xffff...,0xffffffffc0000428)
    for ($i = 0; $i -lt ($lines.Count - 1); $i++) {
        $m = [regex]::Match($lines[$i], 'Fatal System Error:\s*0x([0-9a-fA-F]+)')
        if (-not $m.Success) { continue }
        $a = [regex]::Match($lines[$i + 1], '\(\s*0x([0-9a-fA-F]+)\s*,\s*0x([0-9a-fA-F]+)\s*,\s*0x([0-9a-fA-F]+)\s*,\s*0x([0-9a-fA-F]+)\s*\)')
        if ($a.Success) {
            $result.BugCheck = [pscustomobject]@{
                BugCheckCode = ('0x{0}' -f $m.Groups[1].Value.ToLowerInvariant())
                Arg1 = ('0x{0}' -f $a.Groups[1].Value.ToLowerInvariant())
                Arg2 = ('0x{0}' -f $a.Groups[2].Value.ToLowerInvariant())
                Arg3 = ('0x{0}' -f $a.Groups[3].Value.ToLowerInvariant())
                Arg4 = ('0x{0}' -f $a.Groups[4].Value.ToLowerInvariant())
            }
            $result.Reason = 'bugcheck banner found in the live KD log'
            break
        }
    }
    if ($markerIdx -ge 0) {
        # Round 36: the five `?` lines the init script prints right
        # after the marker, in fixed order (rcx, rdx, r8, r9,
        # [rsp+0x20]) -- each one is `Evaluate expression: <dec> =
        # <hex>` (the hex may carry a backtick, e.g.
        # fffff986`a5fb7440, and the decimal may be negative for
        # addresses, so the hex side is the value). Only when all
        # five are present: an older log has just the single Arg4
        # `?` line, which must not be misread as the code.
        $evalHex = [System.Collections.Generic.List[string]]::new()
        for ($i = $markerIdx; $i -lt $lines.Count; $i++) {
            $m = [regex]::Match($lines[$i], 'Evaluate expression:\s*-?\d+\s*=\s*([0-9a-fA-F`]+)')
            if ($m.Success) { $evalHex.Add($m.Groups[1].Value.Replace('`', '').ToLowerInvariant()) }
        }
        if ($evalHex.Count -ge 5) {
            $result.KeBugCheckExArgs = [pscustomobject]@{
                Code = ('0x{0}' -f $evalHex[0])
                Arg1 = ('0x{0}' -f $evalHex[1])
                Arg2 = ('0x{0}' -f $evalHex[2])
                Arg3 = ('0x{0}' -f $evalHex[3])
                Arg4 = ('0x{0}' -f $evalHex[4])
            }
        }
        # Path-like lines after the marker are the two `du` outputs
        # (first = Arg2's string, second = Arg3's): a bare string
        # with no whitespace, starting with a backslash. The `r`
        # output lines contain '=' and the `?` output starts with
        # 'Evaluate expression:', so neither can match. For a
        # non-0x5A code the `du` lines are `????????...` (round 35:
        # 0x4C args are not strings) and match nothing here -- the
        # parameters then come from KeBugCheckExArgs above, not
        # from `du`.
        $paths = [System.Collections.Generic.List[string]]::new()
        for ($i = $markerIdx; $i -lt $lines.Count; $i++) {
            $t = $lines[$i].Trim()
            if ($t -match '^\\[^\s]{7,}$') { $paths.Add($t) }
        }
        if ($paths.Count -ge 1) { $result.Arg2String = $paths[0] }
        if ($paths.Count -ge 2) { $result.Arg3String = $paths[1] }
        if ($null -eq $result.BugCheck) {
            if ($null -ne $result.KeBugCheckExArgs) {
                $result.Reason = ('the KeBugCheckEx breakpoint fired (code {0}, Arg1 {1} from the entry registers), but no bugcheck banner followed (cdb was killed before the banner, or the breakpoint fired on a different path)' -f $result.KeBugCheckExArgs.Code, $result.KeBugCheckExArgs.Arg1)
            }
            else {
                $result.Reason = 'the KeBugCheckEx breakpoint fired, but no bugcheck banner followed (cdb was killed before the banner, or the breakpoint fired on a different path)'
            }
        }
    }
    elseif ($null -eq $result.BugCheck) {
        if (-not $result.Connected) {
            if ($Content -match 'Waiting to reconnect|Waiting for reconnect|could not connect|Connection refused') {
                if ($Transport -eq 'kdnet') {
                    $result.Reason = 'KD never connected to the guest (kdnet: kd.exe got no OFFER on its UDP port -- check the BCD net settings and the QEMU NIC)'
                }
                else {
                    $result.Reason = 'KD never connected to the guest (cdb could not reach the QEMU serial TCP port)'
                }
            }
            else {
                $result.Reason = 'KD never connected to the guest (no "Connected to Windows" in the log)'
            }
        }
        else {
            if ($result.InitStarted) {
                # The round 30 init script echoes its own progress,
                # so the log itself says where the session stopped.
                # Round 21: G ISSUED only prints if a later
                # break-in resumes the script tail -- its absence
                # with BU ISSUED present does NOT mean `g` never
                # got through (round 20: BU ISSUED present, G
                # ISSUED absent, yet the target resumed and the
                # shutdown breakpoint fired). BU ISSUED sits on the
                # line right before `g`, so reaching it means the
                # script reached `g`.
                if ($result.InitGIssued) {
                    if ($result.InitBuIssued) {
                        $result.Reason = 'KD connected and the init script ran (g issued), but the KeBugCheckEx breakpoint never fired (the guest never bugchecked, or the breakpoint did not resolve)'
                    }
                    else {
                        # Round 34: the script has the `bu` line
                        # again, so G ISSUED with no BU ISSUED is
                        # not a minimal script -- the breakpoint
                        # section never echoed (the transport dropped
                        # mid-script, or this is an older log from
                        # the round 33 minimal script).
                        $result.Reason = 'KD connected and the init script ran (g issued), but the KeBugCheckEx breakpoint was never armed (no BU ISSUED in the log -- the script was interrupted, or this is an older log without the breakpoint)'
                    }
                }
                else {
                    if ($result.InitBuIssued) {
                        if ($result.ShutdownRequested -or $result.PowerWriteHit) {
                            $result.Reason = 'KD connected and the init script armed the breakpoints; g was issued (a shutdown breakpoint fired later), but the G ISSUED marker never printed (it only prints if a later break-in resumes the script tail)'
                        }
                        else {
                            $result.Reason = 'KD connected and the init script armed the breakpoints (BU ISSUED) and reached g; the G ISSUED marker never printed (it only prints if a later break-in resumes the script tail -- its absence does not mean g never got through)'
                        }
                    }
                    else {
                        $result.Reason = 'KD connected and the init script started, but g was never issued (the transport dropped while the script ran)'
                    }
                }
            }
            else {
                $result.Reason = 'KD connected, but the KeBugCheckEx breakpoint never fired (the guest never bugchecked, or the breakpoint did not resolve)'
            }
        }
    }
    return $result
}

function Get-CleanKdVerdictEvidence {
    # Round 32: the evidence half of the verdict -- the dead
    # process, who terminated it, the last error the exiting
    # thread carried, and the LSA init error with its history.
    # Pure function on a ConvertFrom-CleanKdLog result: the
    # evidence does NOT depend on whether a shutdown was
    # captured, so both the shutdown throw and the black-screen
    # throw call it. It returns '' when the parser recorded
    # nothing. The shutdown caller and the panic trigger stay
    # OUT of this helper: they only exist when a shutdown was
    # actually captured, so they stay inside the shutdown gate.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $KdShutdown
    )
    $evidence = ''
    # Round 24: name the dead process when the parser found
    # one -- the last process exit before the shutdown hit
    # (or the last exit overall when no shutdown was
    # captured). Round 26: also name who terminated it, when
    # the exit breakpoint's !thread caught the killer.
    if ($KdShutdown.DeadProcess) {
        $evidence = ('; dead process (last exit before shutdown): {0}' -f $KdShutdown.DeadProcess)
        if ($KdShutdown.DeadProcessKiller) {
            $evidence += ('; terminated by {0}' -f $KdShutdown.DeadProcessKiller)
        }
    }
    # Round 48: when the dead process is NOT lsass and no
    # NTTERMINATE block captured an lsass exit at all, say so
    # explicitly -- the round 47 verdict read smss/winlogon
    # only because the transport died at the lsass NTLOADKEY
    # entry and the lsass exit never reached the log; without
    # this line a reader can mistake the smss label for the
    # failure point moving. The annotation is factual (no
    # lsass block in the log), not a claim that lsass died,
    # and it does not change the dead-process rule (round 38).
    if ($KdShutdown.DeadProcess -and $KdShutdown.DeadProcess -ne 'lsass.exe') {
        $ntBlocks = $KdShutdown.NtTerminateBlocks
        if ($null -eq $ntBlocks) { $ntBlocks = @() }
        $lsassBlocks = @($ntBlocks | Where-Object { $_.Process -eq 'lsass.exe' })
        if ($lsassBlocks.Count -eq 0) {
            $evidence += '; lsass exit not captured in kd.log'
        }
    }
    # Round 29: name the last error the exiting thread
    # carried, when the NtTerminateProcess / PspExitProcess
    # read actually produced a non-zero value (0 means
    # LastError was never set -- not evidence -- so it stays
    # out of the verdict).
    if ($KdShutdown.LastErrorValue) {
        $evidence += ('; last error at exit: 0x{0:x8} ({1})' -f $KdShutdown.LastErrorValue, $KdShutdown.LastErrorSource)
    }
    # Round 31: name the LSA init error when the
    # NtTerminateProcess breakpoint read the lsasrv error
    # history (LsapSetErrorInfo): the last entry's status and
    # message name the failing sub-call inside LsapInitLsa.
    # A count of 0 means the history is empty -- the failure
    # is NOT in LsapInitLsa -- and is worth naming too, so the
    # check record can tell "empty" from "unreadable" (no
    # LSAERR block at all). Round 32: also list the history
    # entries BEFORE the last one (the last entry is already
    # named by the lsa init error line); an entry with no
    # message (its `du` failed) is listed by status alone.
    # A count > 0 with no status at all (the LAST read failed
    # and no fixed entry promoted) is named as unreadable
    # instead of formatting a null status as 0x00000000.
    if ($KdShutdown.LsaErrorRecorded) {
        if ($KdShutdown.LsaErrorCount -gt 0) {
            if ($null -ne $KdShutdown.LsaErrorStatus) {
                if ($KdShutdown.LsaErrorMessage) {
                    $evidence += ('; lsa init error: 0x{0:x8} ({1})' -f $KdShutdown.LsaErrorStatus, $KdShutdown.LsaErrorMessage)
                }
                else {
                    $evidence += ('; lsa init error: 0x{0:x8} (message unreadable)' -f $KdShutdown.LsaErrorStatus)
                }
            }
            else {
                $evidence += '; lsa init error: status unreadable'
            }
            $earlier = @($KdShutdown.LsaErrorEntries | Where-Object { $_.Index -lt ($KdShutdown.LsaErrorCount - 1) })
            if ($earlier.Count -gt 0) {
                $parts = @()
                foreach ($entry in $earlier) {
                    if ($entry.Message) {
                        $parts += ('[{0}] 0x{1:x8} ({2})' -f $entry.Index, $entry.Status, $entry.Message)
                    }
                    else {
                        $parts += ('[{0}] 0x{1:x8}' -f $entry.Index, $entry.Status)
                    }
                }
                $evidence += ('; lsa error history: {0}' -f ($parts -join '; '))
            }
        }
        else {
            $evidence += '; lsa init error history empty (count 0)'
        }
    }
    return $evidence
}

function Test-CleanKdLsassExited {
    # Round 32: true when the KD log shows lsass.exe exiting
    # (a `*** PROCESS EXIT ***` block whose `Image:` line names
    # lsass.exe within 100 lines -- the same window the parser
    # uses). Pure predicate on the log file; never throws. The
    # grace wait uses it: lsass exiting means the panic
    # shutdown is imminent, so a log that ends right after the
    # exit is worth waiting on instead of failing at once.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $KdLogPath
    )
    if (-not (Test-Path -LiteralPath $KdLogPath)) { return $false }
    try {
        $lines = Get-Content -LiteralPath $KdLogPath -ErrorAction Stop
    }
    catch {
        return $false
    }
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\*\*\* PROCESS EXIT \*\*\*\s*$') {
            for ($j = $i + 1; $j -lt $lines.Count -and ($j - $i) -le 100; $j++) {
                if ($lines[$j] -match '^\s*\*\*\* .* \*\*\*\s*$') { break }
                $m = [regex]::Match($lines[$j], '^\s*Image:\s+(\S+)\s*$')
                if ($m.Success) {
                    if ($m.Groups[1].Value -eq 'lsass.exe') { return $true }
                    break
                }
            }
        }
    }
    return $false
}

function Wait-CleanKdShutdown {
    # Round 32: after the screenshot loop, give the guest a
    # grace period to reach NtShutdownSystem when lsass has
    # already exited but no shutdown hit has landed yet. Round
    # 31's log ended right after the lsass exit: the guest was
    # still alive and idle at the window's end, and the
    # NtTerminateProcess breakpoint's `.reload /user` + LSAERR
    # reads had stretched the guest's wall-clock timeline past
    # the fixed screenshot window (r32-diag/mechanism-note.md
    # §2). The wait polls the kd.log file for the shutdown
    # marker (or the HAL power-write marker -- either proves
    # the shutdown path was captured) and returns $true as
    # soon as one lands, $false on timeout. It only waits when
    # lsass has exited and no shutdown has landed: a guest
    # still booting (no lsass exit) or an already-captured
    # shutdown returns at once, so the common case costs 0
    # seconds and the worst case costs TimeoutSec (90). The
    # marker match is anchored to the exact `.echo` output line
    # -- the `kd> bu ...` command echo in the log carries the
    # same text inside its quotes and must not count. Pure
    # poller on the log file; never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $KdLogPath,
        [int] $TimeoutSec = 90,
        [int] $PollIntervalSec = 5
    )
    if (-not (Test-Path -LiteralPath $KdLogPath)) { return $false }
    $deadline = (Get-Date) + [TimeSpan]::FromSeconds($TimeoutSec)
    $waitLogged = $false
    while ($true) {
        $hit = $false
        try {
            foreach ($line in (Get-Content -LiteralPath $KdLogPath -ErrorAction Stop)) {
                if ($line -match '^\s*\*\*\* (NTSHUTDOWNSYSTEM|HALPPOWERWRITERESETCOMMAND) HIT \*\*\*\s*$') { $hit = $true; break }
            }
        }
        catch {
            return $false
        }
        # The hit check comes first: an already-captured
        # shutdown returns at once even when the log holds no
        # lsass exit (e.g. a winlogon-initiated shutdown).
        if ($hit) { return $true }
        # No hit yet: only a guest whose lsass already exited
        # is worth waiting on -- anything else is still
        # booting, so waiting would burn the timeout.
        if (-not (Test-CleanKdLsassExited -KdLogPath $KdLogPath)) { return $false }
        if ((Get-Date) -ge $deadline) { return $false }
        # Round 33: one explicit line when the wait is actually
        # triggered (lsass exited, no shutdown hit yet), so the
        # check record can confirm the wait ran instead of
        # inferring it from a silent gap in the job log (round
        # 32: 46 quiet seconds). The line prints once, on the
        # first poll, and states the trigger plus the wait
        # budget; the waited duration is measurable from the
        # job-log timestamps around it, and the outcome (hit
        # landed / timed out) is in the kd.log marker and the
        # verdict that follow.
        if (-not $waitLogged) {
            Write-Host ("shutdown grace wait: lsass exited, no NTSHUTDOWNSYSTEM/HALPPOWERWRITERESETCOMMAND hit yet -- waiting up to {0}s, poll every {1}s" -f $TimeoutSec, $PollIntervalSec)
            $waitLogged = $true
        }
        Start-Sleep -Seconds $PollIntervalSec
    }
}

function Test-CleanKdTransportLost {
    # Round 48: true when the KD log shows the debugger transport
    # died -- kd.exe writes 'The transport connection between
    # host kernel debugger and target Windows seems lost.' into
    # the log when the connection drops (round 43/45/46/47: the
    # line appears in every observed transport loss). After it,
    # the log will never gain new evidence, so a grace wait
    # polling it is waiting on a dead log (round 47: the log
    # truncated at the lsass NTLOADKEY entry and the 120 s wait
    # that followed ran the full timeout for nothing). Pure
    # predicate on the log file; never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $KdLogPath
    )
    if (-not (Test-Path -LiteralPath $KdLogPath)) { return $false }
    try {
        $lines = Get-Content -LiteralPath $KdLogPath -ErrorAction Stop
    }
    catch {
        return $false
    }
    foreach ($line in $lines) {
        if ($line -match 'The transport connection between host kernel debugger and target Windows seems lost') { return $true }
    }
    return $false
}

function Test-CleanKdLogStale {
    # Round 49: true when the KD log has not grown since a
    # baseline taken at $Since -- no new evidence is arriving.
    # The round 48 transport check reads the lost line, which
    # lags the debugger state (kd.exe's `-logo` output is
    # block-buffered; round 48's lost line landed in the file
    # ~3 min after the transport died, so the wait ran its
    # full 120 s for nothing). File growth does not lag: as
    # long as kd.exe writes, the log grows (size or
    # LastWriteTime moves); when both are unchanged for
    # StaleAfterSec, the debugger has gone quiet. The stale
    # clock starts when the wait starts ($Since), not at the
    # file's LastWriteTime -- the mtime itself is buffered.
    # A missing or unreadable log is never stale (the caller
    # returns false on a missing log anyway). Pure predicate
    # on the log file; never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $KdLogPath,

        [Parameter(Mandatory)]
        [long] $BaselineLength,

        [Parameter(Mandatory)]
        [datetime] $BaselineLastWriteTime,

        [Parameter(Mandatory)]
        [datetime] $Since,

        [int] $StaleAfterSec = 90
    )
    if (-not (Test-Path -LiteralPath $KdLogPath)) { return $false }
    try {
        $current = Get-Item -LiteralPath $KdLogPath -ErrorAction Stop
    }
    catch {
        return $false
    }
    if ($current.Length -ne $BaselineLength -or $current.LastWriteTime -ne $BaselineLastWriteTime) { return $false }
    return ((Get-Date) - $Since).TotalSeconds -ge $StaleAfterSec
}

function Wait-CleanKdLsassExit {
    # Round 45: after the screenshot loop, give the guest a grace
    # period to reach the lsass exit when the KD log does not have
    # one yet. Round 44's log ended after the 2nd smss exit: the
    # screen gate fired ~178 s after the breakpoints were set, the
    # guest was still frozen inside the 2nd smss PROCESS EXIT
    # command, and QEMU was quit before lsass ever died -- so the
    # round 44 (b) plan (decide A/B/C from LSAERR) never got its
    # input. The round 32 grace wait only fires AFTER lsass exited
    # (its trigger is "lsass exited, no shutdown hit yet"); this
    # one fires BEFORE it -- the complementary trigger. It polls
    # the kd.log file for the lsass exit (Test-CleanKdLsassExited:
    # a `*** PROCESS EXIT ***` block naming lsass.exe) or a
    # shutdown marker (either proves the shutdown path was
    # captured, and the shutdown branch below handles it) and
    # returns $true as soon as one lands, $false on timeout. It
    # only waits when the caller already decided the round is
    # heading for the black-screen gate (the caller gates on
    # $blackScreenError); a missing log (control pass) or an
    # exited QEMU returns at once, so the common case costs 0
    # seconds and the worst case costs TimeoutSec (120). The
    # marker match is anchored to the exact `.echo` output line --
    # the `kd> bu ...` command echo in the log carries the same
    # text inside its quotes and must not count. Pure poller on
    # the log file; never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $KdLogPath,

        [int] $TimeoutSec = 120,

        [int] $PollIntervalSec = 5,

        [int] $StaleAfterSec = 90,

        [System.Diagnostics.Process] $QemuProcess
    )
    if (-not (Test-Path -LiteralPath $KdLogPath)) { return $false }
    # Round 48: the lsass exit / shutdown hit win over the
    # transport check -- evidence already in the log means the
    # wait's job is done. Only when neither landed does a dead
    # transport mean "skip the wait": no new evidence will ever
    # arrive (round 47: the log truncated at the lsass
    # NTLOADKEY entry and the 120 s wait that followed ran the
    # full timeout for nothing).
    if (Test-CleanKdLsassExited -KdLogPath $KdLogPath) { return $true }
    $shutdownLanded = $false
    try {
        foreach ($line in (Get-Content -LiteralPath $KdLogPath -ErrorAction Stop)) {
            if ($line -match '^\s*\*\*\* (NTSHUTDOWNSYSTEM|HALPPOWERWRITERESETCOMMAND) HIT \*\*\*\s*$') { $shutdownLanded = $true; break }
        }
    }
    catch {
        return $false
    }
    if ($shutdownLanded) { return $true }
    if (Test-CleanKdTransportLost -KdLogPath $KdLogPath) {
        Write-Host 'KD evidence grace wait skipped: transport already lost in micpe-kd.log (no new evidence will arrive)'
        return $false
    }
    # Round 49: the round 48 transport check never fired --
    # the lost line lags the debugger state (kd.exe's `-logo`
    # output is block-buffered; round 48's lost line landed
    # in the file ~3 min after the transport died), so a dead
    # transport is invisible in the file while the wait runs.
    # File growth is the signal that does not lag: as long as
    # kd.exe writes, the log grows; when it stops growing,
    # no new evidence is arriving. The stale clock starts
    # when the wait starts (not at the file's LastWriteTime --
    # the mtime itself is buffered), and any growth resets it.
    $staleBaseline = $null
    try {
        $staleBaseline = Get-Item -LiteralPath $KdLogPath -ErrorAction Stop
    }
    catch {
        return $false
    }
    $staleBaselineLength = $staleBaseline.Length
    $staleBaselineLastWriteTime = $staleBaseline.LastWriteTime
    $staleSince = Get-Date
    $deadline = (Get-Date) + [TimeSpan]::FromSeconds($TimeoutSec)
    $waitLogged = $false
    while ($true) {
        if (Test-CleanKdLsassExited -KdLogPath $KdLogPath) { return $true }
        $hit = $false
        try {
            foreach ($line in (Get-Content -LiteralPath $KdLogPath -ErrorAction Stop)) {
                if ($line -match '^\s*\*\*\* (NTSHUTDOWNSYSTEM|HALPPOWERWRITERESETCOMMAND) HIT \*\*\*\s*$') { $hit = $true; break }
            }
        }
        catch {
            return $false
        }
        if ($hit) { return $true }
        # Round 48: the transport can die DURING the wait --
        # each poll re-checks, so the wait returns at once
        # instead of burning the timeout. The exit/hit checks
        # above run first: evidence already in the log still
        # wins over the transport check.
        if (Test-CleanKdTransportLost -KdLogPath $KdLogPath) {
            Write-Host 'KD evidence grace wait aborted: transport lost during the wait (no new evidence will arrive)'
            return $false
        }
        # Round 49: stale-log abort -- the transport check
        # above reads the lost line, which lags; growth does
        # not. Any growth since the baseline resets the clock
        # (the lsass exit is itself growth, so a landing exit
        # can never be cut off by this check); stillness for
        # StaleAfterSec means the debugger has gone quiet and
        # the wait is burning time for nothing. The exit/hit
        # checks above run first: evidence already in the log
        # still wins over the stale check.
        if (Test-CleanKdLogStale -KdLogPath $KdLogPath -BaselineLength $staleBaselineLength -BaselineLastWriteTime $staleBaselineLastWriteTime -Since $staleSince -StaleAfterSec $StaleAfterSec) {
            Write-Host ("KD evidence grace wait aborted: micpe-kd.log has not grown for {0}s (no new evidence is arriving)" -f $StaleAfterSec)
            return $false
        }
        $currentLog = $null
        try {
            $currentLog = Get-Item -LiteralPath $KdLogPath -ErrorAction Stop
        }
        catch {
            return $false
        }
        if ($currentLog.Length -ne $staleBaselineLength -or $currentLog.LastWriteTime -ne $staleBaselineLastWriteTime) {
            $staleBaselineLength = $currentLog.Length
            $staleBaselineLastWriteTime = $currentLog.LastWriteTime
            $staleSince = Get-Date
        }
        if ($null -ne $QemuProcess -and $QemuProcess.HasExited) { return $false }
        if ((Get-Date) -ge $deadline) { return $false }
        # Round 33: one explicit line when the wait is actually
        # triggered (no lsass exit yet), so the check record can
        # confirm the wait ran instead of inferring it from a
        # silent gap in the job log. The line prints once, on the
        # first poll, and states the trigger plus the wait budget;
        # the waited duration is measurable from the job-log
        # timestamps around it, and the outcome (lsass exit landed
        # / timed out) is in the kd.log marker and the verdict
        # that follow.
        if (-not $waitLogged) {
            Write-Host ("KD evidence grace wait: no lsass exit in micpe-kd.log yet -- waiting up to {0}s for the lsass exit, poll every {1}s" -f $TimeoutSec, $PollIntervalSec)
            $waitLogged = $true
        }
        Start-Sleep -Seconds $PollIntervalSec
    }
}

function Test-CleanKdBugcheckCaptured {
    # Round 36: true when the live KD log proves the debugger
    # captured a bugcheck -- 'Connected to Windows' AND the
    # KeBugCheckEx breakpoint fired (*** KEBUGCHECKEX HIT ***) or
    # the bugcheck banner appeared. A merely-connected session
    # (guest never bugchecked) is NOT a capture, and a missing log
    # (control pass, or the debugger never started) is not one
    # either. Pure predicate on the log file; never throws.
    [CmdletBinding()]
    param(
        [string] $KdLogPath,

        [ValidateSet('serial', 'kdnet')]
        [string] $KdTransport = 'serial'
    )

    if (-not $KdLogPath -or -not (Test-Path -LiteralPath $KdLogPath)) { return $false }
    $content = Get-Content -LiteralPath $KdLogPath -Raw -ErrorAction SilentlyContinue
    if ([string]::IsNullOrWhiteSpace($content)) { return $false }
    $parsed = ConvertFrom-CleanKdLog -Content $content -Transport $KdTransport
    return ($parsed.Connected -and ($parsed.BrokeIn -or ($null -ne $parsed.BugCheck)))
}

function Test-CleanBlackScreenRecapture {
    # Round 41: decide whether the last screenshot deserves one more
    # capture. Pure function so the decision is unit-testable.
    # - The last shot is 'Boot' (pure black) AND QEMU is still running:
    #   re-capture once after a short wait -- round 40's control pass
    #   ended on a pure-black shot-07 with no BSOD captured, so the
    #   failure mode was unconfirmable from screenshots alone (and the
    #   round 40 report could not say whether 0x5A was still there).
    # - Anything else rendered (BSOD, desktop, LogonUI, TianoCore with
    #   content): no re-capture -- the evidence is already there.
    # - QEMU exited: the monitor is dead, a re-capture cannot work.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string] $LastClassification,

        [bool] $QemuRunning = $true
    )

    return ($LastClassification -eq 'Boot') -and $QemuRunning
}

function Get-CleanBlackScreenGateError {
    # Round 36: the black-screen gate's verdict, as a pure
    # function so the exemption is unit-testable. Returns $null
    # when there is no black-screen failure to report, otherwise
    # the error message the caller throws.
    # - Not every shot 'Boot' (something rendered: LogonUI, a
    #   desktop, a BSOD handled by the blue-screen gate above):
    #   no black-screen failure.
    # - Every shot 'Boot' AND live KD captured a bugcheck
    #   (-KdCaptured): NO black-screen failure -- the guest did not
    #   stall at firmware, it bugchecked under the debugger, which
    #   never draws a BSOD. The caller fails the round on the
    #   captured bugcheck instead (see the gate below); the black
    #   screen must not be the verdict, or every future round in
    #   which KD catches a bugcheck would be mislabelled "boot
    #   stalled at firmware".
    # - Every shot 'Boot' and no capture: the original black-screen
    #   failure (boot stalled at firmware / no display output).
    #   Round 20 (seed rerun 20): a shot with any non-black pixel
    #   rendered something -- in r17-r19 shot-01 was the TianoCore
    #   firmware screen (black 99%) and only shot-02..08 were pure
    #   black, so "every screenshot is a black screen" mislabels
    #   the round (r18 lesson). Only all-100%-black is "every
    #   screenshot is a black screen". A classification object
    #   without a BlackFraction property counts as pure black, so
    #   the round 36 test shape keeps the old message. The lookup
    #   goes through .PSObject.Properties: this file runs under
    #   Set-StrictMode -Version Latest, where a direct
    #   $_.BlackFraction read on an object without that property
    #   throws PropertyNotFoundException (probe-confirmed).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]] $Classifications,

        [bool] $KdCaptured = $false
    )

    if ($Classifications.Count -eq 0) { return $null }
    if (@($Classifications | Where-Object { $_.Classification -ne 'Boot' }).Count -gt 0) { return $null }
    if ($KdCaptured) { return $null }
    $firmwareRendered = @($Classifications | Where-Object {
        $bf = $_.PSObject.Properties['BlackFraction']
        ($null -ne $bf) -and ($bf.Value -lt 1)
    }).Count -gt 0
    # Round 21 (seed rerun 21): a non-black shot at index 2 or
    # later (shot-03 onward) means boot progressed past firmware
    # -- in round 20 shot-03 carried the Windows spinner (a white
    # arc / dot under the TianoCore frame) before going black, so
    # "only the firmware screen rendered, then black" mislabels
    # it. A non-black shot only at index 0-1 is the firmware screen
    # itself (round 20: shot-02 was still TianoCore); only that
    # case kept the firmware wording.
    # Round 43: that wording is now wrong too. The spinner moved
    # earlier -- r41 KD shot-02 carries a white dot, r42 control
    # shot-02 carries the spinner arc -- and the 40x40
    # BlackFraction sampler cannot tell a spinner dot from the
    # firmware screen (a dot is 0-2 sample points), so the
    # firmware branch mislabels in practice. Both branches now
    # take the spinner wording; the verdict (fail) is unchanged,
    # only the description is corrected. A future pixel-diff
    # between shot-01 and shot-02 could split them again.
    $spinnerRendered = $false
    for ($i = 2; $i -lt $Classifications.Count; $i++) {
        $bf = $Classifications[$i].PSObject.Properties['BlackFraction']
        if (($null -ne $bf) -and ($bf.Value -lt 1)) { $spinnerRendered = $true; break }
    }
    if ($spinnerRendered) {
        return 'QEMU screen check failed: firmware screen, then a brief spinner, then black (TianoCore firmware; boot progressed past firmware into Windows boot, then no display output); the system never reached LogonUI'
    }
    if ($firmwareRendered) {
        return 'QEMU screen check failed: firmware screen, then a brief spinner, then black (TianoCore firmware; boot progressed past firmware into Windows boot, then no display output); the system never reached LogonUI'
    }
    return 'QEMU screen check failed: every screenshot is a black screen (boot stalled at firmware / no display output); the system never reached LogonUI'
}

function Invoke-CleanCrashDumpCapture {
    # Round 22: after QEMU exits, convert the dump disk back to VHDX,
    # attach it, and read the dedicated dump file the blue screen was
    # supposed to write. Never throws: a missing dump file is itself the
    # finding (dump stack not ready at IopLoadDriver, or the wrong drive
    # letter), and it is written to micpe-bugcheck.txt either way. The
    # caller runs this in the finally block so it runs even when the
    # screen gate threw (a blue screen is exactly when the dump matters).
    # Round 22 fix: the round 21 read-back failed with "drive Z: never
    # appeared" because the diskpart attach script ran `assign` with no
    # volume selected (attach selects the disk, not a volume) and
    # discarded diskpart's output, so the failure was invisible; the
    # converted VHDX was then deleted, destroying the evidence. The
    # attach now selects partition 1 first, captures diskpart's output,
    # polls for the letter, falls back to VHD (vpc) if the VHDX will
    # not attach, and preserves the converted disk file for upload
    # instead of deleting it.
    # Round 23: the round 22 attach never ran -- diskpart failed at
    # `attach vdisk` on both formats ("must be uncompressed and
    # unencrypted and must not be sparse": qemu-img's output is
    # sparse), so the select-partition fix was never tested. The
    # conversion now materializes the file with a plain copy
    # (ConvertTo-CleanDeSparseDisk) and the .vhdx is no longer deleted
    # on the VHD fallback (round 22 deleted it, so the artifact and
    # the Release only ever got the .vhd). A guest-memory ELF dump
    # (Invoke-CleanGuestMemoryDump, taken while the guest is halted on
    # the blue screen) can be passed in as -ElfPath: when the disk
    # produced no parameters, the ELF is scanned with Rizin
    # (Invoke-CleanElfBugCheckScan) as the alternative source. The
    # ELF is deleted after the scan -- 4 GB cannot leave the runner
    # (Release caps assets at ~1.9 GB).
    # Round 24: the round 23 capture died AFTER a successful attach
    # with "The property 'Length' cannot be found on this object" --
    # the volume-contents line read .Length on "System Volume
    # Information", which is a directory (DirectoryInfo has no
    # .Length; StrictMode turns the read into a throw). The listing
    # is now Format-CleanVolumeContents (directories shown as such),
    # and Add-CleanVolumeList runs on every attach success plus in
    # the catch -- rounds 22-23 only wired it into the three attach
    # failure paths, so the promised Get-Volume diagnosis never
    # appeared in micpe-bugcheck.txt. The disk's MBR signature is
    # read at the start of the capture and searched for in the ELF:
    # found = the guest read this disk's MBR (enumerated); absent =
    # the guest never got that far, and the drive-letter question is
    # moot for a bugcheck this early. The ELF scan also validates
    # the core dump's program headers first and validates up to
    # 200 loose hits (round 23 examined only 10 of 125).
    [CmdletBinding()]
    param(
        [string] $Qcow2Path,

        [Parameter(Mandatory = $true)]
        [string] $QemuImgPath,

        [Parameter(Mandatory = $true)]
        [string] $WorkDir,

        [string] $RizinVersion = 'v0.9.1',

        [string] $ElfPath,

        # Round 26: the live KD session log (cdb.exe -logo). Parsed
        # first, before the disk path: it is the most direct evidence
        # (the kernel's own bugcheck banner), and when it yields a
        # BugCheck the ELF scan is skipped like a good disk dump.
        [string] $KdLogPath,

        # Round 27: the pre-flight probe summary (micpe-kd-probe.txt)
        # and the real session's console files. They are the evidence
        # when cdb died before the -logo file was opened (round 26:
        # no log, no output, only the exit code).
        [string] $KdProbePath,

        [string] $KdConsoleOutPath,

        [string] $KdConsoleErrPath,

        # Round 29: the debugger binary the live session ran
        # ('kd.exe' / 'cdb.exe'; empty when no session ran) and the
        # QEMU monitor status queried before 'quit'. Both ride the
        # report so the round 28 freeze has a second witness.
        [string] $KdDebuggerName,

        [AllowEmptyCollection()]
        [string[]] $MonitorStatus,

        # Round 30: the symbol pre-stage summary
        # (micpe-symbol-prestage.txt) -- whether the kernel PDB was
        # already in the local cache when the KD session started.
        # Empty when the pre-stage was skipped (no-KD control pass).
        [string] $SymbolPrestagePath,

        # Round 34: KD transport, so the KD log parser names the
        # right failure side (serial TCP port vs kdnet UDP OFFER).
        [ValidateSet('serial', 'kdnet')]
        [string] $KdTransport = 'serial'
    )

    $reportPath = Join-Path $WorkDir 'micpe-bugcheck.txt'
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('MICPE crash-dump capture (round 21: 0x5A bugcheck parameters)')
    if ($Qcow2Path) { $lines.Add(('QEMU dump disk: {0}' -f $Qcow2Path)) }
    # Round 24: the drive letter the dump is expected on. This is the
    # DESIGN expectation, not an observation -- the disk is
    # if=ide,index=0 (the first fixed disk; the CD-ROM is the second
    # drive) and WinPE's own RAM disk is X:, so the first fixed disk
    # should be C: in the guest and DedicatedDumpFile (C:\...) should
    # land on it. The volume listing and the MBR-signature search
    # below are the observation that tests this expectation; if they
    # say otherwise, this line is the claim being falsified.
    $lines.Add('expected drive letter: C: (dump disk is if=ide,index=0, the first fixed disk; WinPE''s own RAM disk is X: -- design expectation, not an observation)')
    # Round 29: the QEMU monitor status queried before 'quit' (info
    # status / info registers / info vcpus) -- the second witness for
    # the round 28 firmware freeze, next to the screenshots. Present
    # even when there is no KD log and no dump disk.
    if ($MonitorStatus -and $MonitorStatus.Count -gt 0) {
        $lines.Add('--- QEMU monitor status (queried before quit) ---')
        foreach ($ml in $MonitorStatus) { $lines.Add($ml) }
    }
    # Round 30: the symbol pre-stage outcome (was the kernel PDB
    # already in the local cache when the KD session started?). The
    # summary file is written by Invoke-CleanSymbolPrestage even when
    # the pre-stage failed, so a missing file here means the
    # pre-stage never ran (control pass, or an older script).
    if ($SymbolPrestagePath -and (Test-Path -LiteralPath $SymbolPrestagePath)) {
        $preContent = Get-Content -LiteralPath $SymbolPrestagePath -Raw -ErrorAction SilentlyContinue
        if ($preContent) {
            $lines.Add('--- symbol pre-stage (round 34, ntkrnlmp.pdb) ---')
            foreach ($pl in ($preContent -split "`r`n|`n")) {
                if ($pl.Trim() -ne '') { $lines.Add(('  {0}' -f $pl)) }
            }
        }
    }
    $result = [pscustomobject]@{ DumpFound = $false; BugCheck = $null; ReportPath = $reportPath; DiskPath = $null }
    # Round 26: parse the live KD log first (before the disk path,
    # and outside the try so it runs even when there is no dump disk
    # to read back -- the early return below still runs the finally,
    # which writes these lines). The caller kills cdb before calling
    # this function, so the log is complete.
    if ($KdLogPath) {
        if (Test-Path -LiteralPath $KdLogPath) {
            $kdContent = Get-Content -LiteralPath $KdLogPath -Raw -ErrorAction SilentlyContinue
            $kdParsed = ConvertFrom-CleanKdLog -Content ($kdContent -as [string]) -Transport $KdTransport
            $kdHeader = if ($KdDebuggerName) { ('--- live KD session ({0}) ---' -f $KdDebuggerName) } else { '--- live KD session ---' }
            $lines.Add($kdHeader)
            if ($null -ne $kdParsed.BugCheck) {
                $lines.Add(('RESULT (live KD): BugCheckCode={0} Arg1={1} Arg2={2} Arg3={3} Arg4={4}' -f $kdParsed.BugCheck.BugCheckCode, $kdParsed.BugCheck.Arg1, $kdParsed.BugCheck.Arg2, $kdParsed.BugCheck.Arg3, $kdParsed.BugCheck.Arg4))
                $result.BugCheck = $kdParsed.BugCheck
                $result.DumpFound = $true
                if ($kdParsed.Arg2String) { $lines.Add(('Arg2 (service registry path, live KD): {0}' -f $kdParsed.Arg2String)) }
                if ($kdParsed.Arg3String) { $lines.Add(('Arg3 (driver image path, live KD): {0}' -f $kdParsed.Arg3String)) }
                # Round 36: the KeBugCheckEx call's own arguments
                # (from the entry registers) -- NOT the same numbers
                # as the banner above (the banner is the hard-error
                # arguments; these are the KeBugCheckEx call). For
                # round 35: Code 0x4c, Arg1 0xc000021a -- the banner
                # alone (0xc000021a with Arg2 0xffffffffc0000428)
                # does not say which KeBugCheckEx code produced it.
                if ($null -ne $kdParsed.KeBugCheckExArgs) {
                    $lines.Add(('RESULT (live KD, KeBugCheckEx args): Code={0} Arg1={1} Arg2={2} Arg3={3} Arg4={4}' -f $kdParsed.KeBugCheckExArgs.Code, $kdParsed.KeBugCheckExArgs.Arg1, $kdParsed.KeBugCheckExArgs.Arg2, $kdParsed.KeBugCheckExArgs.Arg3, $kdParsed.KeBugCheckExArgs.Arg4))
                }
            }
            else {
                $lines.Add(('live KD produced no bugcheck parameters: {0}' -f $kdParsed.Reason))
                # Note: '-or' on strings returns a Boolean in
                # PowerShell, so the fallback needs an explicit if --
                # ($KdDebuggerName -or 'the debugger') would print
                # 'True' here.
                $kdNameText = if ($KdDebuggerName) { $KdDebuggerName } else { 'the debugger' }
                if ($kdParsed.Connected) { $lines.Add(('live KD: {0} did connect to the guest' -f $kdNameText)) }
                if ($kdParsed.BrokeIn) { $lines.Add('live KD: the KeBugCheckEx breakpoint did fire') }
                # Round 36: when the banner never arrived, the entry
                # registers are the only parameters -- report them
                # here instead of leaving the round with nothing.
                if ($null -ne $kdParsed.KeBugCheckExArgs) {
                    $lines.Add(('RESULT (live KD, KeBugCheckEx args, no banner): Code={0} Arg1={1} Arg2={2} Arg3={3} Arg4={4}' -f $kdParsed.KeBugCheckExArgs.Code, $kdParsed.KeBugCheckExArgs.Arg1, $kdParsed.KeBugCheckExArgs.Arg2, $kdParsed.KeBugCheckExArgs.Arg3, $kdParsed.KeBugCheckExArgs.Arg4))
                }
                # Round 30: the init script's own progress markers.
                # Only when at least one marker is present -- logs
                # from before round 30 have none, and reporting
                # 'started=False' for them would be wrong (the old
                # script had no markers to print).
                if ($kdParsed.InitStarted -or $kdParsed.InitBuIssued -or $kdParsed.InitGIssued) {
                    $lines.Add(('live KD init script: started={0}, bu-issued={1}, g-issued={2}' -f $kdParsed.InitStarted, $kdParsed.InitBuIssued, $kdParsed.InitGIssued))
                }
                $tail = @(($kdContent -split "`r`n|`n") | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 20)
                if ($tail.Count -gt 0) {
                    $lines.Add('live KD log tail (last 20 non-empty lines; the full log is micpe-kd.log in the Release):')
                    foreach ($tl in $tail) { $lines.Add(('  {0}' -f $tl)) }
                }
            }
        }
        else {
            $lines.Add(('live KD session: no log file at {0} (cdb never started, or -NoKdSession)' -f $KdLogPath))
        }
    }
    # Round 27: the pre-flight probe summary and the real session's
    # console files. These are the evidence when cdb died before the
    # -logo file was opened (round 26: no log, no output, only the
    # exit code). Appended only when the -logo parse yielded no
    # parameters (a working session's banner already says it all).
    if ($null -eq $result.BugCheck) {
        if ($KdProbePath -and (Test-Path -LiteralPath $KdProbePath)) {
            $probeContent = Get-Content -LiteralPath $KdProbePath -Raw -ErrorAction SilentlyContinue
            if ($probeContent) {
                $lines.Add('--- KD launch probe (round 27, fake TCP listener) ---')
                foreach ($pl in ($probeContent -split "`r`n|`n")) {
                    if ($pl.Trim() -ne '') { $lines.Add(('  {0}' -f $pl)) }
                }
            }
        }
        foreach ($consoleFile in @($KdConsoleOutPath, $KdConsoleErrPath)) {
            if ($consoleFile -and (Test-Path -LiteralPath $consoleFile)) {
                $consoleContent = Get-Content -LiteralPath $consoleFile -Raw -ErrorAction SilentlyContinue
                $consoleTail = @(($consoleContent -split "`r`n|`n") | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 20)
                if ($consoleTail.Count -gt 0) {
                    $lines.Add(('KD console tail ({0}, last 20 non-empty lines; the full file is in the Release):' -f [System.IO.Path]::GetFileName($consoleFile)))
                    foreach ($cl in $consoleTail) { $lines.Add(('  {0}' -f $cl)) }
                }
            }
        }
    }
    $vhdx = Join-Path $WorkDir 'micpe-dumpdisk-read.vhdx'
    $vhd = Join-Path $WorkDir 'micpe-dumpdisk-read.vhd'
    $attachedLetter = $null
    $diskFile = $null
    $volumesListed = $false
    $diskSignature = [UInt32]0
    try {
        if (-not $Qcow2Path -or -not (Test-Path -LiteralPath $Qcow2Path)) {
            # No dump disk to read back (creation failed, or the caller
            # only has a guest-memory ELF). Skip the disk path; the
            # return still runs the finally below, which scans the ELF
            # (if any) and writes the report.
            $lines.Add('no qcow2 dump disk to read back (creation failed or no disk); skipping the disk path')
            return $result
        }
        # Round 24: read the disk's MBR signature now -- the qcow2
        # is deleted once an image attaches, and the signature is
        # needed by the ELF scan to test whether the guest ever read
        # this disk's MBR.
        $sig = Get-CleanDiskSignature -QemuImgPath $QemuImgPath -Qcow2Path $Qcow2Path -WorkDir $WorkDir -Lines $lines
        if ($null -ne $sig -and $sig -ne 0) { $diskSignature = $sig }
        # Windows cannot attach qcow2, so convert back first. VHDX is
        # the format the disk was created in; VHD (vpc) is the fallback
        # if the qemu-img VHDX will not attach (known qemu-img VHDX
        # quirks). The qcow2 is deleted only once a converted image
        # has attached -- it is the only source for the fallback.
        # Round 23: the conversion is de-sparsed with a plain copy
        # (ConvertTo-CleanDeSparseDisk); round 22's attach failed on
        # both formats because qemu-img's output is sparse, so the
        # select-partition fix was never tested.
        $null = ConvertTo-CleanDeSparseDisk -QemuImgPath $QemuImgPath -Qcow2Path $Qcow2Path `
            -Format 'vhdx' -OutPath $vhdx -Lines $lines
        $attached = Invoke-CleanDiskAttach -DiskPath $vhdx -Lines $lines
        if ($null -eq $attached) {
            $lines.Add('VHDX attach failed; retrying as VHD (vpc)...')
            $null = ConvertTo-CleanDeSparseDisk -QemuImgPath $QemuImgPath -Qcow2Path $Qcow2Path `
                -Format 'vpc' -OutPath $vhd -Lines $lines
            $attached = Invoke-CleanDiskAttach -DiskPath $vhd -Lines $lines
        }
        if ($null -eq $attached) { throw 'crash-dump disk could not be attached (VHDX and VHD both failed; the diskpart output and volume listing above are the evidence)' }
        $attachedLetter = $attached.Letter
        $diskFile = $attached.DiskPath
        $result.DiskPath = $diskFile
        # Round 24: the volume listing now runs on every attach
        # success, not only on attach failure -- rounds 22-23
        # promised it in the report and it never appeared, because
        # Add-CleanVolumeList was only wired into the three attach
        # failure paths.
        Add-CleanVolumeList -Lines $lines
        $volumesListed = $true
        Remove-Item -LiteralPath $Qcow2Path -Force -ErrorAction SilentlyContinue
        $dumpFile = "${attachedLetter}:\dedicateddumpfile.sys"
        $lines.Add(('attached as {0}: ; dump file path {1}' -f $attachedLetter, $dumpFile))
        # Round 24: Format-CleanVolumeContents lists directories
        # without touching .Length (round 23 died here: a fresh
        # NTFS root always contains "System Volume Information",
        # and DirectoryInfo has no .Length -- under StrictMode the
        # read throws before the volume-contents line is written).
        $volEntries = @(Get-ChildItem -LiteralPath "${attachedLetter}:\" -Force -ErrorAction SilentlyContinue)
        $lines.Add(('volume contents: {0}' -f (Format-CleanVolumeContents -Entries $volEntries)))
        if (-not (Test-Path -LiteralPath $dumpFile)) {
            $lines.Add('RESULT: NO DUMP FILE -- the blue screen did not write a dedicated dump file to the second disk.')
            $lines.Add('This is expected when the system booted cleanly (no bugcheck, nothing to write). It is a problem only when the screenshots show a blue screen; then the causes are: (1) the crash-dump stack was not initialised yet when the 0x5A fired at IopLoadDriver time; (2) the second disk was not C: in WinPE, so DedicatedDumpFile pointed at the wrong letter; (3) the disk was not enumerated in time. The disk was attached and readable, so the file really is absent.')
            $lines.Add('Next step if the screenshots show a blue screen and this repeats: read micpe-kd.log (live KD session) and micpe-kd-probe.txt (round 27 pre-flight probe) -- if the probe found no working argv, its console files say why cdb would not start. Re-checking the drive letter with a WinPE command-line probe is the remaining fallback.')
        }
        else {
            $size = (Get-Item -LiteralPath $dumpFile).Length
            $lines.Add(('RESULT: dump file present: {0:N0} bytes' -f $size))
            $rizin = Get-CleanRizinPath -WorkDir $WorkDir -Version $RizinVersion
            $out = Invoke-CleanRizin -RizinPath $rizin -DumpFile $dumpFile -Commands 'i~bugcheck' -WorkDir $WorkDir
            $lines.Add('--- Rizin i~bugcheck (raw) ---')
            $lines.Add($out)
            $parsed = ConvertFrom-CleanRizinBugCheck -Output $out
            if ($null -eq $parsed) {
                $lines.Add('RESULT: Rizin could not read a bugcheck from the dump (not a crash dump, or the bitmap header could not be parsed). The raw output above is the evidence; try opening the file in WinDbg on a Windows host.')
            }
            else {
                $lines.Add(('RESULT: BugCheckCode={0} Arg1={1} Arg2={2} Arg3={3} Arg4={4}' -f $parsed.BugCheckCode, $parsed.Arg1, $parsed.Arg2, $parsed.Arg3, $parsed.Arg4))
                $result.BugCheck = $parsed
                # Best-effort UNICODE_STRING resolution for Arg2/Arg3 (the
                # pointers alone name nothing; the strings are the service
                # registry path and the driver image path). UNICODE_STRING64
                # is Length u16 @+0, MaximumLength u16 @+2, Buffer u64 @+8.
                foreach ($pair in @(
                    @{ Name = 'Arg2 (service registry path)'; Ptr = $parsed.Arg2 },
                    @{ Name = 'Arg3 (driver image path)'; Ptr = $parsed.Arg3 }
                )) {
                    if (-not $pair.Ptr) { $lines.Add(("{0}: no pointer captured" -f $pair.Name)); continue }
                    try {
                        $ptrVal = [Convert]::ToUInt64(($pair.Ptr -replace '^0x', ''), 16)
                        $bufOut = Invoke-CleanRizin -RizinPath $rizin -DumpFile $dumpFile -Commands ("pv @ 0x{0:x}" -f ($ptrVal + 8)) -WorkDir $WorkDir
                        $m = [regex]::Match($bufOut, '0x[0-9a-fA-F]+')
                        if (-not $m.Success) { $lines.Add(("{0}: could not read Buffer pointer (Rizin said: {1})" -f $pair.Name, $bufOut.Trim())); continue }
                        $strOut = Invoke-CleanRizin -RizinPath $rizin -DumpFile $dumpFile -Commands ("psw @ $($m.Value)") -WorkDir $WorkDir
                        $lines.Add(("{0}: {1} -> {2}" -f $pair.Name, $pair.Ptr, $strOut.Trim()))
                    }
                    catch {
                        $lines.Add(("{0}: resolution failed (best-effort only): {1}" -f $pair.Name, $_.Exception.Message))
                    }
                }
            }
            $result.DumpFound = $true
        }
    }
    catch {
        # Round 24: if the attach succeeded but the read-back died
        # (round 23: the .Length error), the volume listing still
        # belongs in the report -- it is the drive-letter evidence.
        if (-not $volumesListed) { Add-CleanVolumeList -Lines $lines }
        $lines.Add(('RESULT: capture failed: {0}' -f $_.Exception.Message))
    }
    finally {
        if ($attachedLetter -and $diskFile) {
            @("select vdisk file=`"$diskFile`"", 'detach vdisk') -join "`n" | diskpart | Out-Null
        }
        # Round 23: the guest-memory ELF dump is the alternative
        # source when the disk produced no parameters (round 22: the
        # retained .vhd held only a freshly formatted empty NTFS
        # volume -- the guest never wrote a dump). This runs even when
        # the disk attach failed above, because the ELF does not depend
        # on the disk at all; and it runs only when the disk path did
        # not already produce a BugCheck, so a good disk dump is never
        # re-done from memory.
        if ($null -eq $result.BugCheck -and $ElfPath -and (Test-Path -LiteralPath $ElfPath)) {
            try {
                $lines.Add('disk path produced no bugcheck parameters; scanning the guest-memory ELF dump')
                $rizin = Get-CleanRizinPath -WorkDir $WorkDir -Version $RizinVersion
                $elfScan = Invoke-CleanElfBugCheckScan -RizinPath $rizin -ElfPath $ElfPath -WorkDir $WorkDir -DiskSignature $diskSignature -Lines $lines
                if ($null -ne $elfScan.BugCheck) {
                    $result.BugCheck = $elfScan.BugCheck
                    $result.DumpFound = $true
                }
            }
            catch {
                $lines.Add(('ELF memory scan failed: {0}' -f $_.Exception.Message))
            }
        }
        # The qcow2 is the intermediate: delete it. The converted disk
        # file (VHDX or VHD) is PRESERVED for upload (artifact +
        # Release) so the dump survives the runner even if Rizin could
        # not parse it here; the workflow deletes nothing.
        if ($Qcow2Path) { Remove-Item -LiteralPath $Qcow2Path -Force -ErrorAction SilentlyContinue }
        foreach ($candidate in @($vhdx, $vhd)) {
            if (Test-Path -LiteralPath $candidate) {
                $lines.Add(('preserved disk file for upload: {0} ({1:N0} bytes)' -f $candidate, (Get-Item -LiteralPath $candidate).Length))
            }
        }
        $lines | Set-Content -LiteralPath $reportPath -Encoding UTF8
        # Round 23: the ELF dump (4 GB) cannot leave the runner
        # (Release caps assets at ~1.9 GB), so delete it after the
        # scan; the parsed parameters are in the report above.
        if ($ElfPath -and (Test-Path -LiteralPath $ElfPath)) {
            Remove-Item -LiteralPath $ElfPath -Force -ErrorAction SilentlyContinue
            Write-Host "guest-memory ELF dump deleted after scan: $ElfPath"
        }
    }
    Write-Host ($lines -join "`n")
    return $result
}

function Get-CleanQemuArgList {
    # Round 35: builds the exact QEMU argv for one verify pass. Pure
    # function (no process, no files): the main flow launches QEMU
    # with the array it returns, so a construction that throws here
    # is the same construction that would have killed the run.
    # Round 34 proved it: the -serial line used a bare `(if ...)`
    # inside the array literal, which PowerShell reads as a call to
    # a command named `if` (CommandNotFoundException), and the KD
    # and control passes both died ~0.2 s after 'crash-dump disk
    # ready' with QEMU never started. The literal used to live in
    # the main flow, so no local test ever executed it -- the round
    # 34 QemuArgs tests only asserted the source text Contains the
    # line. Extracting the construction here makes it callable
    # from a test without QEMU, so the same failure is caught
    # locally before dispatch.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $IsoPath,

        [Parameter(Mandatory = $true)]
        [string] $OvmfPath,

        [Parameter(Mandatory = $true)]
        [string] $VarsPath,

        [Parameter(Mandatory = $true)]
        [string] $QemuLogPath,

        [int] $MemoryMb = 4096,

        [int] $CpuCount = 4,

        [string] $MonitorPort = '4444',

        [ValidateSet('serial', 'kdnet')]
        [string] $KdTransport = 'serial',

        [string] $KdPort = '50001',

        [string] $DumpDiskQcow2 = $null
    )
    $args = @(
        '-m', "$MemoryMb"
        '-smp', "$CpuCount"
        '-cpu', 'max'
        '-display', 'none'
        '-no-reboot'
        '-no-shutdown'
        '-rtc', 'base=localtime'
        '-monitor', "tcp:127.0.0.1:$MonitorPort,server,nowait"
        # Round 34: the guest NIC is pinned explicitly: kdnet debugs
        # through it, so the NIC model must not depend on a QEMU
        # default (the BCD busparams 0.3.0 names this NIC's PCI slot).
        # QEMU's default network is the same device (user + e1000),
        # so pinning it changes nothing for the control pass.
        '-nic', 'user,model=e1000'
        # Round 26: the guest COM1 (kernel debug) goes to a TCP server
        # for the live KD session instead of a file; without a debugger
        # the output is discarded (the old micpe-serial.log is gone --
        # see micpe-kd.log). Round 33: back to TCP after the round 31-32
        # pipe experiment (round 32: the bare pipe connected but the
        # transport dropped the same way, and the control QEMU died
        # again ~92 s in with exit -1). TCP is the known-good QEMU
        # state: rounds 28/29/30 ran three full passes with QEMU alive
        # throughout and the control pass reaching the blue screen.
        # Round 34: kdnet replaces the serial transport, so the KD pass
        # has no serial chardev at all ('-serial none': COM1 exists but
        # its output is discarded and the guest can never block on it);
        # the serial TCP chardev stays for the serial transport (and
        # for the control pass, which runs the serial default with no
        # debugger attached).
        '-serial', $(if ($KdTransport -eq 'kdnet') { 'none' } else { "tcp:127.0.0.1:$KdPort,server,nowait" })
        '-drive', "if=pflash,format=raw,unit=0,readonly=on,file=$OvmfPath"
        '-drive', "if=pflash,format=raw,unit=1,file=$VarsPath"
        '-cdrom', $IsoPath
        '-boot', 'd'
        '-D', $QemuLogPath
    )
    if ($DumpDiskQcow2) {
        # ide index 0 (primary master): enumerated before the CD-ROM
        # (secondary master), so WinPE gives this fixed disk C:.
        $args += @('-drive', "file=$DumpDiskQcow2,format=qcow2,if=ide,index=0")
    }
    return ,$args
}

function Start-CleanQemuProcess {
    # Round 50: start QEMU and wait for the monitor, with retries
    # for a transient serial-port bind failure. Round 49's control
    # pass died at once because TCP 50001 was held by an unrelated
    # socket (50001 sits inside Windows' default dynamic range
    # 49152-65535, the same class as round 43's UDP 50002); the
    # pre-flight check and the start both run inside the retry
    # loop, so a transiently held port retries instead of voiding
    # the pass -- the same shape as Start-CleanKdSession's round 43
    # loop. Only a bind failure retries: an early exit whose stderr
    # says 'Failed to bind socket' is a port conflict (serial or
    # monitor); any other early exit throws at once, and a monitor
    # that never comes up throws at once (after killing the still-
    # running QEMU, so no 4 GB process is left on the runner).
    # The pre-flight runs only when the serial chardev is TCP
    # ($KdTransport -eq 'serial' -- the control pass and the old
    # serial KD path); the kdnet KD pass uses '-serial none' and
    # skips it, but the start retry still covers its monitor port.
    # Returns the running process (monitor up) or throws. Never
    # returns a dead or monitor-less process.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $QemuPath,

        [Parameter(Mandatory = $true)]
        [string] $ArgumentList,

        [string] $MonitorPort = '4444',

        [string] $StdoutLogPath,

        [string] $StderrLogPath,

        [ValidateSet('serial', 'kdnet')]
        [string] $KdTransport = 'serial',

        [string] $KdPort = '50001',

        [int] $StartAttempts = 3,

        [int] $StartRetryWaitSec = 10,

        [int] $MonitorWaitSec = 120,

        [int] $MonitorPollSec = 5
    )
    $attempts = [Math]::Max(1, $StartAttempts)
    for ($attempt = 1; $attempt -le $attempts; $attempt++) {
        if ($KdTransport -eq 'serial') {
            # Round 50 pre-flight: do not start QEMU into a port
            # the OS already holds -- that start is certain to die
            # at once on 'Failed to bind socket' (r49 proved it).
            # Wait once, re-check, then retry on the next attempt
            # or throw on the last (round 43 shape).
            if (-not (Test-CleanTcpPortFree -Port ([int]$KdPort))) {
                Write-Host ('QEMU serial TCP port 127.0.0.1:{0} is busy, waiting {1}s before starting QEMU (attempt {2} of {3})' -f $KdPort, $StartRetryWaitSec, $attempt, $attempts)
                Write-CleanTcpPortOccupant -Port ([int]$KdPort)
                Start-Sleep -Seconds $StartRetryWaitSec
                if (-not (Test-CleanTcpPortFree -Port ([int]$KdPort))) {
                    if ($attempt -eq $attempts) {
                        throw ('QEMU failed to start: TCP port {0} is in use by the OS (QEMU would fail with ''Failed to bind socket''); the port is inside Windows'' default dynamic range 49152-65535, so an outbound socket can transiently claim it -- see the occupant line above' -f $KdPort)
                    }
                    continue
                }
            }
            else {
                # Round 44 lesson for the UDP pre-flight: the free
                # path logs too, so a free pre-flight leaves a log
                # line proving the check ran.
                Write-Host ('QEMU serial TCP port 127.0.0.1:{0} is free (pre-flight check passed, attempt {1} of {2})' -f $KdPort, $attempt, $attempts)
            }
        }
        if ($attempt -gt 1) {
            Write-Host ('QEMU start attempt {0} of {1}: {2} {3}' -f $attempt, $attempts, $QemuPath, $ArgumentList)
        }
        $qemu = Start-Process -FilePath $QemuPath -ArgumentList $ArgumentList -PassThru -NoNewWindow -RedirectStandardOutput $StdoutLogPath -RedirectStandardError $StderrLogPath
        if ($null -eq $qemu) { throw 'failed to start QEMU' }
        # Wait for the monitor to accept connections (moved here
        # from the main flow in round 50, so the start and its
        # retry live in one place).
        $monitorUp = $false
        $deadline = (Get-Date).AddSeconds($MonitorWaitSec)
        while ((Get-Date) -lt $deadline) {
            if ($qemu.HasExited) { break }
            try {
                $null = Invoke-CleanMonitorCommand -Port $MonitorPort -Command 'info status' -ReadResponse
                $monitorUp = $true
                break
            }
            catch {
                Start-Sleep -Seconds $MonitorPollSec
            }
        }
        if ($monitorUp) {
            Write-Host 'QEMU monitor is up; booting'
            return $qemu
        }
        # This attempt failed: say why before retrying or throwing.
        # The stderr file is read after a short settle (the redirect
        # flushes on process exit; a still-empty file means the bind
        # error never landed, and the attempt is not retried).
        Start-Sleep -Milliseconds 500
        $stderrText = ''
        if ($StderrLogPath -and (Test-Path -LiteralPath $StderrLogPath)) {
            try { $stderrText = [System.IO.File]::ReadAllText($StderrLogPath) } catch {}
        }
        if ($qemu.HasExited) {
            Write-Host ('QEMU exited early (exit {0}); stderr: {1}' -f $qemu.ExitCode, $StderrLogPath)
            if ($stderrText -and $stderrText.Trim()) {
                $stderrLines = @($stderrText -split "`r`n|`n" | Where-Object { $_.Trim() })
                Write-Host ('QEMU stderr: {0}' -f (($stderrLines | Select-Object -Last 5) -join ' | '))
            }
            if (($stderrText -match 'Failed to bind socket') -and ($attempt -lt $attempts)) {
                Write-Host ('QEMU start failed on a serial/monitor bind conflict (attempt {0} of {1}); retrying in {2}s' -f $attempt, $attempts, $StartRetryWaitSec)
                Start-Sleep -Seconds $StartRetryWaitSec
                continue
            }
            throw ('QEMU exited early (exit {0}); see {1}' -f $qemu.ExitCode, $StderrLogPath)
        }
        # The monitor never came up but QEMU still runs: kill it
        # (no 4 GB process left behind) and throw at once -- this
        # is not a port conflict, so retrying would not help.
        try { $qemu.Kill() } catch {}
        throw ('QEMU monitor never came up within {0} s' -f $MonitorWaitSec)
    }
    throw 'failed to start QEMU'
}

# --- launch ---------------------------------------------------------------

if (-not $ParseOnly) {

$varsTemplate = Find-CleanOvmfVars -CodePath $OvmfPath
$varsPath = Join-Path $WorkDir 'OVMF_VARS.fd'
Copy-Item -LiteralPath $varsTemplate -Destination $varsPath -Force

# Round 26: the serial port went to the KD TCP chardev (see
# -serial below; round 33 rolled back from the round 31-32 named
# pipe), so there is no micpe-serial.log any more; the KD
# session log (micpe-kd.log) is the replacement, uploaded by the
# workflow. Round 34: the KD pass debugs over kdnet instead, so
# its -serial is 'none' and the KD log is the kdnet session
# transcript; the control pass keeps the serial chardev (and its
# output is discarded, as before).
$kdLog = Join-Path $WorkDir 'micpe-kd.log'
$kdInit = Join-Path $WorkDir 'kd-init.txt'
# Round 27: the real session's stdout/stderr (drained by the finally
# block) and the pre-flight probe summary. All three ride the
# artifact + Release uploads with micpe-kd.log.
$kdConsoleOut = Join-Path $WorkDir 'micpe-kd-console.out'
$kdConsoleErr = Join-Path $WorkDir 'micpe-kd-console.err'
$kdProbeSummary = Join-Path $WorkDir 'micpe-kd-probe.txt'
$script:kdProbeResult = $null
$qemuLog = Join-Path $WorkDir 'micpe-qemu.log'
# Round 32: QEMU's own stdout/stderr. Round 31 proved the -D log
# (micpe-qemu.log) stays 0 bytes when QEMU dies: -D only records
# -d debug logging, which is empty without -d flags, and the
# Start-Process below never redirected the process streams, so
# QEMU's exit reason went nowhere. stderr is where QEMU prints
# chardev/startup errors; the finally block logs the exit code
# next to this file. Both ride the artifact + Release uploads.
$qemuStdoutLog = Join-Path $WorkDir 'micpe-qemu-stdout.log'
$qemuStderrLog = Join-Path $WorkDir 'micpe-qemu-stderr.log'

# Round 21: the crash-dump disk. Diagnostic only: a failure here must
# not fail the verify (the screenshots are the evidence), so it is
# wrapped and the run continues without the disk.
$qemuImgPath = Get-CleanQemuImgPath -QemuPath $QemuPath
$dumpDiskQcow2 = $null
if (-not $NoCrashDumpDisk) {
    try {
        $dumpDiskQcow2 = New-CleanCrashDumpDisk -WorkDir $WorkDir -SizeMb $DumpDiskSizeMb -QemuImgPath $qemuImgPath
        Write-Host "crash-dump disk ready: $dumpDiskQcow2 (DedicatedDumpFile target C:)"
    }
    catch {
        Write-Host "!!! crash-dump disk could not be created (diagnostic only, QEMU verify continues without it): $($_.Exception.Message)"
        $dumpDiskQcow2 = $null
    }
}

# Round 35: the argv construction lives in Get-CleanQemuArgList
# (round 34: the bare `(if ...)` in the -serial line threw
# CommandNotFoundException here and killed both passes before
# QEMU started -- the function is unit-tested without QEMU).
$qemuArgs = Get-CleanQemuArgList -IsoPath $IsoPath -OvmfPath $OvmfPath -VarsPath $varsPath -QemuLogPath $qemuLog -MemoryMb $MemoryMb -CpuCount $CpuCount -MonitorPort $MonitorPort -KdTransport $KdTransport -KdPort $KdPort -DumpDiskQcow2 $dumpDiskQcow2

# Round 30: symbol pre-stage -- warm the local KD symbol cache
# with the ntoskrnl PDB BEFORE the probe and the real session run,
# so `bu nt!KeBugCheckEx` resolves from disk instead of stalling on
# a live msdl download. Evidence: the round 29 micpe-kd.log ends
# with 'DBGHELP: Timeout to store: ...\kd-symbols*https://msdl...'
# and the transport dropped right after the connection. Best-effort
# only: a failed pre-stage only warns, and the session keeps the
# round 26 SRV* symbol path (the argv is unchanged either way).
# The summary (micpe-symbol-prestage.txt) rides micpe-bugcheck.txt
# via -SymbolPrestagePath on the capture call below.
$symbolPrestageSummary = Join-Path $WorkDir 'micpe-symbol-prestage.txt'
$script:symbolPrestageResult = $null
$script:wininitPrestageResult = $null
$script:lsassPrestageResult = $null
if (-not $NoKdSession) {
    try {
        $script:symbolPrestageResult = Invoke-CleanSymbolPrestage -BootWimPath $BootWimPath -WorkDir $WorkDir -TimeoutSec 120
        if ($null -ne $script:symbolPrestageResult) {
            Write-Host ('symbol pre-stage: {0}' -f $script:symbolPrestageResult.Reason)
        }
    }
    catch {
        Write-Host "!!! symbol pre-stage failed (diagnostic only, continuing with the SRV* symbol path): $($_.Exception.Message)"
        $script:symbolPrestageResult = $null
    }
    # Round 22: warm wininit.pdb into the SAME cache, in the same
    # try block, so the panic breakpoint can resolve. Best-effort
    # like the kernel pre-stage: a failed fetch only means the
    # breakpoint stays deferred and the round keeps the round 21
    # behaviour.
    try {
        $script:wininitPrestageResult = Invoke-CleanWininitSymbolPrestage -BootWimPath $BootWimPath -WorkDir $WorkDir -TimeoutSec 120
        if ($null -ne $script:wininitPrestageResult) {
            Write-Host ('wininit symbol pre-stage: {0}' -f $script:wininitPrestageResult.Reason)
        }
    }
    catch {
        Write-Host "!!! wininit symbol pre-stage failed (diagnostic only, continuing without wininit symbols): $($_.Exception.Message)"
        $script:wininitPrestageResult = $null
    }
    # Round 27: warm lsass.pdb into the SAME cache, in the same
    # try block, so the `.reload /user; k` at the PspExitProcess
    # hit resolves the lsass-internal caller. Best-effort like
    # the wininit pre-stage: a failed fetch only means the exit
    # stack's user-mode frames stay unresolved and the round
    # keeps the round 26 behaviour.
    try {
        $script:lsassPrestageResult = Invoke-CleanLsassSymbolPrestage -BootWimPath $BootWimPath -WorkDir $WorkDir -TimeoutSec 120
        if ($null -ne $script:lsassPrestageResult) {
            Write-Host ('lsass symbol pre-stage: {0}' -f $script:lsassPrestageResult.Reason)
        }
    }
    catch {
        Write-Host "!!! lsass symbol pre-stage failed (diagnostic only, continuing without lsass symbols): $($_.Exception.Message)"
        $script:lsassPrestageResult = $null
    }
}

# Round 27: pre-flight KD probe -- reproduce the round 26 cdb launch
# against a fake TCP listener BEFORE QEMU starts, so a failing argv
# is diagnosed without touching the guest. Runs only when the KD
# session is enabled; never throws, never changes the verdict. The
# result decides which argv (if any) the real session uses below.
# Round 34: the probe only runs for the serial transport. A fake
# kdnet peer does not exist (the protocol is UDP + encrypted), and
# the debugger choice is settled anyway (kd.exe, round 27), so the
# kdnet session is launched directly with kd.exe + baseline below.
# Skipping the probe is not a fallback: $script:kdProbeResult stays
# $null and the kdnet branch picks the debugger itself.
if ($KdTransport -eq 'kdnet' -and -not $NoKdSession) {
    Write-Host 'KD probe skipped: kdnet has no fake peer (the debugger choice is settled: kd.exe + baseline, round 27)'
}
if (-not $NoKdSession -and $KdTransport -eq 'serial') {
    try {
        $script:kdProbeResult = Invoke-CleanKdProbe -WorkDir $WorkDir -KdLogPath $kdLog -InitScriptPath $kdInit
        if ($null -ne $script:kdProbeResult -and $null -ne $script:kdProbeResult.Variant) {
            # Round 28: log the probe label ('kd') so this line
            # matches micpe-kd-probe.txt; Variant is the argv shape
            # ('baseline' for the kd winner) and goes to the session.
            $probeLabel = $script:kdProbeResult.Label
            if ($null -eq $probeLabel) { $probeLabel = $script:kdProbeResult.Variant }
            Write-Host ('KD probe: using variant {0} ({1}) for the real session' -f $probeLabel, $script:kdProbeResult.DebuggerPath)
        }
        elseif ($null -ne $script:kdProbeResult) {
            Write-Host 'KD probe: no variant stays alive; the real KD session is disabled this run (see micpe-kd-probe.txt)'
        }
    }
    catch {
        Write-Host "!!! KD probe failed (diagnostic only, continuing with the round 26 baseline): $($_.Exception.Message)"
        $script:kdProbeResult = $null
    }
}

$argString = ($qemuArgs | ForEach-Object {
    if ($_ -match '\s') { '"{0}"' -f $_ } else { $_ }
}) -join ' '

Write-Host "starting QEMU: $QemuPath $argString"
# Round 32: redirect QEMU's stdout/stderr to files. Round 31
# launched it without redirection, so when QEMU died ~100 s in
# its exit reason went nowhere (the -D micpe-qemu.log only records
# -d debug logging and stayed 0 bytes).
# Round 50: the start itself (with the serial-port pre-flight and
# the bind-failure retry) lives in Start-CleanQemuProcess and runs
# inside the try below, so the finally block's crash-dump capture
# still runs on a start failure -- that is why r49's control pass
# still produced its micpe-bugcheck-control.txt. $qemu stays $null
# until the call returns (the finally block guards on it).
$qemu = $null

$shotsTaken = 0
$shotIndex = 0
$script:crashDumpResult = $null
$script:blueScreenSeen = $false
$script:guestMemoryElf = $null
$script:kdProc = $null
try {
    # Round 50: start QEMU and wait for the monitor (serial-port
    # pre-flight + bind-failure retry live in the function; the
    # monitor is up when it returns, or it throws with the real
    # reason). The start stays inside this try so the finally
    # block's crash-dump capture still runs on a start failure.
    $qemu = Start-CleanQemuProcess -QemuPath $QemuPath -ArgumentList $argString -MonitorPort $MonitorPort -StdoutLogPath $qemuStdoutLog -StderrLogPath $qemuStderrLog -KdTransport $KdTransport -KdPort $KdPort
    if ($null -eq $qemu) { throw 'failed to start QEMU' }

    # Round 26: attach the live KD session now, while the guest is
    # still early in boot -- the kernel re-sends its initial
    # breakpoint only for a while (round 24: 26 retries, then silence),
    # so the debugger must be attached from the start. Best-effort
    # only: a KD failure is logged, never throws, never changes the
    # run's verdict.
    # Round 27: the argv comes from the pre-flight probe (a variant
    # that survived it is launched verbatim); when the probe ran and
    # every variant failed, the real session is not launched with a
    # known-bad argv. When the probe was inconclusive (no cdb, or the
    # fake TCP listener could not be started), fall back to the round 26
    # baseline -- the new console redirect captures any failure.
    if (-not $NoKdSession) {
        try {
            if ($null -ne $script:kdProbeResult -and $null -eq $script:kdProbeResult.Variant) {
                Write-Host '!!! live KD session not started: the probe found no working argv (see micpe-kd-probe.txt); continuing without live KD (disk/ELF paths remain)'
                $script:kdProc = $null
            }
            else {
                $probeVariant = 'baseline'
                $probeDebugger = $null
                if ($null -ne $script:kdProbeResult) {
                    $probeVariant = $script:kdProbeResult.Variant
                    $probeDebugger = $script:kdProbeResult.DebuggerPath
                }
                $startSession = $true
                # Round 34: kdnet -- the probe never ran (no fake
                # kdnet peer), so the debugger is kd.exe by
                # construction: cdb.exe rejects -k outright (round
                # 27), and kd.exe is the only binary that can do
                # -k net:. No serial-port wait either: kd.exe binds
                # UDP $KdPort and waits for the guest's OFFER
                # packets, so there is no endpoint to poll.
                if ($KdTransport -eq 'kdnet') {
                    $probeVariant = 'baseline'
                    $probeDebugger = Get-CleanKdPath -CdbPath (Get-CleanCdbPath)
                    if ($null -eq $probeDebugger) {
                        Write-Host '!!! live KD session not started: kd.exe not found next to cdb.exe (cdb.exe cannot do -k net:); continuing without live KD (disk/ELF paths remain)'
                        $startSession = $false
                    }
                }
                else {
                    # Round 27: confirm the QEMU serial endpoint is up
                    # before launching the debugger (round 26 never
                    # proved it was). Round 33: WAIT for the TCP port
                    # (up to 30 s) instead of starting kd.exe anyway --
                    # round 31 proved kd.exe does NOT retry the connect
                    # on a missing endpoint (it died instantly with exit
                    # -2147024894 the moment the pipe was absent), and
                    # the round 30 "it retries the connect" comment was
                    # wrong. If the port never listens, skip the session
                    # (the disk and ELF paths remain) instead of
                    # launching kd.exe into a certain immediate failure.
                    # The wait CONNECTS to the port, which is safe here
                    # for the same reason the round 27-30 check was
                    # safe: it runs right after the monitor comes up,
                    # while the guest is still in firmware, so no KD
                    # packet can be stolen (the kernel's first packet is
                    # ~100 s away), and QEMU's TCP chardev re-listens
                    # after the pre-check disconnects (rounds 27-30
                    # proved it). The loop stops at the first success.
                    $kdPortListening = $false
                    for ($waitSec = 0; $waitSec -le 30 -and -not $kdPortListening; $waitSec += 2) {
                        $kdPortListening = Test-CleanTcpPort -Port $KdPort -TimeoutSec 5
                        if (-not $kdPortListening) { Start-Sleep -Seconds 2 }
                    }
                    Write-Host ('KD TCP port 127.0.0.1:{0} listening: {1}' -f $KdPort, $kdPortListening)
                    if (-not $kdPortListening) {
                        Write-Host '!!! KD TCP port never came up; skipping the live KD session (kd.exe does not retry the connect -- round 31) and continuing without live KD (disk/ELF paths remain)'
                        $startSession = $false
                    }
                }
                if ($startSession) {
                    $script:kdProc = Start-CleanKdSession -KdPort $KdPort -WorkDir $WorkDir -KdLogPath $kdLog -InitScriptPath $kdInit -DebuggerPath $probeDebugger -Variant $probeVariant -Transport $KdTransport -KdNetKey $KdNetKey -ConsoleOutPath $kdConsoleOut -ConsoleErrPath $kdConsoleErr
                    if ($null -eq $script:kdProc) { Write-Host '!!! live KD session not started; continuing without live KD (disk/ELF paths remain)' }
                }
                else {
                    $script:kdProc = $null
                }
            }
        }
        catch {
            # Round 43: a port conflict is a hard failure, not a
            # diagnostic-only event -- re-throw so the KD pass fails
            # with the real reason instead of running two QEMU
            # passes with no live KD (r42). Every other start
            # failure keeps the old diagnostic-only behaviour.
            if ($_.Exception.Message -match 'UDP port \d+ is in use by the OS') { throw }
            Write-Host "!!! live KD session failed to start (diagnostic only): $($_.Exception.Message)"
            $script:kdProc = $null
        }
    }
    else {
        Write-Host 'live KD session disabled (-NoKdSession); the serial output is discarded'
    }

    # Boot progress -> LogonUI.
    # Round 19: the KD break-in rides the boot-wait sleeps: each
    # Start-Sleep became a break-in call that spends exactly the
    # same budget, so the screenshot schedule is unchanged. One
    # state hashtable is kept across the four waits, so `.break`
    # is sent exactly once per run.
    $script:kdBreakInState = @{}
    $null = Invoke-CleanKdBreakIn -Process $script:kdProc -KdLogPath $kdLog -InitScriptPath $kdInit -State $script:kdBreakInState -BudgetSec $BootWaitSec
    # Round 32: if QEMU died during the boot wait, say so now with
    # its exit code instead of hammering a dead monitor with seven
    # refused screenshots (round 31: QEMU died ~100 s in, the monitor
    # refused from the first screenshot on, and nothing recorded the
    # exit code or the reason -- stderr is in $qemuStderrLog).
    if ($qemu.HasExited) {
        throw ('QEMU exited during boot (exit {0}); see {1}' -f $qemu.ExitCode, $qemuStderrLog)
    }
    $shotIndex++
    if (Save-CleanScreenshot -Port $MonitorPort -ScreenshotDir $shotDir -ShotIndex $shotIndex -Label 'boot') { $shotsTaken++ }
    $null = Invoke-CleanKdBreakIn -Process $script:kdProc -KdLogPath $kdLog -InitScriptPath $kdInit -State $script:kdBreakInState -BudgetSec $BootGapSec
    $shotIndex++
    if (Save-CleanScreenshot -Port $MonitorPort -ScreenshotDir $shotDir -ShotIndex $shotIndex -Label 'boot/LogonUI') { $shotsTaken++ }
    $null = Invoke-CleanKdBreakIn -Process $script:kdProc -KdLogPath $kdLog -InitScriptPath $kdInit -State $script:kdBreakInState -BudgetSec $BootGapSec
    $shotIndex++
    if (Save-CleanScreenshot -Port $MonitorPort -ScreenshotDir $shotDir -ShotIndex $shotIndex -Label 'LogonUI expected') { $shotsTaken++ }

    # Log in as MICPE (blank password, single user tile).
    $null = Send-CleanKey -Port $MonitorPort -Key 'ret' -Label 'Enter at LogonUI (log in as MICPE)'
    $null = Invoke-CleanKdBreakIn -Process $script:kdProc -KdLogPath $kdLog -InitScriptPath $kdInit -State $script:kdBreakInState -BudgetSec $LoginWaitSec
    $shotIndex++
    if (Save-CleanScreenshot -Port $MonitorPort -ScreenshotDir $shotDir -ShotIndex $shotIndex -Label 'desktop after login') { $shotsTaken++ }
    Start-Sleep -Seconds 30
    $shotIndex++
    if (Save-CleanScreenshot -Port $MonitorPort -ScreenshotDir $shotDir -ShotIndex $shotIndex -Label 'desktop settled') { $shotsTaken++ }

    # Open the Start menu (StartAllBack / Start11 must be rendering it).
    $null = Send-CleanKey -Port $MonitorPort -Key 'meta_l' -Label 'Windows key (open Start menu)'
    Start-Sleep -Seconds $StartMenuWaitSec
    $shotIndex++
    if (Save-CleanScreenshot -Port $MonitorPort -ScreenshotDir $shotDir -ShotIndex $shotIndex -Label 'Start menu') { $shotsTaken++ }
    $null = Send-CleanKey -Port $MonitorPort -Key 'esc' -Label 'Escape (close Start menu)'
    Start-Sleep -Seconds 5
    $shotIndex++
    if (Save-CleanScreenshot -Port $MonitorPort -ScreenshotDir $shotDir -ShotIndex $shotIndex -Label 'desktop after Start menu') { $shotsTaken++ }

    # Round 41: if the last shot is a pure black screen, the guest may
    # have died after the last capture (round 40 control pass: shot-07
    # pure black, no BSOD captured, 0x5A unconfirmable). Give it one
    # more chance: wait 30 s and capture shot-08, which the
    # classification loop below picks up automatically (ShotsExpected
    # is $shotIndex, so the count adapts). Only when the last shot is
    # black -- a BSOD or desktop needs no re-capture. Best-effort: a
    # missing/unreadable shot-07 or a dead monitor means no re-capture,
    # never a throw here.
    $recaptureBlackScreen = $false
    try {
        $lastShotPath = Join-Path $shotDir ("shot-{0:d2}.ppm" -f $shotIndex)
        if (Test-Path -LiteralPath $lastShotPath) {
            $lastClassification = (Test-CleanScreenshot -Path $lastShotPath).Classification
            $recaptureBlackScreen = Test-CleanBlackScreenRecapture -LastClassification $lastClassification -QemuRunning (-not $qemu.HasExited)
        }
    }
    catch {
        Write-Host ("!!! black-screen re-capture check failed ($($_.Exception.Message)); continuing without it")
    }
    if ($recaptureBlackScreen) {
        Write-Host 'last shot is a black screen; waiting 30 s and capturing one more (shot-08)'
        Start-Sleep -Seconds 30
        $shotIndex++
        if (Save-CleanScreenshot -Port $MonitorPort -ScreenshotDir $shotDir -ShotIndex $shotIndex -Label 're-capture after black screen') { $shotsTaken++ }
    }

    Write-Host ("clean QEMU verify: {0} of {1} screenshots captured in {2}" -f $shotsTaken, $shotIndex, $shotDir)
    if ($shotsTaken -eq 0) {
        throw 'no screenshots were captured; QEMU produced no display output'
    }

    # Shot list for the step summary / artifact upload.
    Get-ChildItem -LiteralPath $shotDir -File -Filter 'shot-*.ppm' |
        Sort-Object Name |
        ForEach-Object { Write-Host ("  shot: {0} ({1:N0} bytes)" -f $_.Name, $_.Length) }

    # Screen-content gate (round 10 lesson): counting screenshots is not
    # a pass/fail signal -- round 10 captured 7 of 7 while the guest had
    # died on the Windows Recovery screen. Classify each shot by its
    # dominant content; a blue failure screen (Recovery or BSOD) anywhere
    # in the run means the system never booted, so the step fails and
    # says which kind it was instead of pressing Enter / Win into a dead
    # guest and calling it a pass. Round 14 lesson: do not default the
    # blame to 0xc0000428 -- the blue screen there was a bugcheck
    # (IO1 INITIALIZATION FAILED), not Recovery.
    $classifications = @()
    Get-ChildItem -LiteralPath $shotDir -File -Filter 'shot-*.ppm' |
        Sort-Object Name |
        ForEach-Object {
            try {
                $c = Test-CleanScreenshot -Path $_.FullName
                $classifications += $c
                Write-Host ("  shot content: {0}: {1} (blue {2:P0}, black {3:P0}, blue mean RGB {4:N0}/{5:N0}/{6:N0}, {7} sampled)" -f $_.Name, $c.Classification, $c.BlueFraction, $c.BlackFraction, $c.BlueMeanR, $c.BlueMeanG, $c.BlueMeanB, $c.Sampled)
            }
            catch {
                Write-Host ("!!! could not classify {0}: {1} (treated as unknown, not a failure)" -f $_.Name, $_.Exception.Message)
            }
        }
    $blueFailureShots = @($classifications | Where-Object { $_.Classification -eq 'Recovery' -or $_.Classification -eq 'BlueScreen' })
    # Round 23: remember whether the guest died on a bugcheck blue
    # screen, so the finally block below can snapshot guest RAM
    # (Invoke-CleanGuestMemoryDump) before quitting QEMU. Set here,
    # before the gate throws -- the finally block is the only place
    # that can still reach the monitor.
    $script:blueScreenSeen = (@($blueFailureShots | Where-Object { $_.Classification -eq 'BlueScreen' }).Count -gt 0)
    if ($blueFailureShots.Count -gt 0) {
        $names = ($blueFailureShots | ForEach-Object { Split-Path -Leaf $_.Path }) -join ', '
        $kinds = [System.Collections.Generic.List[string]]::new()
        $recoveryCount = @($blueFailureShots | Where-Object { $_.Classification -eq 'Recovery' }).Count
        if ($recoveryCount -gt 0) { $kinds.Add(("{0} show(s) the Windows Recovery screen" -f $recoveryCount)) }
        $bsodCount = @($blueFailureShots | Where-Object { $_.Classification -eq 'BlueScreen' }).Count
        if ($bsodCount -gt 0) { $kinds.Add(("{0} show(s) a bugcheck blue screen (BSOD)" -f $bsodCount)) }
        throw ("QEMU screen check failed: {0} -- the system never reached LogonUI/desktop: {1}" -f ($kinds -join '; '), $names)
    }
    # Round 36: the black-screen gate is waived when live KD
    # captured a bugcheck -- the guest did not stall at firmware, it
    # bugchecked under the debugger (which never draws a BSOD), so
    # "every screenshot is a black screen" mislabels the round.
    # The round still fails -- the guest never reached LogonUI --
    # but on the captured bugcheck, not on the screen. Only the KD
    # pass can be waived (the control pass has no kd.log, so
    # Test-CleanKdBugcheckCaptured is false there); a KD pass with
    # no capture still fails on the black screen as before.
    # Round 32: the shutdown grace wait. lsass has already
    # exited but no shutdown hit has landed -- the guest may
    # still be walking the panic path, stretched past the
    # fixed screenshot window by the breakpoint reads (round
    # 31). Give it up to 90 seconds to reach NtShutdownSystem
    # before the black-screen gate judges the round; the wait
    # costs 0 seconds in every other case (no lsass exit, or
    # the shutdown already landed).
    $null = Wait-CleanKdShutdown -KdLogPath $kdLog -TimeoutSec 90 -PollIntervalSec 5
    $kdCaptured = Test-CleanKdBugcheckCaptured -KdLogPath $kdLog -KdTransport $KdTransport
    $blackScreenError = Get-CleanBlackScreenGateError -Classifications $classifications -KdCaptured $kdCaptured
    # Round 45: KD evidence grace wait. Round 44's log ended after
    # the 2nd smss exit: the screen gate fired ~178 s after the
    # breakpoints were set, the guest was still frozen inside the
    # 2nd smss PROCESS EXIT command, and QEMU was quit before lsass
    # ever died -- so the round 44 (b) plan (decide A/B/C from
    # LSAERR) never got its input. The round 32 grace wait above
    # only fires AFTER lsass exited; this one fires BEFORE it --
    # the complementary trigger. It is gated on $blackScreenError
    # so a guest that reached LogonUI costs 0 seconds (lsass is
    # alive there, so the wait would otherwise burn the full
    # timeout on a passing round); a missing log (control pass)
    # also returns at once. $kdCaptured and $blackScreenError are
    # recomputed after the wait: a bugcheck landing during the
    # wait must flip the round 36 waiver, or the verdict would
    # mislabel a bugcheck round as a black-screen stall.
    if ($blackScreenError) {
        $null = Wait-CleanKdLsassExit -KdLogPath $kdLog -TimeoutSec 120 -PollIntervalSec 5 -QemuProcess $qemu
        $kdCaptured = Test-CleanKdBugcheckCaptured -KdLogPath $kdLog -KdTransport $KdTransport
        $blackScreenError = Get-CleanBlackScreenGateError -Classifications $classifications -KdCaptured $kdCaptured
    }
    # Round 18 (seed rerun 18): the guest may power itself off
    # without bugchecking (r17: both passes stopped at
    # HalpPowerWriteResetCommand+0xf3, no KeBugCheckEx, no dump).
    # The shutdown breakpoints in the KD init script catch the
    # request (NtShutdownSystem) and the power write
    # (HalpPowerWriteResetCommand) with the call stack. When either
    # fired, the round failed on the shutdown, not on a black-screen
    # boot stall -- the black-screen message would mislabel it.
    # Only the KD pass can capture this (the control pass has no
    # kd.log, so both flags stay false there).
    $kdShutdown = ConvertFrom-CleanKdLog -Content (Get-Content -LiteralPath $kdLog -Raw -ErrorAction SilentlyContinue) -Transport $KdTransport
    if ($kdShutdown.ShutdownRequested -or $kdShutdown.PowerWriteHit) {
        # Round 21: name the caller in the verdict when the parser
        # found one (from the !thread Owning Process line).
        $caller = if ($kdShutdown.ShutdownCallerProcess) { ('; shutdown caller: {0}' -f $kdShutdown.ShutdownCallerProcess) } else { '' }
        # Round 31: the panic-trigger branch and the wininit
        # load-event branch are DELETED with the panic breakpoint
        # and the load trap (nine rounds deferred, zero产出).
        # Only the ShutdownStrings fallback stays: the shutdown
        # command read the same two strings off the trap frame
        # in round 26 logs, so an old log still names its
        # trigger that way.
        $panic = ''
        if ($kdShutdown.ShutdownStrings -and $kdShutdown.ShutdownStrings.Count -gt 0) {
            $panic = ('; panic shutdown trigger: {0}' -f ($kdShutdown.ShutdownStrings -join ', '))
        }
        # Round 32: the dead-process / last-error / LSA-error
        # evidence lives in Get-CleanKdVerdictEvidence now (the
        # black-screen throw below reuses it): the evidence does
        # not depend on the shutdown hit, only the caller and
        # panic lines do.
        $dead = Get-CleanKdVerdictEvidence -KdShutdown $kdShutdown
        # Round 26: name only the shutdown path that actually
        # fired. The round 25 verdict wrote
        # HalpPowerWriteResetCommand even though that breakpoint
        # never hit -- the shutdown was proven by the
        # NtShutdownSystem call stack alone.
        $shutdownHow = if ($kdShutdown.PowerWriteHit) { 'NtShutdownSystem/HalpPowerWriteResetCommand' } else { 'NtShutdownSystem' }
        throw ('QEMU screen check: live KD captured a guest-initiated shutdown ({0}; call stack in micpe-kd.log{1}{2}{3}); the guest never reached LogonUI -- not a black-screen boot stall' -f $shutdownHow, $caller, $panic, $dead)
    }
    # Round 32: the black-screen failure carries the same
    # evidence as the shutdown throw (dead process, last
    # error, LSA error + history) -- a log truncated after
    # the lsass exit (round 31) still names its evidence.
    # The shutdown caller / panic lines stay in the gate
    # above: they only exist when a shutdown was captured.
    if ($blackScreenError) { throw ($blackScreenError + (Get-CleanKdVerdictEvidence -KdShutdown $kdShutdown)) }
    if ($kdCaptured -and $classifications.Count -gt 0 -and @($classifications | Where-Object { $_.Classification -ne 'Boot' }).Count -eq 0) {
        $kdParsed = ConvertFrom-CleanKdLog -Content (Get-Content -LiteralPath $kdLog -Raw -ErrorAction SilentlyContinue) -Transport $KdTransport
        $code = if ($kdParsed.BugCheck) { $kdParsed.BugCheck.BugCheckCode } elseif ($kdParsed.KeBugCheckExArgs) { $kdParsed.KeBugCheckExArgs.Code } else { 'unknown' }
        throw ("QEMU screen check: live KD captured bugcheck {0} (parameters in micpe-bugcheck.txt); the guest never reached LogonUI -- not a black-screen boot stall" -f $code)
    }
    $logonShot = @($classifications | Where-Object { (Split-Path -Leaf $_.Path) -eq 'shot-03.ppm' })
    if ($logonShot.Count -gt 0 -and $logonShot[0].Classification -eq 'Boot') {
        Write-Host '!!! shot-03 is still a black screen at LogonUI time (slow boot?); the later shots decide'
    }
}
finally {
    # Round 29: ask the monitor what state the guest is in BEFORE
    # anything kills QEMU -- the round 28 freeze needs a second
    # witness besides the screenshots: is the guest paused (held at
    # the initial breakpoint by the debugger), running (spinning
    # somewhere with no display output), or triple-faulted (dead)?
    # Best-effort only; a dead monitor never changes the verdict.
    # The text lands in micpe-bugcheck.txt via -MonitorStatus on
    # the capture call below, and is also printed to the step log.
    $monitorStatusLines = @()
    try {
        $monitorResponses = @{}
        # Round 30: info vcpus is an unknown command on this QEMU
        # (both round 29 passes said so); info cpus is the one that
        # answers.
        foreach ($monitorQuery in @('info status', 'info registers', 'info cpus', 'info pci')) {
            try {
                # WaitForPromptSec (not -ReadResponse): the banner is
                # drained first and the read runs until the command's
                # own completion prompt, so a long 'info registers'
                # output arrives whole instead of truncated at a
                # 2 s read gap.
                $monitorResponses[$monitorQuery] = Invoke-CleanMonitorCommand -Port $MonitorPort -Command $monitorQuery -WaitForPromptSec 10
            }
            catch {
                $monitorResponses[$monitorQuery] = ('query failed: {0}' -f $_.Exception.Message)
            }
        }
        $monitorStatusLines = Format-CleanMonitorStatus -InfoStatus $monitorResponses['info status'] -InfoRegisters $monitorResponses['info registers'] -InfoCpus $monitorResponses['info cpus'] -InfoPci $monitorResponses['info pci']
        Write-Host ($monitorStatusLines -join "`n")
    }
    catch {
        Write-Host ("!!! monitor status query failed (diagnostic only): {0}" -f $_.Exception.Message)
        $monitorStatusLines = @()
    }
    # Round 23: while the guest is still halted on the blue screen,
    # snapshot its RAM through the monitor. The ELF dump is the
    # alternative parameter source when the guest never wrote a
    # dedicated dump file (round 22: the retained .vhd held only a
    # freshly formatted empty NTFS volume). It must happen BEFORE
    # 'quit': once QEMU exits the memory is gone. Best-effort only;
    # a failure here never changes the run's verdict.
    if ($script:blueScreenSeen) {
        try {
            $elfPath = Join-Path $WorkDir 'guest-memory.elf'
            if (Invoke-CleanGuestMemoryDump -Port $MonitorPort -ElfPath $elfPath) {
                $script:guestMemoryElf = $elfPath
            }
        }
        catch {
            Write-Host "!!! guest-memory dump failed (diagnostic only): $($_.Exception.Message)"
        }
    }
    try {
        $null = Invoke-CleanMonitorCommand -Port $MonitorPort -Command 'quit'
    }
    catch {
        # Monitor already gone (QEMU exited); nothing to quit.
    }
    # Round 50: $qemu can still be $null here when the start
    # itself failed inside the try (StrictMode would throw on an
    # unassigned variable, masking the real error).
    if ($null -ne $qemu -and -not $qemu.HasExited) {
        $qemu.WaitForExit(15000)
        if ($null -ne $qemu -and -not $qemu.HasExited) {
            $qemu.Kill()
        }
    }
    # Round 32: record QEMU's exit code (and where its stderr went)
    # whenever it died -- round 31's QEMU died ~100 s in and the run
    # log never said why. A code here plus micpe-qemu-stderr.log is
    # the first witness for the next round; the boot-wait check above
    # throws on the same fact while QEMU is still the story.
    if ($null -ne $qemu -and $qemu.HasExited) {
        Write-Host ('QEMU exit code: {0} (stderr: {1})' -f $qemu.ExitCode, $qemuStderrLog)
    }
    # Round 26: stop the live KD session now that QEMU has exited, so
    # the -logo file is flushed before the capture parses it. cdb
    # normally exits on its own when the TCP connection drops; the
    # kill is the backstop (same shape as the QEMU kill above).
    if ($script:kdProc -and -not $script:kdProc.HasExited) {
        $script:kdProc.WaitForExit(10000)
        if (-not $script:kdProc.HasExited) {
            try { $script:kdProc.Kill() } catch {}
        }
    }
    # Round 27: drain the KD session's stdout/stderr into the console
    # files now that cdb has exited (or been killed): the pipes are
    # closed, so the drain tasks complete with the full transcript.
    # Must run before Dispose().
    if ($script:kdProc) {
        Save-CleanKdConsoleOutput -Process $script:kdProc -OutFile $kdConsoleOut -ErrFile $kdConsoleErr
    }
    if ($script:kdProc) { try { $script:kdProc.Dispose() } catch {} }
    # Round 21: crash-dump capture. Runs even when the screen gate threw
    # (a blue screen is exactly when the dump matters); never changes the
    # run's verdict -- a capture failure is logged, not thrown.
    # Round 23: run it when there is a dump disk to read back OR a
    # guest-memory ELF to scan (the ELF scan lives inside the capture,
    # so the ELF-only case still gets parsed).
    # Round 26: also run it when a KD log exists -- the log is parsed
    # even when the disk and the ELF are both gone.
    # Round 27: also run it when the probe summary exists -- the
    # probe outcomes belong in the report even when the real session
    # never started.
    if (($dumpDiskQcow2 -and (Test-Path -LiteralPath $dumpDiskQcow2)) -or
        ($script:guestMemoryElf -and (Test-Path -LiteralPath $script:guestMemoryElf)) -or
        (Test-Path -LiteralPath $kdLog) -or
        (Test-Path -LiteralPath $kdProbeSummary)) {
        # Round 29: name the debugger binary the session ran (empty
        # when no session ran -- the control pass, or cdb missing).
        $kdDebuggerName = ''
        if ($script:kdProc -and $script:kdProc.PSObject.Properties['KdDebuggerName']) {
            $kdDebuggerName = [string]$script:kdProc.KdDebuggerName
        }
        try {
            $script:crashDumpResult = Invoke-CleanCrashDumpCapture -Qcow2Path $dumpDiskQcow2 -QemuImgPath $qemuImgPath -WorkDir $WorkDir -ElfPath $script:guestMemoryElf -KdLogPath $kdLog -KdProbePath $kdProbeSummary -KdConsoleOutPath $kdConsoleOut -KdConsoleErrPath $kdConsoleErr -KdDebuggerName $kdDebuggerName -MonitorStatus @($monitorStatusLines) -SymbolPrestagePath $symbolPrestageSummary -KdTransport $KdTransport
        }
        catch {
            Write-Host "!!! crash-dump capture failed (diagnostic only, run verdict unchanged): $($_.Exception.Message)"
        }
    }
}

return [pscustomobject]@{
    ScreenshotDir = $shotDir
    ShotsTaken    = $shotsTaken
    ShotsExpected = $shotIndex
    BugCheck      = $script:crashDumpResult
}

}