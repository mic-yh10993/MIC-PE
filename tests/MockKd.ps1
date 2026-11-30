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
#   -lsaerr         : append an LSAERR block after the
#     -ntterminate block -- the lsasrv error-history reads
#     (count 1, array pointer, status 0xC0000225, message
#     'LoadParameters failed'), all SYNTHETIC example values
#     chosen for the parser test, NOT a measured lsass
#     failure. The block is lsass-shaped: the real command
#     reads the history only where lsasrv.dll is loaded.
#     Fires with -ntterminate, BEFORE -processexit at both
#     call sites.
#   -lsaerrfull     : append the FULL LSAERR shape the round
#     32 command emits after the -ntterminate block -- count 3,
#     array pointer, fixed entries 0 'LoadParameters failed'
#     / 1 'LsapDbInitializeServer(1) failed' / 2 'LsapInitLsa
#     failed' (all 0xC0000225 except entry 2 at 0xC0000001),
#     garbage entries 3..4 (status 0, `du` failed), then the
#     LAST block (entry 2 again). All SYNTHETIC example values
#     chosen for the parser test, NOT a measured lsass
#     failure; the shape mirrors the real round 31 log (count
#     3, last = 'LsapInitLsa failed'). Fires with -ntterminate,
#     BEFORE -processexit at both call sites.
#   -lsaerrzero     : once the init script has run, append a
#     fake *** NTTERMINATE HIT *** block plus an LSAERR block
#     whose count is 0 -- the history is empty, so the status
#     (0xDEADBEEF) and message ('GARBAGE-NOT-AN-ERROR') reads
#     are synthetic garbage the parser must ignore. Fires
#     BEFORE -processexit at both call sites.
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
#     -ntterminate / -lsaerr / -lsaerrzero and BEFORE
#     -shutdownhit at both call sites: the exit is the trigger,
#     the panic call is what reaches NtShutdownSystem.
#     Round 29: the mock's exit-block `!thread` lines show Teb 0
#     to match the real r27/r28 logs (the exiting thread's Teb is
#     0 by then). Round 30: the LastError read goes through
#     `.catch { ? poi(poi(@$thread+0xf0)+0x68) }` (`@$thread` is
#     the ETHREAD in kernel mode, _KTHREAD.Teb is 0xF0,
#     _TEB.LastErrorValue is 0x68) -- `@teb` is not usable in a
#     kernel-mode breakpoint command (round 29: `Bad register
#     error`, guest frozen because the error terminated the whole
#     command program and `g` never ran). Round 31: the exit
#     blocks no longer carry the `*** LASTERROR ***` marker --
#     the round 31 exit command dropped that read (five rounds
#     of `Memory access error`, zero产出).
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
#     With -lsaerr the block is followed by the LSAERR block
#     (count 1, synthetic status + message -- see -lsaerr).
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
$lsaErr = $false
$lsaErrFull = $false
$lsaErrZero = $false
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
    if ($args[$i] -eq '-lsaerr') { $lsaErr = $true }
    if ($args[$i] -eq '-lsaerrfull') { $lsaErrFull = $true }
    if ($args[$i] -eq '-lsaerrzero') { $lsaErrZero = $true }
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
$script:mockProcessExitEmitted = $false
$script:mockNtTerminateEmitted = $false
$script:mockNtTerminateBadReadEmitted = $false
$script:mockNtTerminateLsaErrZeroEmitted = $false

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
    if ($lsaErr) {
        # Round 31: the LSAERR block the round 31 command emits
        # after `.reload /user` -- count 1, array pointer, last
        # status 0xC0000225, message 'LoadParameters failed'.
        # All SYNTHETIC example values, NOT a measured failure.
        Add-MockKdLogLine -Line 'kd> .reload /user'
        Add-MockKdLogLine -Line 'Loading User Symbols'
        Add-MockKdLogLine -Line '*** LSAERR ***'
        Add-MockKdLogLine -Line 'Evaluate expression: 1 = 00000000`00000001'
        Add-MockKdLogLine -Line 'Evaluate expression: 2412750843728 = 00000231`c3282f50'
        Add-MockKdLogLine -Line 'Evaluate expression: 3221226021 = 00000000`c0000225'
        Add-MockKdLogLine -Line '00000231`c3282f58  "LoadParameters failed"'
    }
    if ($lsaErrFull) {
        # Round 32: the full LSAERR shape the round 32 command
        # emits after `.reload /user` -- count 3, array pointer,
        # fixed entries 0..2, garbage entries 3..4 (the command
        # has no branch: it reads all five fixed slots, and the
        # uninitialised slots past the count read back status 0
        # with an unreadable message pointer), then the LAST
        # block (same slot as entry 2). All SYNTHETIC example
        # values, NOT a measured failure -- the shape mirrors
        # the real round 31 log (count 3, last = 'LsapInitLsa
        # failed'); the per-entry statuses are test data.
        Add-MockKdLogLine -Line 'kd> .reload /user'
        Add-MockKdLogLine -Line 'Loading User Symbols'
        Add-MockKdLogLine -Line '*** LSAERR ***'
        Add-MockKdLogLine -Line 'Evaluate expression: 3 = 00000000`00000003'
        Add-MockKdLogLine -Line 'Evaluate expression: 2412750843728 = 00000231`c3282f50'
        Add-MockKdLogLine -Line '*** LSAERR 0 ***'
        Add-MockKdLogLine -Line 'Evaluate expression: 3221226021 = 00000000`c0000225'
        Add-MockKdLogLine -Line '00000231`c3282f58  "LoadParameters failed"'
        Add-MockKdLogLine -Line '*** LSAERR 1 ***'
        Add-MockKdLogLine -Line 'Evaluate expression: 3221226021 = 00000000`c0000225'
        Add-MockKdLogLine -Line '00000231`c3282f68  "LsapDbInitializeServer(1) failed"'
        Add-MockKdLogLine -Line '*** LSAERR 2 ***'
        Add-MockKdLogLine -Line 'Evaluate expression: 3221225473 = 00000000`c0000001'
        Add-MockKdLogLine -Line '00000231`c3282f78  "LsapInitLsa failed"'
        Add-MockKdLogLine -Line '*** LSAERR 3 ***'
        Add-MockKdLogLine -Line 'Evaluate expression: 0 = 00000000`00000000'
        Add-MockKdLogLine -Line 'Memory access error'
        Add-MockKdLogLine -Line '*** LSAERR 4 ***'
        Add-MockKdLogLine -Line 'Evaluate expression: 0 = 00000000`00000000'
        Add-MockKdLogLine -Line 'Memory access error'
        Add-MockKdLogLine -Line '*** LSAERR LAST ***'
        Add-MockKdLogLine -Line 'Evaluate expression: 3221225473 = 00000000`c0000001'
        Add-MockKdLogLine -Line '00000231`c3282f78  "LsapInitLsa failed"'
    }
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

