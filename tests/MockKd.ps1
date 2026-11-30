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
#   -shutdownhit    : once the init script has run (the breakpoints
#     were set), append a fake NTSHUTDOWNSYSTEM HIT block modeled
#     on the real round 20 micpe-kd.log (!thread names winlogon.exe,
#     !peb lists winlogon.exe/ntdll.dll) -- the guest shuts itself
#     down and hits the shutdown breakpoint.
#   -panichit       : once the init script has run, append a fake
#     PANICSYSTEMSHUTDOWN HIT block modeled on the real round 21
#     micpe-kd.log shape -- the death worker (SystemProcessDeath
#     Worker, Win32 Start Address 0x00007ff6db1be4d0) calling
#     InitiatePanicSystemShutdown, with the two `du` strings
#     (csrss.exe, C:\Windows\System32\csrss.exe), !thread naming
#     wininit.exe, and a !process dump with csrss.exe MISSING (it
#     is the dead process). Round 25: NO `Evaluate expression:`
#     lines -- the function takes only the two strings, r8/r9 are
#     not ULONG reason codes (r25 mechanism note), so the command
#     no longer evaluates them. Fires BEFORE -shutdownhit at both
#     call sites: the panic call is what reaches NtShutdownSystem.
#   -wininitload    : once the init script has run, append a fake
#     wininit.exe load event -- the `sxe ld:wininit` trap firing:
#     the *** WININIT LOADED *** marker the -c command echoes,
#     then a `bl` listing in which breakpoint 4 shows a resolved
#     address (00007ff6`db1c36c0, the round 22 synthetic bound
#     form) instead of `u`. Fires BEFORE -panichit at both call
#     sites: the module loads before the death worker calls it.
#   -processexit    : once the init script has run, append a fake
#     process-exit sequence -- csrss.exe exits (*** PROCESS EXIT ***
#     + the single PROCESS block `!process @rdx 0` prints, no
#     dump header), then wininit's death worker reaches
#     NtShutdownSystem (first `k` unresolved, then
#     `.reload /user`, then the second `k` resolving
#     wininit!InitiatePanicSystemShutdown+0x245), then wininit.exe
#     itself exits during the shutdown. Round 25: the exit blocks
#     are the NEW command's shape -- a single PROCESS block per
#     exit, no `**** NT ACTIVE PROCESS DUMP ****` header (that
#     header only comes from `!process 0 0`, which the old
#     `!process @rcx 0` command fell back to when rcx was 0).
#     Round 27: each exit block runs the second `k` after
#     `.reload /user` (resolving ntdll!RtlExitUserProcess+0xb8
#     and KERNEL32!ExitProcess+0x9c; the process's own top frame
#     stays a bare address -- only lsass.pdb is pre-staged), and
#     the shutdown block no longer reads the panic strings off
#     the trap frame (`.trap` falsified in round 26).
#     The real round 24 log shape (TYPE mismatch + fallback dump
#     headed by System) is covered by the parser regression test
#     in QemuArgs.Tests.ps1, not by this mock. Fires AFTER
#     -wininitload and BEFORE -panichit at both call sites: the
#     exit is the trigger, the panic call is what reaches
#     NtShutdownSystem.
#     Round 29: the exit blocks now also carry the `*** LASTERROR
#     ***` marker plus `Memory access error` after the Image line
#     (the round 29 exit command reads `? poi(@teb+0x68)` after
#     `!process @rdx 0`, and the exiting thread's Teb is 0 in the
#     real r27/r28 logs -- the mock's exit-block `!thread` lines
#     now show Teb 0 to match), and the `bl` listing in
#     Add-MockKdWininitLoad gains breakpoint 5
#     (nt!NtTerminateProcess) with the round 29 PspExitProcess
#     command text. Round 30: both reads go through
#     `.catch { ? poi(poi(@$thread+0xf0)+0x68) }` (`@$thread` is
#     the ETHREAD in kernel mode, _KTHREAD.Teb is 0xF0,
#     _TEB.LastErrorValue is 0x68) -- `@teb` is not usable in a
#     kernel-mode breakpoint command (round 29: `Bad register
#     error`, guest frozen because the error terminated the whole
#     command program and `g` never ran).
#   -ntterminate    : once the init script has run, append a fake
#     *** NTTERMINATE HIT *** block BEFORE the process-exit
#     sequence -- the NtTerminateProcess hit precedes the
#     PspExitProcess hit (RtlExitUserProcess ->
#     NtTerminateProcess -> PspExitThread -> PspExitProcess), so
#     the thread is still alive and its Teb is a real address.
#     The block is `!thread` (Owning Process csrss.exe) then the
#     three `?` lines in order: @rcx = -1 (self-termination),
#     @rdx = 0xC0000001 (the exit code), poi(poi(@$thread+0xf0)
#     +0x68) = 0xC0000225. That LastErrorValue is a SYNTHETIC
#     example value chosen for the parser test -- it is NOT a
#     measured failure. Round 30: the parser records this block
#     but no longer takes its value -- only lsass + exit
#     0xC0000001 counts. Fires BEFORE -processexit at both call
#     sites. Use together with -processexit (the full chain).
#   -ntterminatebadread : once the init script has run, append a
#     fake *** NTTERMINATE HIT *** block whose read FAILS -- the
#     caller is a kernel thread (Teb 0), so the
#     `poi(poi(@$thread+0xf0)+0x68)` read inside `.catch`
#     prints `Memory access error` and the session MUST
#     continue (the `.catch` wrapper guarantees `g` runs).
#     Only two Evaluate lines exist; the parser must record the
#     block with a null value instead of dropping it. Fires
#     BEFORE -processexit at both call sites.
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
$shutdownHit = $false
$panicHit = $false
$wininitLoad = $false
$processExit = $false
$ntTerminate = $false
$ntTerminateBadRead = $false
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
    if ($args[$i] -eq '-shutdownhit') { $shutdownHit = $true }
    if ($args[$i] -eq '-panichit') { $panicHit = $true }
    if ($args[$i] -eq '-wininitload') { $wininitLoad = $true }
    if ($args[$i] -eq '-processexit') { $processExit = $true }
    if ($args[$i] -eq '-ntterminate') { $ntTerminate = $true }
    if ($args[$i] -eq '-ntterminatebadread') { $ntTerminateBadRead = $true }
}
if (-not $logo) { exit 1 }