function Add-MockKdNtTerminateLsaErrZero {
    # Round 31: a fake NTTERMINATE HIT block plus an LSAERR block
    # whose count is 0 -- the history is empty, so the status
    # (0xDEADBEEF) and message ('GARBAGE-NOT-AN-ERROR') reads are
    # synthetic garbage the parser must ignore. Same csrss.exe
    # block shape as Add-MockKdNtTerminate; the LSAERR values are
    # SYNTHETIC, NOT a measured failure. Fires BEFORE -processexit
    # at both call sites.
    if ($script:mockNtTerminateLsaErrZeroEmitted) { return }
    $script:mockNtTerminateLsaErrZeroEmitted = $true
    Add-MockKdLogLine -Line '*** NTTERMINATE HIT ***'
    Add-MockKdLogLine -Line 'THREAD ffff8009b851a080  Cid 022c.02a0  Teb: 00000098aef7f000 Win32Thread: 0000000000000000 RUNNING on processor 0'
    Add-MockKdLogLine -Line 'Not impersonating'
    Add-MockKdLogLine -Line 'Owning Process            ffff8009b851a080       Image:         csrss.exe'
    Add-MockKdLogLine -Line 'Evaluate expression: -1 = ffffffff`ffffffff'
    Add-MockKdLogLine -Line 'Evaluate expression: 3221225473 = 00000000`c0000001'
    Add-MockKdLogLine -Line 'Evaluate expression: 3221226021 = 00000000`c0000225'
    Add-MockKdLogLine -Line 'kd> .reload /user'
    Add-MockKdLogLine -Line 'Loading User Symbols'
    Add-MockKdLogLine -Line '*** LSAERR ***'
    Add-MockKdLogLine -Line 'Evaluate expression: 0 = 00000000`00000000'
    Add-MockKdLogLine -Line 'Evaluate expression: 2412750843728 = 00000231`c3282f50'
    Add-MockKdLogLine -Line 'Evaluate expression: 3735928559 = 00000000`deadbeef'
    Add-MockKdLogLine -Line '00000000`deadbeef  "GARBAGE-NOT-AN-ERROR"'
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
    # Fires AFTER -ntterminate / -lsaerr / -lsaerrzero at both call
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
}

function Convert-MockKdBreakpointCommand {
    # Round 36: real kd.exe parses the double-quoted command string
    # of `bu <addr> "<commands>"` with C-style escapes (Learn,
    # bp, bu, bm: "You can use standard C-control characters (such
    # as \n and \")"). `\\` is a literal backslash; any other `\X`
    # drops the backslash -- live evidence r35 kd.log line 71 `bl`
    # echo: the stored NtTerminateProcess command lost all six
    # single backslashes of the `!reg querykey \REGISTRY\...` path
    # (REGISTRYMACHINESYSTEMControlSet001ControlMiniNT). The mock
    # applies the same rule so a probe whose path survives the
    # round trip can be told apart from one that does not.
    param([string] $Command)
    $out = [System.Text.StringBuilder]::new()
    $i = 0
    while ($i -lt $Command.Length) {
        $c = $Command[$i]
        if ($c -eq '\' -and ($i + 1) -lt $Command.Length) {
            $next = $Command[$i + 1]
            if ($next -eq '\' -or $next -eq '"') { $null = $out.Append($next); $i += 2; continue }
            # Unrecognised escape: kd drops the backslash, keeps the char.
            $null = $out.Append($next); $i += 2; continue
        }
        $null = $out.Append($c); $i++
    }
    return $out.ToString()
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
        # Round 36: log the command as kd stores it, after the
        # C-style unescape of the quoted string. A probe path written
        # with single backslashes arrives here with none left.
        # Round 37: MOCK-BP-STORED is the STORED command, not the
        # `bl` echo -- a real `bl` displays the stored command with
        # every backslash doubled (r36 kd.log line 71 shows 12
        # backslashes while the probe executed with 6), so the mock
        # also logs MOCK-BL-DISPLAY with each backslash doubled.
        if ($t -match '^bu\s+(\S+)\s+"(.*)"$') {
            $stored = Convert-MockKdBreakpointCommand -Command $Matches[2]
            Add-MockKdLogLine -Line ('MOCK-BP-STORED: bu {0} "{1}"' -f $Matches[1], $stored)
            Add-MockKdLogLine -Line ('MOCK-BL-DISPLAY: bu {0} "{1}"' -f $Matches[1], $stored.Replace('\', '\\'))
        }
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
if ($lsaErrZero -and $script:mockScriptRan) {
    # The init script ran at connect (e.g. -bonc): the guest
    # reaches NtTerminateProcess, and the LSA error history is
    # empty (count 0) -- the garbage status/message reads must
    # be ignored by the parser.
    Add-MockKdNtTerminateLsaErrZero
}
if ($processExit -and $script:mockScriptRan) {
    # The init script ran at connect (e.g. -bonc): a process
    # exits first, then the guest shuts itself down.
    Add-MockKdProcessExit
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
    if ($lsaErrZero -and $script:mockScriptRan) {
        # The init script ran at this break-in (e.g. a .break after
        # connect): the guest reaches NtTerminateProcess, and the
        # LSA error history is empty (count 0) -- the garbage
        # status/message reads must be ignored by the parser.
        Add-MockKdNtTerminateLsaErrZero
    }
    if ($processExit -and $script:mockScriptRan) {
        # The init script ran at this break-in (e.g. a .break after
        # connect): a process exits first, then the guest shuts
        # itself down.
        Add-MockKdProcessExit
    }
    if ($shutdownHit -and $script:mockScriptRan) {
        # The init script ran at this break-in (e.g. a .break after
        # connect): the guest runs on and shuts itself down.
        Add-MockKdShutdownHit
    }
}
exit 0