function Add-MockKdLogLine {
    param([string] $Line)
    [System.IO.File]::AppendAllText($logo, ($Line + "`n"))
}

$script:mockBpCount = 0
$script:mockPendingLines = @()
$script:mockScriptRan = $false
$script:mockHitEmitted = $false
$script:mockPanicHitEmitted = $false
$script:mockWininitLoadEmitted = $false
$script:mockProcessExitEmitted = $false
$script:mockNtTerminateEmitted = $false
$script:mockNtTerminateBadReadEmitted = $false

function Add-MockKdWininitLoad {
    # Round 23: a fake wininit.exe load event -- the `sxe
    # ld:wininit` trap firing once the init script ran. The -c
    # command echoes the marker, loads the symbols (`ld wininit`,
    # PDB pre-staged), then `bl` shows the binding state:
    # breakpoint 4 now carries a resolved address
    # (00007ff6`db1c36c0, the round 22 synthetic bound form),
    # not `u`. Round 24: the listing is the five-breakpoint
    # shape -- breakpoint 3 is nt!PspExitProcess
    # (fffff803`3ae9c594 = mock kernel base 0xfffff803`3a800000
    # + RVA 0x69c594), and the NtShutdownSystem command carries
    # the `.reload /user; k` pair. Emitted once, only after the
    # init script ran.
    if ($script:mockWininitLoadEmitted) { return }
    $script:mockWininitLoadEmitted = $true
    Add-MockKdLogLine -Line '*** WININIT LOADED ***'
    Add-MockKdLogLine -Line '     0 e Disable Clear  fffff803`3a828f20     0001 (0001) nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; ? @rcx; ? @rdx; ? @r8; ? @r9; ? poi(@rsp+0x20); du poi(@r8+8); du poi(@r9+8); g"'
    Add-MockKdLogLine -Line '     1 e Disable Clear  fffff803`3a9f4c90     0001 (0001) nt!NtShutdownSystem ".echo *** NTSHUTDOWNSYSTEM HIT ***; k; r; .reload /user; k; !thread; !peb; !process 0 0; g"'
    Add-MockKdLogLine -Line '     2 e Disable Clear  fffff803`3a8f943c     0001 (0001) nt!HalpPowerWriteResetCommand ".echo *** HALPPOWERWRITERESETCOMMAND HIT ***; k; r; g"'
    Add-MockKdLogLine -Line '     3 e Disable Clear  fffff803`3ae9c594     0001 (0001) nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; .echo *** LASTERROR ***; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; g"'
    Add-MockKdLogLine -Line '     4 e Disable Clear  00007ff6`db1c36c0     0001 (0001) wininit!InitiatePanicSystemShutdown ".echo *** PANICSYSTEMSHUTDOWN HIT ***; k; r; du poi(@rcx+8); du poi(@rdx+8); !thread; !process 0 0; g"'
    Add-MockKdLogLine -Line '     5 e Disable Clear  fffff803`3a9f5000     0001 (0001) nt!NtTerminateProcess ".echo *** NTTERMINATE HIT ***; !thread; ? @rcx; ? @rdx; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; g"'
}

function Add-MockKdPanicHit {
    # Round 22: a fake PANICSYSTEMSHUTDOWN HIT block, modeled on
    # the real round 21 micpe-kd.log shape -- the thread that calls
    # NtShutdownSystem is wininit's SystemProcessDeathWorker (Win32
    # Start Address 0x00007ff6db1be4d0, thread Cid 027c.0350), so
    # the panic call happens first: this block names the dead
    # process (the `du` strings: csrss.exe and its full path --
    # modeled, the real strings are unknown; the mock only proves
    # the wiring), then !thread (Owning Process wininit.exe) and
    # a !process dump that is MISSING csrss.exe (it died -- that
    # is why wininit panics). Round 25: no `Evaluate expression:`
    # lines -- r8/r9 are not parameters, the command does not
    # evaluate them.
    # Emitted once, only after the init script ran (so the
    # breakpoints were actually set).
    if ($script:mockPanicHitEmitted) { return }
    $script:mockPanicHitEmitted = $true
    Add-MockKdLogLine -Line '*** PANICSYSTEMSHUTDOWN HIT ***'
    Add-MockKdLogLine -Line ' # Child-SP          RetAddr               Call Site'
    Add-MockKdLogLine -Line '00 ffff800b`47a77a60 fffff804`437f4c90     wininit!InitiatePanicSystemShutdown'
    Add-MockKdLogLine -Line '01 ffff800b`47a77b00 00007ff6`db1c3905     wininit!SystemProcessDeathWorker+0x1a0'
    Add-MockKdLogLine -Line '02 00000098`aef7f618 00000000`00000000     ntdll!RtlUserThreadStart+0x28'
    Add-MockKdLogLine -Line 'rax=fffff802583f4c90 rbx=ffff8009b86e4080 rcx=0000000000000001'
    Add-MockKdLogLine -Line 'rdx=0000000000000000 rsi=00000098aef7f728 rdi=0000000000000000'
    Add-MockKdLogLine -Line 'rip=fffff802583f4c90 rsp=ffffa9088723f9d8 rbp=ffffa9088723fa60'
    Add-MockKdLogLine -Line ' r8=00000098aef7f518  r9=0000000000000000 r10=fffff802583f4c90'
    Add-MockKdLogLine -Line 'r11=0000000000527e20 r12=0000000000000000 r13=00007ff6dc172208'
    Add-MockKdLogLine -Line 'r14=0000000000000001 r15=0000000000000001'
    Add-MockKdLogLine -Line 'iopl=0         nv up ei pl zr na po nc'
    Add-MockKdLogLine -Line 'cs=0010  ss=0018  ds=002b  es=002b  fs=0053  gs=002b             efl=00040246'
    Add-MockKdLogLine -Line 'wininit!InitiatePanicSystemShutdown:'
    Add-MockKdLogLine -Line '00007ff6`db1c36c0 48895c2410      mov     qword ptr [rsp+10h],rbx'
    Add-MockKdLogLine -Line 'csrss.exe'
    Add-MockKdLogLine -Line 'C:\Windows\System32\csrss.exe'
    Add-MockKdLogLine -Line 'THREAD ffff8009b851a080  Cid 027c.0350  Teb: 00000098aef7f000 Win32Thread: 0000000000000000 RUNNING on processor 0'
    Add-MockKdLogLine -Line 'Not impersonating'
    Add-MockKdLogLine -Line 'DeviceMap                 ffff8009b851a080'
    Add-MockKdLogLine -Line 'Owning Process            ffff8009b851a080       Image:         wininit.exe'
    Add-MockKdLogLine -Line 'Attached Process          N/A            Image:         N/A'
    Add-MockKdLogLine -Line 'Wait Start TickCount      182835891      Ticks: 0'
    Add-MockKdLogLine -Line 'Context Switch Count      5989           IdealProcessor: 3'
    Add-MockKdLogLine -Line 'Win32 Start Address 0x00007ff6db1be4d0'
    Add-MockKdLogLine -Line 'Stack Init ffff95818476add0 Current ffff958184769d30'
    Add-MockKdLogLine -Line 'Base ffff95818476b000 Limit ffff958184765000 Call 0000000000000000'
    Add-MockKdLogLine -Line '**** NT ACTIVE PROCESS DUMP ****'
    Add-MockKdLogLine -Line 'PROCESS ffff8009b851a080'
    Add-MockKdLogLine -Line '    SessionId: 1  Cid: 027c    Peb: 98aea38000  ParentCid: 0274'
    Add-MockKdLogLine -Line '    DirBase: 111499000  ObjectTable: ffffe50216caf9c0  HandleCount: 130.'
    Add-MockKdLogLine -Line '    Image: wininit.exe'
    Add-MockKdLogLine -Line 'Shutdown occurred at (Sat Nov 29 02:42:28.412 2026 (UTC + 0:00))...unloading all symbol tables.'
}

function Add-MockKdShutdownHit {
    # Round 21: a fake NTSHUTDOWNSYSTEM HIT block, modeled on the
    # real round 20 micpe-kd.log (02:42:28, kernel up ~143 s): the
    # call stack with the two unsigned user-mode frames, the
    # !thread output naming winlogon.exe as the owning process,
    # the !peb module list (winlogon.exe at 00007ff6`dc100000,
    # ntdll.dll), and the !process dump (no LogonUI, no explorer).
    # Round 27: the block ends with the `!process` dump -- the
    # shutdown command no longer runs `.trap` (round 26 falsified
    # it: the trap frame zeroes the registers and the `du` lines
    # mis-parse, r27-diag/mechanism-note.md), so no trap block is
    # emitted and the parser leaves the shutdown strings empty.
    # Emitted once, only after the init script ran (so the
    # breakpoints were actually set).
    if ($script:mockHitEmitted) { return }
    $script:mockHitEmitted = $true
    Add-MockKdLogLine -Line '*** NTSHUTDOWNSYSTEM HIT ***'
    Add-MockKdLogLine -Line ' # Child-SP          RetAddr               Call Site'
    Add-MockKdLogLine -Line '00 ffffa908`8723f9d8 fffff802`5823dce5     nt!NtShutdownSystem'
    Add-MockKdLogLine -Line '01 ffffa908`8723f9e0 00007fff`a5ef2654     nt!KiSystemServiceCopyEnd+0x25'
    Add-MockKdLogLine -Line '02 00000098`aef7f618 00007ff6`dc133905     0x00007fff`a5ef2654'
    Add-MockKdLogLine -Line '03 00000098`aef7f620 00000000`00000000     0x00007ff6`dc133905'
    Add-MockKdLogLine -Line 'rax=fffff802583f4c90 rbx=ffff8009b86e4080 rcx=0000000000000001'
    Add-MockKdLogLine -Line 'rdx=0000000000000000 rsi=00000098aef7f728 rdi=0000000000000000'
    Add-MockKdLogLine -Line 'rip=fffff802583f4c90 rsp=ffffa9088723f9d8 rbp=ffffa9088723fa60'
    Add-MockKdLogLine -Line ' r8=00000098aef7f518  r9=0000000000000000 r10=fffff802583f4c90'
    Add-MockKdLogLine -Line 'r11=0000000000527e20 r12=0000000000000000 r13=00007ff6dc172208'
    Add-MockKdLogLine -Line 'r14=0000000000000001 r15=0000000000000001'
    Add-MockKdLogLine -Line 'iopl=0         nv up ei pl zr na po nc'
    Add-MockKdLogLine -Line 'cs=0010  ss=0018  ds=002b  es=002b  fs=0053  gs=002b             efl=00040246'
    Add-MockKdLogLine -Line 'nt!NtShutdownSystem:'
    Add-MockKdLogLine -Line 'fffff802`583f4c90 4883ec28        sub     rsp,28h'
    Add-MockKdLogLine -Line 'THREAD ffff8009b851a080  Cid 02d8.02dc  Teb: 00000098aef7f000 Win32Thread: 0000000000000000 RUNNING on processor 0'
    Add-MockKdLogLine -Line 'Not impersonating'
    Add-MockKdLogLine -Line 'DeviceMap                 ffff8009b851a080'
    Add-MockKdLogLine -Line 'Owning Process            ffff8009b851a080       Image:         winlogon.exe'
    Add-MockKdLogLine -Line 'Attached Process          N/A            Image:         N/A'
    Add-MockKdLogLine -Line 'Wait Start TickCount      182835891      Ticks: 0'
    Add-MockKdLogLine -Line 'Context Switch Count      5989           IdealProcessor: 3'
    Add-MockKdLogLine -Line 'Win32 Start Address 0x00007ff6dc1338d0'
    Add-MockKdLogLine -Line 'Stack Init ffff95818476add0 Current ffff958184769d30'
    Add-MockKdLogLine -Line 'Base ffff95818476b000 Limit ffff958184765000 Call 0000000000000000'
    Add-MockKdLogLine -Line 'PEB at 00000098aea38000'
    Add-MockKdLogLine -Line '    InheritedAddressSpace:    No'
    Add-MockKdLogLine -Line '    ReadImageFileExecOptions: No'
    Add-MockKdLogLine -Line '    BeingDebugged:            No'
    Add-MockKdLogLine -Line '    ImageBaseAddress:         00007ff6dc100000'
    Add-MockKdLogLine -Line '    Ldr                       00007ffda341c4c0'
    Add-MockKdLogLine -Line '    Ldr.Initialized:          Yes'
    Add-MockKdLogLine -Line '    Ldr.InMemoryOrderModuleList:         00000231c3282f50 . 00000231c32af480'
    Add-MockKdLogLine -Line '                    Base TimeStamp                     Module'
    Add-MockKdLogLine -Line '            7ff6dc100000 61fc30c0 Feb 04 03:45:04 2022 C:\Windows\System32\winlogon.exe'
    Add-MockKdLogLine -Line '            7ffda32b0000 8a1bb6f3 Jun 05 07:08:35 2043 C:\Windows\SYSTEM32\ntdll.dll'
    Add-MockKdLogLine -Line '**** NT ACTIVE PROCESS DUMP ****'
    Add-MockKdLogLine -Line 'PROCESS ffff8009b851a080'
    Add-MockKdLogLine -Line '    SessionId: 1  Cid: 02d8    Peb: 98aea38000  ParentCid: 0274'
    Add-MockKdLogLine -Line '    DirBase: 111499000  ObjectTable: ffffe50216caf9c0  HandleCount: 130.'
    Add-MockKdLogLine -Line '    Image: winlogon.exe'
    Add-MockKdLogLine -Line 'Shutdown occurred at (Sat Nov 29 02:42:28.412 2026 (UTC + 0:00))...unloading all symbol tables.'
}

function Add-MockKdNtTerminate {
    # Round 29: a fake NTTERMINATE HIT block -- the
    # NtTerminateProcess breakpoint firing while csrss.exe's
    # thread is still alive (Teb is a real address, unlike the
    # PspExitProcess hit where it is already 0). The block is
    # `!thread` (Owning Process csrss.exe) then the three `?`
    # lines in fixed order: @rcx = -1 (self-termination), @rdx =
    # 0xC0000001 (the exit code), poi(poi(@$thread+0xf0)+0x68) =
    # 0xC0000225. That LastErrorValue is a SYNTHETIC example value
    # chosen for the parser test -- it is NOT a measured lsass
    # failure. Round 30: the parser records this block but no
    # longer takes its value -- only lsass + exit 0xC0000001
    # counts.
    # Fires BEFORE -processexit at both call sites: the
    # NtTerminateProcess hit precedes the PspExitProcess hit.
    if ($script:mockNtTerminateEmitted) { return }
    $script:mockNtTerminateEmitted = $true
    Add-MockKdLogLine -Line '*** NTTERMINATE HIT ***'
    Add-MockKdLogLine -Line 'THREAD ffff8009b851a080  Cid 022c.02a0  Teb: 00000098aef7f000 Win32Thread: 0000000000000000 RUNNING on processor 0'
    Add-MockKdLogLine -Line 'Not impersonating'
    Add-MockKdLogLine -Line 'Owning Process            ffff8009b851a080       Image:         csrss.exe'
    Add-MockKdLogLine -Line 'Evaluate expression: -1 = ffffffff`ffffffff'
    Add-MockKdLogLine -Line 'Evaluate expression: 3221225473 = 00000000`c0000001'
    Add-MockKdLogLine -Line 'Evaluate expression: 3221226021 = 00000000`c0000225'
}

function Add-MockKdNtTerminateBadRead {
    # Round 30: a fake NTTERMINATE HIT block whose read FAILS --
    # the caller is a kernel thread (Teb 0, the only realistic
    # residual failure for `poi(poi(@$thread+0xf0)+0x68)`), so
    # the read inside `.catch` prints `Memory access error` and
    # the session MUST continue (the `.catch` wrapper guarantees
    # `g` runs). Only two Evaluate lines exist (handle -1, exit
    # code 0); the parser must record the block with a null
    # value instead of dropping it. Fires BEFORE -processexit
    # at both call sites.
    if ($script:mockNtTerminateBadReadEmitted) { return }
    $script:mockNtTerminateBadReadEmitted = $true
    Add-MockKdLogLine -Line '*** NTTERMINATE HIT ***'
    Add-MockKdLogLine -Line 'THREAD ffffa689b546e540  Cid 0004.00a0  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 2'
    Add-MockKdLogLine -Line 'Not impersonating'
    Add-MockKdLogLine -Line 'Owning Process            ffffa689b54f3080       Image:         System'
    Add-MockKdLogLine -Line 'Evaluate expression: -1 = ffffffff`ffffffff'
    Add-MockKdLogLine -Line 'Evaluate expression: 0 = 00000000`00000000'
    Add-MockKdLogLine -Line 'Memory access error'
}

function Add-MockKdProcessExit {
    # Round 24: a fake process-exit sequence. The PspExitProcess
    # breakpoint command is
    # `.echo *** PROCESS EXIT ***; k; .reload /user; k; !thread;
    # !process @rdx 0; g` (round 25: rdx is the EPROCESS; round
    # 26: `k` dumps the kernel stack and `!thread` names the
    # Owning Process of the terminating thread; round 27: the
    # second `k` after `.reload /user` resolves the user-mode
    # frames -- ntdll!RtlExitUserProcess and KERNEL32!ExitProcess
    # here, the process's own top frame stays a bare address
    # because only lsass.pdb is pre-staged, not csrss.pdb), so
    # each exit block is the marker plus the two `k` stacks, the
    # `!thread` output and the exiting process's single PROCESS
    # block (PROCESS, SessionId, DirBase, Image) -- no dump
    # header, no registers, no !peb.
    # The sequence: csrss.exe exits first (its own thread
    # terminates it -- the `k` stack runs through
    # NtTerminateProcess and `!thread` names csrss.exe, the
    # self-kill shape), then wininit's death worker reaches
    # NtShutdownSystem -- the shutdown block is the round 23
    # shape (first `k` unresolved, then `.reload /user`, then
    # the second `k` resolving
    # wininit!InitiatePanicSystemShutdown+0x245, !thread naming
    # wininit.exe), and wininit.exe itself exits only AFTER the
    # shutdown break (it must NOT become the dead process).
    # Round 27: the shutdown command no longer reads the panic
    # strings off the trap frame (`.trap` falsified in round 26),
    # so no trap block is emitted here and the shutdown strings
    # stay empty. The real round 24 log shape (TYPE mismatch +
    # fallback dump headed by System) is covered by the parser
    # regression test in QemuArgs.Tests.ps1, not by this mock.
    # Fires AFTER -wininitload and BEFORE -panichit at both call
    # sites: the exit is the trigger, the panic call is what
    # reaches NtShutdownSystem.
    if ($script:mockProcessExitEmitted) { return }
    $script:mockProcessExitEmitted = $true
    Add-MockKdLogLine -Line '*** PROCESS EXIT ***'
    Add-MockKdLogLine -Line ' # Child-SP          RetAddr               Call Site'
    Add-MockKdLogLine -Line '00 ffff800b`47a77a60 fffff804`437f4c90     nt!PspExitProcess+0x1a2'
    Add-MockKdLogLine -Line '01 ffff800b`47a77b00 fffff804`437f4d10     nt!NtTerminateProcess+0x45'
    Add-MockKdLogLine -Line '02 ffff800b`47a77b28 00007ff6`89b81234     nt!KiSystemServiceCopyEnd+0x25'
    Add-MockKdLogLine -Line '03 00000098`aef7f618 00000000`00000000     ntdll!NtTerminateProcess+0x14'
    Add-MockKdLogLine -Line 'kd> .reload /user'
    Add-MockKdLogLine -Line 'Loading User Symbols'
    Add-MockKdLogLine -Line ' # Child-SP          RetAddr               Call Site'
    Add-MockKdLogLine -Line '00 ffff800b`47a77a60 fffff804`437f4c90     nt!PspExitProcess+0x1a2'
    Add-MockKdLogLine -Line '01 ffff800b`47a77b00 fffff804`437f4d10     nt!NtTerminateProcess+0x45'
    Add-MockKdLogLine -Line '02 ffff800b`47a77b28 00007ff6`89b81234     nt!KiSystemServiceCopyEnd+0x25'
    Add-MockKdLogLine -Line '03 00000098`aef7f618 00007ff6`89b81234     ntdll!NtTerminateProcess+0x14'
    Add-MockKdLogLine -Line '04 00000098`aef7f620 00007ff6`89b81234     ntdll!RtlExitUserProcess+0xb8'
    Add-MockKdLogLine -Line '05 00000098`aef7f628 00007ff6`89b81234     KERNEL32!ExitProcess+0x9c'
    Add-MockKdLogLine -Line '06 00000098`aef7f630 00000000`00000000     0x00007ff6`89b81234'
    Add-MockKdLogLine -Line 'THREAD ffff8009b851a080  Cid 022c.02a0  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 0'
    Add-MockKdLogLine -Line 'Not impersonating'
    Add-MockKdLogLine -Line 'DeviceMap                 ffff8009b851a080'
    Add-MockKdLogLine -Line 'Owning Process            ffff8009b851a080       Image:         csrss.exe'
    Add-MockKdLogLine -Line 'Attached Process          N/A            Image:         N/A'
    Add-MockKdLogLine -Line 'Wait Start TickCount      182835891      Ticks: 0'
    Add-MockKdLogLine -Line 'Context Switch Count      5989           IdealProcessor: 3'
    Add-MockKdLogLine -Line 'Win32 Start Address 0x00007ff6db1be4d0'
    Add-MockKdLogLine -Line 'Stack Init ffff95818476add0 Current ffff958184769d30'
    Add-MockKdLogLine -Line 'Base ffff95818476b000 Limit ffff958184765000 Call 0000000000000000'
    Add-MockKdLogLine -Line 'PROCESS ffff8009b851a080'
    Add-MockKdLogLine -Line '    SessionId: 1  Cid: 0278    Peb: 98aea38000  ParentCid: 0274'
    Add-MockKdLogLine -Line '    DirBase: 111499000  ObjectTable: ffffe50216caf9c0  HandleCount: 130.'
    Add-MockKdLogLine -Line '    Image: csrss.exe'
    Add-MockKdLogLine -Line '*** LASTERROR ***'
    Add-MockKdLogLine -Line 'Memory access error'
    Add-MockKdLogLine -Line '*** NTSHUTDOWNSYSTEM HIT ***'
    Add-MockKdLogLine -Line ' # Child-SP          RetAddr               Call Site'
    Add-MockKdLogLine -Line '00 ffffa908`8723f9d8 fffff802`5823dce5     nt!NtShutdownSystem'
    Add-MockKdLogLine -Line '01 ffffa908`8723f9e0 00007fff`a5ef2654     nt!KiSystemServiceCopyEnd+0x25'
    Add-MockKdLogLine -Line '02 00000098`aef7f618 00007ff6`89bc3905     0x00007fff`a5ef2654'
    Add-MockKdLogLine -Line '03 00000098`aef7f620 00000000`00000000     0x00007ff6`89bc3905'
    Add-MockKdLogLine -Line 'rax=fffff802583f4c90 rbx=ffff8009b86e4080 rcx=0000000000000001'
    Add-MockKdLogLine -Line 'rdx=0000000000000000 rsi=00000098aef7f728 rdi=0000000000000000'
    Add-MockKdLogLine -Line 'rip=fffff802583f4c90 rsp=ffffa9088723f9d8 rbp=ffffa9088723fa60'
    Add-MockKdLogLine -Line ' r8=00000098aef7f518  r9=0000000000000000 r10=fffff802583f4c90'
    Add-MockKdLogLine -Line 'r11=0000000000527e20 r12=0000000000000000 r13=00007ff6dc172208'
    Add-MockKdLogLine -Line 'r14=0000000000000001 r15=0000000000000001'
    Add-MockKdLogLine -Line 'iopl=0         nv up ei pl zr na po nc'
    Add-MockKdLogLine -Line 'cs=0010  ss=0018  ds=002b  es=002b  fs=0053  gs=002b             efl=00040246'
    Add-MockKdLogLine -Line 'kd> .reload /user'
    Add-MockKdLogLine -Line 'Loading User Symbols'
    Add-MockKdLogLine -Line ' # Child-SP          RetAddr               Call Site'
    Add-MockKdLogLine -Line '00 ffffa908`8723f9d8 fffff802`5823dce5     nt!NtShutdownSystem'
    Add-MockKdLogLine -Line '01 ffffa908`8723f9e0 00007fff`a5ef2654     nt!KiSystemServiceCopyEnd+0x25'
    Add-MockKdLogLine -Line '02 00000098`aef7f618 00007ff6`89bc3905     wininit!InitiatePanicSystemShutdown+0x245'
    Add-MockKdLogLine -Line '03 00000098`aef7f620 00000000`00000000     wininit!SystemProcessDeathWorker+0x1a0'
    Add-MockKdLogLine -Line 'THREAD ffff8009b851a080  Cid 0278.034c  Teb: 00000098aef7f000 Win32Thread: 0000000000000000 RUNNING on processor 0'
    Add-MockKdLogLine -Line 'Not impersonating'
    Add-MockKdLogLine -Line 'DeviceMap                 ffff8009b851a080'
    Add-MockKdLogLine -Line 'Owning Process            ffff8009b851a080       Image:         wininit.exe'
    Add-MockKdLogLine -Line 'Attached Process          N/A            Image:         N/A'
    Add-MockKdLogLine -Line 'Wait Start TickCount      182835891      Ticks: 0'
    Add-MockKdLogLine -Line 'Context Switch Count      5989           IdealProcessor: 3'
    Add-MockKdLogLine -Line 'Win32 Start Address 0x00007ff6db1be4d0'
    Add-MockKdLogLine -Line 'Stack Init ffff95818476add0 Current ffff958184769d30'
    Add-MockKdLogLine -Line 'Base ffff95818476b000 Limit ffff958184765000 Call 0000000000000000'
    Add-MockKdLogLine -Line 'PEB at 00000098aea38000'
    Add-MockKdLogLine -Line '    InheritedAddressSpace:    No'
    Add-MockKdLogLine -Line '    ReadImageFileExecOptions: No'
    Add-MockKdLogLine -Line '    BeingDebugged:            No'
    Add-MockKdLogLine -Line '    ImageBaseAddress:         00007ff6db1c0000'
    Add-MockKdLogLine -Line '    Ldr                       00000231c3282f50'
    Add-MockKdLogLine -Line '    Ldr.Initialized:          Yes'
    Add-MockKdLogLine -Line '    Ldr.InMemoryOrderModuleList:         00000231c3282f50 . 00000231c32af480'
    Add-MockKdLogLine -Line '                    Base TimeStamp                     Module'
    Add-MockKdLogLine -Line '            7ff6db1c0000 61fc30c0 Feb 04 03:45:04 2022 C:\Windows\System32\wininit.exe'
    Add-MockKdLogLine -Line '            7ffda32b0000 8a1bb6f3 Jun 05 07:08:35 2043 C:\Windows\SYSTEM32\ntdll.dll'
    Add-MockKdLogLine -Line '**** NT ACTIVE PROCESS DUMP ****'
    Add-MockKdLogLine -Line 'PROCESS ffff8009b851a080'
    Add-MockKdLogLine -Line '    SessionId: 1  Cid: 0278    Peb: 98aea38000  ParentCid: 0274'
    Add-MockKdLogLine -Line '    DirBase: 111499000  ObjectTable: ffffe50216caf9c0  HandleCount: 130.'
    Add-MockKdLogLine -Line '    Image: wininit.exe'
    Add-MockKdLogLine -Line 'Shutdown occurred at (Sat Nov 29 09:52:48.412 2026 (UTC + 0:00))...unloading all symbol tables.'
    Add-MockKdLogLine -Line '*** PROCESS EXIT ***'
    Add-MockKdLogLine -Line ' # Child-SP          RetAddr               Call Site'
    Add-MockKdLogLine -Line '00 ffff800b`47a77a60 fffff804`437f4c90     nt!PspExitProcess+0x1a2'
    Add-MockKdLogLine -Line '01 ffff800b`47a77b00 fffff804`437f4d10     nt!NtTerminateProcess+0x45'
    Add-MockKdLogLine -Line '02 ffff800b`47a77b28 00007ff6`89b81234     nt!KiSystemServiceCopyEnd+0x25'
    Add-MockKdLogLine -Line '03 00000098`aef7f618 00000000`00000000     ntdll!NtTerminateProcess+0x14'
    Add-MockKdLogLine -Line 'kd> .reload /user'
    Add-MockKdLogLine -Line 'Loading User Symbols'
    Add-MockKdLogLine -Line ' # Child-SP          RetAddr               Call Site'
    Add-MockKdLogLine -Line '00 ffff800b`47a77a60 fffff804`437f4c90     nt!PspExitProcess+0x1a2'
    Add-MockKdLogLine -Line '01 ffff800b`47a77b00 fffff804`437f4d10     nt!NtTerminateProcess+0x45'
    Add-MockKdLogLine -Line '02 ffff800b`47a77b28 00007ff6`89b81234     nt!KiSystemServiceCopyEnd+0x25'
    Add-MockKdLogLine -Line '03 00000098`aef7f618 00007ff6`89b81234     ntdll!NtTerminateProcess+0x14'
    Add-MockKdLogLine -Line '04 00000098`aef7f620 00007ff6`89b81234     ntdll!RtlExitUserProcess+0xb8'
    Add-MockKdLogLine -Line '05 00000098`aef7f628 00007ff6`89b81234     KERNEL32!ExitProcess+0x9c'
    Add-MockKdLogLine -Line '06 00000098`aef7f630 00000000`00000000     0x00007ff6`db1be4d0'
    Add-MockKdLogLine -Line 'THREAD ffff8009b851a080  Cid 0278.034c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 0'
    Add-MockKdLogLine -Line 'Not impersonating'
    Add-MockKdLogLine -Line 'DeviceMap                 ffff8009b851a080'
    Add-MockKdLogLine -Line 'Owning Process            ffff8009b851a080       Image:         wininit.exe'
    Add-MockKdLogLine -Line 'Attached Process          N/A            Image:         N/A'
    Add-MockKdLogLine -Line 'Wait Start TickCount      182835891      Ticks: 0'
    Add-MockKdLogLine -Line 'Context Switch Count      5989           IdealProcessor: 3'
    Add-MockKdLogLine -Line 'Win32 Start Address 0x00007ff6db1be4d0'
    Add-MockKdLogLine -Line 'Stack Init ffff95818476add0 Current ffff958184769d30'
    Add-MockKdLogLine -Line 'Base ffff95818476b000 Limit ffff958184765000 Call 0000000000000000'
    Add-MockKdLogLine -Line 'PROCESS ffff8009b851a080'
    Add-MockKdLogLine -Line '    SessionId: 1  Cid: 0278    Peb: 98aea38000  ParentCid: 0274'
    Add-MockKdLogLine -Line '    DirBase: 111499000  ObjectTable: ffffe50216caf9c0  HandleCount: 130.'
    Add-MockKdLogLine -Line '    Image: wininit.exe'
    Add-MockKdLogLine -Line '*** LASTERROR ***'
    Add-MockKdLogLine -Line 'Memory access error'
}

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

if ($wininitLoad -and $script:mockScriptRan) {
    # The init script ran at connect (e.g. -bonc): wininit.exe
    # loads next, the `sxe ld:wininit` trap fires, the symbols
    # load and the deferred breakpoint binds -- before the death
    # worker can call into it.
    Add-MockKdWininitLoad
}
if ($ntTerminate -and $script:mockScriptRan) {
    # The init script ran at connect (e.g. -bonc): the guest
    # reaches NtTerminateProcess first, then the process exits.
    Add-MockKdNtTerminate
}
if ($ntTerminateBadRead -and $script:mockScriptRan) {
    # The init script ran at connect (e.g. -bonc): the guest
    # reaches NtTerminateProcess, but the caller is a kernel
    # thread (Teb 0) -- the `.catch`-guarded read fails and the
    # session must continue to the process exit.
    Add-MockKdNtTerminateBadRead
}
if ($processExit -and $script:mockScriptRan) {
    # The init script ran at connect (e.g. -bonc): a process
    # exits first, then the guest shuts itself down.
    Add-MockKdProcessExit
}
if ($panicHit -and $script:mockScriptRan) {
    # The init script ran at connect (e.g. -bonc): the guest runs
    # on, wininit panics first, then reaches NtShutdownSystem.
    Add-MockKdPanicHit
}
if ($shutdownHit -and $script:mockScriptRan) {
    # The init script ran at connect (e.g. -bonc): the guest runs
    # on and shuts itself down, hitting the shutdown breakpoint.
    Add-MockKdShutdownHit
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
    if ($wininitLoad -and $script:mockScriptRan) {
        # The init script ran at this break-in (e.g. a .break after
        # connect): wininit.exe loads next and the trap fires.
        Add-MockKdWininitLoad
    }
    if ($ntTerminate -and $script:mockScriptRan) {
        # The init script ran at this break-in (e.g. a .break after
        # connect): the guest reaches NtTerminateProcess first,
        # then the process exits.
        Add-MockKdNtTerminate
    }
    if ($ntTerminateBadRead -and $script:mockScriptRan) {
        # The init script ran at this break-in (e.g. a .break after
        # connect): the guest reaches NtTerminateProcess, but the
        # caller is a kernel thread (Teb 0) -- the `.catch`-
        # guarded read fails and the session must continue to
        # the process exit.
        Add-MockKdNtTerminateBadRead
    }
    if ($processExit -and $script:mockScriptRan) {
        # The init script ran at this break-in (e.g. a .break after
        # connect): a process exits first, then the guest shuts
        # itself down.
        Add-MockKdProcessExit
    }
    if ($panicHit -and $script:mockScriptRan) {
        # The init script ran at this break-in (e.g. a .break after
        # connect): wininit panics first, then reaches
        # NtShutdownSystem.
        Add-MockKdPanicHit
    }
    if ($shutdownHit -and $script:mockScriptRan) {
        # The init script ran at this break-in (e.g. a .break after
        # connect): the guest runs on and shuts itself down.
        Add-MockKdShutdownHit
    }
}
exit 0
