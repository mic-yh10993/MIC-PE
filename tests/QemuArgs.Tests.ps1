BeforeAll {
    . "$PSScriptRoot/../src/ci/Invoke-QemuVerify.ps1" -ParseOnly
    $script:TempRoot = [System.IO.Path]::GetTempPath()
}

Describe 'Get-QemuArgs' {
    BeforeAll {
        $script:args = Get-QemuArgs -Iso 'C:\x\MICPE.iso' -ShareDir 'C:\x\share' -MonitorPort 4444
        $script:joined = $script:args -join ' '
    }

    It 'maps the share directory as a writable fat disk' {
        $script:args | Should -Contain 'file=fat:rw:C:\x\share,format=raw,media=disk,if=ide'
    }

    It 'exposes the monitor on tcp' {
        $script:args | Should -Contain 'tcp:127.0.0.1:4444,server,nowait'
    }

    It 'gives the PE enough memory for a 2.3GB ramdisk' {
        $script:args | Should -Contain '4096'
        $script:args | Should -Contain '-m'
    }

    It 'passes -cpu max so the 25H2 kernel does not triple-fault under TCG' {
        # run 44062469206: the default qemu64 CPU lacks instructions the
        # 25H2 kernel needs, so the guest triple-faults about a minute
        # after the WIM is read (local TCG repro); -cpu max lets the
        # kernel boot and the spinner appear.
        $script:args | Should -Contain '-cpu'
        $script:args | Should -Contain 'max'
    }

    It 'does not require a display' {
        $script:args | Should -Contain 'none'
        $script:args | Should -Contain '-display'
    }

    It 'boots from the CD-ROM' {
        $script:args | Should -Contain '-cdrom'
        $script:args | Should -Contain 'C:\x\MICPE.iso'
        $script:args[$script:args.Count - 1] | Should -Be 'd'
    }

    It 'never reboots or shuts down on its own' {
        $script:args | Should -Contain '-no-reboot'
        $script:args | Should -Contain '-no-shutdown'
    }

    It 'attaches extra data disks as qcow2' {
        $args2 = Get-QemuArgs -Iso 'C:\x\MICPE.iso' -ShareDir 'C:\x\share' `
            -DataDisks @('C:\x\d2.qcow2', 'C:\x\d3.qcow2')
        ($args2 -join ' ') | Should -Match 'C:\\x\\d2\.qcow2,format=qcow2'
        ($args2 -join ' ') | Should -Match 'C:\\x\\d3\.qcow2,format=qcow2'
    }

    It 'attaches the mirror drive as a second vvfat volume when MirrorDir is given (run 44428428849)' {
        # The serial channel is dead, so the local mirror file needs a
        # retrieval path that does not depend on the suspect share: a
        # second independent vvfat volume the probe-mirror companion
        # copies the local file to.
        $args2 = Get-QemuArgs -Iso 'C:\x\MICPE.iso' -ShareDir 'C:\x\share' -MirrorDir 'C:\x\mirror'
        $args2 | Should -Contain 'file=fat:rw:C:\x\mirror,format=raw,media=disk,if=ide'
    }

    It 'attaches the mirror drive after the share drive' {
        $args2 = Get-QemuArgs -Iso 'C:\x\MICPE.iso' -ShareDir 'C:\x\share' -MirrorDir 'C:\x\mirror'
        $joined = $args2 -join ' '
        $joined.IndexOf('file=fat:rw:C:\x\share,') | Should -BeLessThan $joined.IndexOf('file=fat:rw:C:\x\mirror,') -Because 'the mirror must letter after the share'
    }

    It 'does not attach a mirror drive when MirrorDir is empty' {
        ($script:joined) | Should -Not -Match 'file=fat:rw:C:\\x\\mirror'
        @($script:args | Where-Object { $_ -like 'file=fat:rw:*' }).Count | Should -Be 1 -Because 'only the share drive is a vvfat volume without a mirror'
    }

    It 'uses the supplied firmware when given' {
        $args3 = Get-QemuArgs -Iso 'C:\x\a.iso' -ShareDir 'C:\x\s' -FirmwarePath 'C:\x\OVMF.fd'
        $args3 | Should -Contain '-bios'
        $args3 | Should -Contain 'C:\x\OVMF.fd'
    }

    It 'boots split OVMF images from pflash drives when a vars path is given' {
        # -bios rejects the split 3,653,632-byte code file (run 43989280052:
        # "could not load PC BIOS"); QEMU's own firmware descriptor pairs
        # the code with a vars template, so boot from pflash instead.
        $args4 = Get-QemuArgs -Iso 'C:\x\a.iso' -ShareDir 'C:\x\s' `
            -FirmwarePath 'C:\Program Files\qemu\share\edk2-x86_64-code.fd' `
            -FirmwareVarsPath 'C:\x\work\edk2-x86_64-vars.fd'
        $args4 | Should -Not -Contain '-bios'
        $args4 | Should -Contain 'if=pflash,format=raw,unit=0,readonly=on,file=C:\Program Files\qemu\share\edk2-x86_64-code.fd'
        $args4 | Should -Contain 'if=pflash,format=raw,unit=1,file=C:\x\work\edk2-x86_64-vars.fd'
    }

    It 'puts the serial log next to the -D log so the verify upload can collect it' {
        $serialArgs = Get-QemuArgs -Iso 'C:\x\MICPE.iso' -ShareDir 'C:\x\share' -LogPath '/tmp/verify-out/qemu.log'
        $serial = @($serialArgs | Where-Object { $_ -like 'file:*micpe-serial.log*' })
        $serial.Count | Should -Be 1
        $serial[0] | Should -Match 'verify-out'
    }
}

Describe 'ConvertTo-NativeArgumentString' {
    It 'quotes arguments containing spaces and leaves the rest bare' {
        $line = ConvertTo-NativeArgumentString -Arguments @(
            '-m', '4096', '-bios', 'C:\Program Files\qemu\share\edk2-x86_64-code.fd', '-boot', 'd'
        )
        $line | Should -Be '-m 4096 -bios "C:\Program Files\qemu\share\edk2-x86_64-code.fd" -boot d'
    }

    It 'keeps the -bios firmware path as one quoted token (run 43989280052)' {
        # The runner's QEMU lives under C:\Program Files, so the -bios value
        # contains a space; Start-Process split it into two arguments and
        # QEMU died with "Could not open 'Files\qemu\share\...fd'".
        $args = Get-QemuArgs -Iso 'C:\x\a.iso' -ShareDir 'C:\x\s' `
            -FirmwarePath 'C:\Program Files\qemu\share\edk2-x86_64-code.fd'
        $line = ConvertTo-NativeArgumentString -Arguments $args
        $line | Should -Match '-bios "C:\\Program Files\\qemu\\share\\edk2-x86_64-code\.fd"'
        $line | Should -Not -Match '-bios C:\\Program Files'
    }
}

Describe 'ConvertTo-MonitorPath' {
    It 'turns Windows backslashes into forward slashes for the QEMU monitor' {
        ConvertTo-MonitorPath -Path 'D:\a\MIC-PE\verify-out\shots\shot-01.ppm' |
            Should -Be 'D:/a/MIC-PE/verify-out/shots/shot-01.ppm'
    }

    It 'leaves a path without backslashes alone' {
        ConvertTo-MonitorPath -Path 'D:/a/b.ppm' | Should -Be 'D:/a/b.ppm'
    }
}

Describe 'Save-QemuScreenshot wiring' {
    BeforeAll {
        $script:qemuVerify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../src/ci/Invoke-QemuVerify.ps1') -Raw
    }

    It 'sends screendump paths through the monitor-path conversion' {
        $script:qemuVerify | Should -Match 'ConvertTo-MonitorPath'
        $script:qemuVerify | Should -Match 'screendump'
    }

    It 'takes periodic screenshots while waiting for the probe' {
        $script:qemuVerify | Should -Match 'Save-QemuScreenshot'
        $script:qemuVerify | Should -Match 'AddMinutes\(10\)'
    }

    It 'does not leak monitor replies into the pipeline from Save-QemuScreenshot' {
        # Run 44046530462: the bare Invoke-MonitorCommand call returned the
        # '(qemu) ' reply string into the pipeline, Invoke-QemuVerify's
        # return value became an Object[], and Test-Stage.ps1 threw
        # "The property 'ProbeSeen' cannot be found on this object".
        # The reply must be discarded with $null =.
        Mock Invoke-MonitorCommand { return '(qemu) ' }
        $dir = New-Item -ItemType Directory -Path (Join-Path ([System.IO.Path]::GetTempPath()) "micpe-shots-$(Get-Random)") -Force
        $(Save-QemuScreenshot -Port '4444' -ScreenshotDir $dir.FullName -ShotIndex 1) |
            Should -BeNullOrEmpty
    }

    It 'has no bare Invoke-MonitorCommand statement that could leak a reply' {
        # Every Invoke-MonitorCommand call must assign its return value or
        # discard it with $null =; a bare call leaks the reply string into
        # the caller's output stream (run 44046530462).
        $bare = $script:qemuVerify -split "`n" | Where-Object { $_ -match '^\s*Invoke-MonitorCommand\b' }
        $bare | Should -BeNullOrEmpty
    }

    It 'collects PPM evidence: screendump writes P6 PPM whatever the suffix is' {
        $script:qemuVerify | Should -Match 'shot-\{0:d2\}\.ppm'
        $script:qemuVerify | Should -Not -Match 'shot-\{0:d2\}\.png'
    }

    It 'keeps the PPM file as the uploaded evidence instead of deleting it' {
        $script:qemuVerify | Should -Not -Match 'MICPE_KEEP_PPM'
    }
}

Describe 'Send-QemuBootKey' {
    It 'answers the boot prompt with Enter over the monitor' {
        Mock Invoke-MonitorCommand {}
        Send-QemuBootKey -Port '4444'
        Should -Invoke Invoke-MonitorCommand -Times 1 -Exactly -ParameterFilter {
            $Command -eq 'sendkey ret'
        }
    }

    It 'reads the monitor reply back instead of fire-and-forget' {
        Mock Invoke-MonitorCommand { return '(qemu) ' }
        Send-QemuBootKey -Port '4444'
        Should -Invoke Invoke-MonitorCommand -Times 1 -Exactly -ParameterFilter {
            $ReadResponse -eq $true
        }
    }

    It 'never fails the run when the monitor is unreachable' {
        Mock Invoke-MonitorCommand { throw 'no monitor' }
        { Send-QemuBootKey -Port '4444' } | Should -Not -Throw
    }

    It 'never fails the run when the monitor rejects the key' {
        Mock Invoke-MonitorCommand { return 'Error: invalid key' }
        { Send-QemuBootKey -Port '4444' } | Should -Not -Throw
    }
}

Describe 'Save-QemuBlockInfo' {
    It 'asks the monitor for the attached block devices' {
        Mock Invoke-MonitorCommand {}
        Save-QemuBlockInfo -Port '4444'
        Should -Invoke Invoke-MonitorCommand -Times 1 -Exactly -ParameterFilter {
            $Command -eq 'info block'
        }
    }

    It 'reads the monitor reply back instead of fire-and-forget' {
        Mock Invoke-MonitorCommand { return '(qemu) ' }
        Save-QemuBlockInfo -Port '4444'
        Should -Invoke Invoke-MonitorCommand -Times 1 -Exactly -ParameterFilter {
            $ReadResponse -eq $true
        }
    }

    It 'never fails the run when the monitor is unreachable' {
        Mock Invoke-MonitorCommand { throw 'no monitor' }
        { Save-QemuBlockInfo -Port '4444' } | Should -Not -Throw
    }

    It 'never fails the run when the monitor rejects the query' {
        Mock Invoke-MonitorCommand { return 'Error: unknown command' }
        { Save-QemuBlockInfo -Port '4444' } | Should -Not -Throw
    }
}

Describe 'Invoke-QemuVerify block info (run 47)' {
    BeforeAll {
        $script:qemuVerify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../src/ci/Invoke-QemuVerify.ps1') -Raw
    }

    It 'queries the attached block devices once, right after QEMU starts' {
        # Run 46: the guest enumerates only C/D/X although the harness
        # attaches a second vvfat volume. The probe reports truthfully,
        # so the gap is between QEMU and the guest — log what QEMU
        # actually attached before the guest has any chance to enumerate.
        $script:qemuVerify | Should -Match 'Save-QemuBlockInfo'
        $script:qemuVerify | Should -Match "'info block'"
        $start = $script:qemuVerify.IndexOf('Start-Process -FilePath $QemuPath')
        $call = $script:qemuVerify.IndexOf('Save-QemuBlockInfo -Port $MonitorPort')
        $start | Should -BeGreaterThan -1 -Because 'QEMU must be started before its block devices can be queried'
        $call | Should -BeGreaterThan $start -Because 'the query runs after QEMU starts'
        $deadline = $script:qemuVerify.IndexOf('$deadline = (Get-Date).AddMinutes($TimeoutMin)')
        $call | Should -BeLessThan $deadline -Because 'the query runs before the verify loop starts'
    }
}

Describe 'Find-OvmfCode' {
    BeforeAll {
        $script:fakeQemuDir = Join-Path ([System.IO.Path]::GetTempPath()) "qemu-fake-$(Get-Random)"
        New-Item -ItemType Directory -Path $script:fakeQemuDir -Force | Out-Null
        $script:fakeQemu = Join-Path $script:fakeQemuDir 'qemu-system-x86_64.exe'
        New-Item -ItemType File -Path $script:fakeQemu -Force | Out-Null
    }

    It 'returns null when no OVMF file is anywhere near the QEMU install' {
        Find-OvmfCode -QemuPath $script:fakeQemu | Should -BeNullOrEmpty
    }

    It 'finds OVMF_CODE.fd under the share directory' {
        $shareDir = Join-Path $script:fakeQemuDir 'share'
        New-Item -ItemType Directory -Path $shareDir -Force | Out-Null
        $ovmf = Join-Path $shareDir 'OVMF_CODE.fd'
        New-Item -ItemType File -Path $ovmf -Force | Out-Null
        Find-OvmfCode -QemuPath $script:fakeQemu | Should -Be $ovmf
    }

    It 'finds edk2-x86_64-code.fd under the share directory' {
        # QEMU renamed its bundled UEFI firmware from OVMF_CODE.fd to
        # edk2-x86_64-code.fd in 9.0; the runner's QEMU 11.1.0 ships only
        # the new name (verified against the official 11.1.0 installer,
        # SHA-512 matched). A fresh fake install is used here because the
        # shared one above already has an OVMF_CODE.fd in it.
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "qemu-edk2-$(Get-Random)"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $exe = Join-Path $dir 'qemu-system-x86_64.exe'
        New-Item -ItemType File -Path $exe -Force | Out-Null
        $shareDir = Join-Path $dir 'share'
        New-Item -ItemType Directory -Path $shareDir -Force | Out-Null
        $edk2 = Join-Path $shareDir 'edk2-x86_64-code.fd'
        New-Item -ItemType File -Path $edk2 -Force | Out-Null
        Find-OvmfCode -QemuPath $exe | Should -Be $edk2
    }

    It 'prefers OVMF_CODE.fd when both names are present' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "qemu-both-$(Get-Random)"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $exe = Join-Path $dir 'qemu-system-x86_64.exe'
        New-Item -ItemType File -Path $exe -Force | Out-Null
        $shareDir = Join-Path $dir 'share'
        New-Item -ItemType Directory -Path $shareDir -Force | Out-Null
        $ovmf = Join-Path $shareDir 'OVMF_CODE.fd'
        New-Item -ItemType File -Path $ovmf -Force | Out-Null
        $edk2 = Join-Path $shareDir 'edk2-x86_64-code.fd'
        New-Item -ItemType File -Path $edk2 -Force | Out-Null
        Find-OvmfCode -QemuPath $exe | Should -Be $ovmf
    }

    It 'does not mistake the secure-code variant for bootable firmware' {
        # edk2-x86_64-secure-code.fd only runs on q35 with SMM; the
        # verifier uses the default i440fx machine, so it must not count.
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "qemu-secure-$(Get-Random)"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $exe = Join-Path $dir 'qemu-system-x86_64.exe'
        New-Item -ItemType File -Path $exe -Force | Out-Null
        $shareDir = Join-Path $dir 'share'
        New-Item -ItemType Directory -Path $shareDir -Force | Out-Null
        $secure = Join-Path $shareDir 'edk2-x86_64-secure-code.fd'
        New-Item -ItemType File -Path $secure -Force | Out-Null
        Find-OvmfCode -QemuPath $exe | Should -BeNullOrEmpty
    }

    It 'finds edk2-x86_64-code.fd through the recursive fallback' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "qemu-deep-$(Get-Random)"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $exe = Join-Path $dir 'qemu-system-x86_64.exe'
        New-Item -ItemType File -Path $exe -Force | Out-Null
        $deepDir = Join-Path (Join-Path $dir 'share') 'firmware'
        New-Item -ItemType Directory -Path $deepDir -Force | Out-Null
        $edk2 = Join-Path $deepDir 'edk2-x86_64-code.fd'
        New-Item -ItemType File -Path $edk2 -Force | Out-Null
        Find-OvmfCode -QemuPath $exe | Should -Be $edk2
    }
}

Describe 'Find-OvmfVars' {
    It 'finds the i386 vars template next to the x86_64 code file' {
        # QEMU's firmware descriptor 60-edk2-x86_64.json pairs
        # edk2-x86_64-code.fd with edk2-i386-vars.fd as its NVRAM template.
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "qemu-vars-$(Get-Random)"
        $shareDir = Join-Path $dir 'share'
        New-Item -ItemType Directory -Path $shareDir -Force | Out-Null
        $code = Join-Path $shareDir 'edk2-x86_64-code.fd'
        New-Item -ItemType File -Path $code -Force | Out-Null
        $vars = Join-Path $shareDir 'edk2-i386-vars.fd'
        New-Item -ItemType File -Path $vars -Force | Out-Null
        Find-OvmfVars -CodePath $code | Should -Be $vars
    }

    It 'returns null when no vars template sits next to the code file' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "qemu-novars-$(Get-Random)"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $code = Join-Path $dir 'edk2-x86_64-code.fd'
        New-Item -ItemType File -Path $code -Force | Out-Null
        Find-OvmfVars -CodePath $code | Should -BeNullOrEmpty
    }
}

Describe 'Find-CleanOvmfVars' {
    BeforeAll {
        # The clean verifier launches QEMU on load, so dot-source it with
        # -ParseOnly (same pattern as Invoke-QemuVerify.ps1). The
        # mandatory paths must exist: the top-level Assert-PathExists
        # runs even under -ParseOnly, so hand it real temp files.
        $script:cleanDir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-ovmf-$(Get-Random)"
        $script:cleanShare = Join-Path $script:cleanDir 'share'
        New-Item -ItemType Directory -Path $script:cleanShare -Force | Out-Null
        $script:cleanIso = Join-Path $script:cleanDir 'test.iso'
        New-Item -ItemType File -Path $script:cleanIso -Force | Out-Null
        $script:cleanWork = Join-Path $script:cleanDir 'work'
        New-Item -ItemType Directory -Path $script:cleanWork -Force | Out-Null
        $script:cleanCode = Join-Path $script:cleanShare 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:cleanCode, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:cleanIso -OvmfPath $script:cleanCode -WorkDir $script:cleanWork
    }

    AfterAll {
        Remove-Item -LiteralPath $script:cleanDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'prefers the i386 vars template next to the x86_64 code file, even when the 64 MB aarch64 template sorts first' {
        # Run 45416116043: the old first-*vars*.fd-by-name pick took
        # edk2-aarch64-vars.fd (64 MB); code + vars then exceeded QEMU's
        # 8 MiB firmware cap and QEMU refused to start with "combined
        # size of system firmware exceeds 8388608 bytes". QEMU's firmware
        # descriptor 60-edk2-x86_64.json pairs edk2-x86_64-code.fd with
        # edk2-i386-vars.fd (540,672 bytes; combined 4 MiB exactly).
        # The files are sparse (SetLength): they report their real size
        # but take no disk -- /tmp is a 512 MB tmpfs and a real 64 MB
        # vars file per run fills it.
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-ovmf-aarch64-$(Get-Random)"
        try {
            $shareDir = Join-Path $dir 'share'
            New-Item -ItemType Directory -Path $shareDir -Force | Out-Null
            $code = Join-Path $shareDir 'edk2-x86_64-code.fd'
            $fs = [System.IO.File]::Create($code); $fs.SetLength(3653632); $fs.Close()
            $vars = Join-Path $shareDir 'edk2-i386-vars.fd'
            $fs = [System.IO.File]::Create($vars); $fs.SetLength(540672); $fs.Close()
            $aarch64 = Join-Path $shareDir 'edk2-aarch64-vars.fd'
            $fs = [System.IO.File]::Create($aarch64); $fs.SetLength(67108864); $fs.Close()
            Find-CleanOvmfVars -CodePath $code | Should -Be $vars
        }
        finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'falls back to OVMF_VARS.fd when the i386 template is absent' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-ovmf-fallback-$(Get-Random)"
        try {
            $shareDir = Join-Path $dir 'share'
            New-Item -ItemType Directory -Path $shareDir -Force | Out-Null
            $code = Join-Path $shareDir 'edk2-x86_64-code.fd'
            $fs = [System.IO.File]::Create($code); $fs.SetLength(3653632); $fs.Close()
            $vars = Join-Path $shareDir 'OVMF_VARS.fd'
            $fs = [System.IO.File]::Create($vars); $fs.SetLength(540672); $fs.Close()
            Find-CleanOvmfVars -CodePath $code | Should -Be $vars
        }
        finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'refuses a code + vars pair over the 8 MiB firmware cap instead of letting QEMU die on it' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-ovmf-oversize-$(Get-Random)"
        try {
            $shareDir = Join-Path $dir 'share'
            New-Item -ItemType Directory -Path $shareDir -Force | Out-Null
            $code = Join-Path $shareDir 'edk2-x86_64-code.fd'
            $fs = [System.IO.File]::Create($code); $fs.SetLength(3653632); $fs.Close()
            $vars = Join-Path $shareDir 'edk2-aarch64-vars.fd'
            $fs = [System.IO.File]::Create($vars); $fs.SetLength(67108864); $fs.Close()
            { Find-CleanOvmfVars -CodePath $code } | Should -Throw '*exceed the 8 MiB*'
        }
        finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'throws when no vars template sits next to the code file' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-ovmf-novars-$(Get-Random)"
        try {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $code = Join-Path $dir 'edk2-x86_64-code.fd'
            $fs = [System.IO.File]::Create($code); $fs.SetLength(3653632); $fs.Close()
            { Find-CleanOvmfVars -CodePath $code } | Should -Throw '*no OVMF vars template*'
        }
        finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Format-MonitorReply' {
    It 'strips ANSI colour and cursor escapes from the monitor reply' {
        $reply = "$([char]27)[31;1mQEMU 11.1.0 monitor$([char]27)[0m (qemu) "
        Format-MonitorReply -Reply $reply | Should -Be 'QEMU 11.1.0 monitor (qemu)'
    }

    It 'collapses newlines and repeated whitespace' {
        Format-MonitorReply -Reply "sendkey ret`n`n  (qemu)   (qemu)" |
            Should -Be 'sendkey ret (qemu) (qemu)'
    }

    It 'truncates a long reply instead of flooding the build log' {
        $long = 'x' * 250
        $out = Format-MonitorReply -Reply $long
        $out.Length | Should -Be 203
        $out | Should -Match '\.\.\.$'
    }

    It 'returns an empty string for an empty reply' {
        Format-MonitorReply -Reply '' | Should -Be ''
        Format-MonitorReply -Reply $null | Should -Be ''
    }

    It 'keeps the error words Send-QemuBootKey looks for' {
        Format-MonitorReply -Reply "Error: unknown command`n(qemu) " |
            Should -Match 'Error: unknown command'
    }
}

Describe 'Invoke-QemuVerify firmware selection' {
    BeforeAll {
        $script:qemuVerify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../src/ci/Invoke-QemuVerify.ps1') -Raw
    }

    It 'prefers UEFI boot when OVMF is installed' {
        $script:qemuVerify | Should -Match 'Find-OvmfCode'
        $script:qemuVerify | Should -Match "Firmware = 'auto'"
    }

    It 'fails fast when UEFI is forced but OVMF is missing' {
        $script:qemuVerify | Should -Match 'Firmware=uefi but no OVMF_CODE.fd was found'
    }

    It 'can still force SeaBIOS with the sendkey fallback' {
        $script:qemuVerify | Should -Match "'bios'"
        $script:qemuVerify | Should -Match 'SeaBIOS \(forced\)'
    }

    It 'boots UEFI from pflash with a per-run copy of the vars template' {
        # -bios cannot load the split code image (run 43989280052), so the
        # verifier must resolve the vars template and copy it per run.
        $script:qemuVerify | Should -Match 'Find-OvmfVars'
        $script:qemuVerify | Should -Match 'edk2-x86_64-vars\.fd'
        $script:qemuVerify | Should -Match 'if=pflash,format=raw,unit=0,readonly=on'
        $script:qemuVerify | Should -Match 'if=pflash,format=raw,unit=1'
    }

    It 'fails fast when UEFI is forced but the vars template is missing' {
        $script:qemuVerify | Should -Match 'no OVMF vars template'
    }
}

Describe 'Invoke-QemuVerify mirror drive (run 44428428849)' {
    BeforeAll {
        $script:qemuVerify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../src/ci/Invoke-QemuVerify.ps1') -Raw
    }

    It 'creates the mirror dir and drops the sentinel before QEMU starts' {
        # The probe finds the mirror drive by this file, not by letter.
        $script:qemuVerify | Should -Match 'Join-Path \$MirrorDir ''micpe-mirror\.txt'''
    }

    It 'passes the mirror dir through to Get-QemuArgs' {
        $script:qemuVerify | Should -Match '-MirrorDir \$MirrorDir'
    }
}

Describe 'Invoke-QemuVerify boot key' {
    BeforeAll {
        $script:qemuVerify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../src/ci/Invoke-QemuVerify.ps1') -Raw
    }

    It 'sends the boot key every 3 seconds, at most 4 times' {
        # User decision 2026-11-17: the "Press any key" prompt times out
        # after about 10 seconds, so the old every-30-seconds-forever
        # rhythm is replaced by a short burst: 3s apart, 4 presses.
        $script:qemuVerify | Should -Match 'Send-QemuBootKey'
        $script:qemuVerify | Should -Match 'BootKeyDelaySec'
        $script:qemuVerify | Should -Match 'BootKeyIntervalSec = 3'
        $script:qemuVerify | Should -Match 'BootKeyMaxSends = 4'
        $script:qemuVerify | Should -Match 'bootKeysSent -lt \$BootKeyMaxSends'
        $script:qemuVerify | Should -Match 'bootKeysSent'
    }

    It 'brings a screenshot forward after the first keypress for early evidence' {
        $script:qemuVerify | Should -Match 'earlyShotAt'
    }

    It 'returns PPM screenshots, not PNG' {
        $script:qemuVerify | Should -Match "\-Filter '\*\.ppm'"
        $script:qemuVerify | Should -Not -Match "\-Filter '\*\.png'"
    }
}

Describe 'Measure-PpmNonBlackRatio' {
    BeforeAll {
        function New-TestPpm {
            param([int] $Width, [int] $Height, [byte] $R, [byte] $G, [byte] $B, [string] $Path)
            $header = [System.Text.Encoding]::ASCII.GetBytes("P6`n$Width $Height`n255`n")
            $pixels = [byte[]]::new($Width * $Height * 3)
            for ($i = 0; $i -lt $pixels.Length; $i += 3) {
                $pixels[$i] = $R
                $pixels[$i + 1] = $G
                $pixels[$i + 2] = $B
            }
            $all = [byte[]]::new($header.Length + $pixels.Length)
            [System.Array]::Copy($header, 0, $all, 0, $header.Length)
            [System.Array]::Copy($pixels, 0, $all, $header.Length, $pixels.Length)
            [System.IO.File]::WriteAllBytes($Path, $all)
        }
    }

    It 'reads the dimensions from the header' {
        $path = Join-Path $script:TempRoot "ppm-$(Get-Random).ppm"
        New-TestPpm -Width 32 -Height 16 -R 0 -G 0 -B 0 -Path $path
        $image = Read-Ppm -PpmPath $path
        $image.Width | Should -Be 32
        $image.Height | Should -Be 16
    }

    It 'returns 0 for an all-black image' {
        $path = Join-Path $script:TempRoot "black-$(Get-Random).ppm"
        New-TestPpm -Width 64 -Height 64 -R 0 -G 0 -B 0 -Path $path
        Measure-PpmNonBlackRatio -PpmPath $path | Should -Be 0
    }

    It 'returns 1 for an all-white image' {
        $path = Join-Path $script:TempRoot "white-$(Get-Random).ppm"
        New-TestPpm -Width 64 -Height 64 -R 255 -G 255 -B 255 -Path $path
        Measure-PpmNonBlackRatio -PpmPath $path | Should -Be 1
    }

    It 'counts a single lit pixel out of the sample set' {
        $path = Join-Path $script:TempRoot "one-$(Get-Random).ppm"
        New-TestPpm -Width 8 -Height 8 -R 0 -G 0 -B 0 -Path $path
        $bytes = [System.IO.File]::ReadAllBytes($path)
        $headerLen = $bytes.Length - (8 * 8 * 3)
        $bytes[$headerLen] = 255
        [System.IO.File]::WriteAllBytes($path, $bytes)
        (Measure-PpmNonBlackRatio -PpmPath $path -Step 1) | Should -Be (1 / 64)
    }

    It 'rejects a non-PPM file' {
        $path = Join-Path $script:TempRoot "bogus-$(Get-Random).ppm"
        Set-Content -LiteralPath $path -Value 'not a ppm'
        { Read-Ppm -PpmPath $path } | Should -Throw
    }
}

Describe 'Invoke-QemuVerify preconditions' {
    It 'throws when the ISO is missing' {
        { Invoke-QemuVerify -Iso (Join-Path $script:TempRoot 'micpe-absent.iso') -ShareDir $script:TempRoot } |
            Should -Throw '*not found*'
    }
}

Describe 'Test-ProbeComplete' {
    It 'is false for probe text without the done marker' {
        Test-ProbeComplete -Content "boot=1`r`nexplorer=1`r`n" | Should -BeFalse
    }

    It 'is false when boot=1 is present but the probe is still running' {
        # The old loop broke on boot=1 and returned a partial probe: boot=1
        # is the FIRST line probe.cmd writes, minutes before the rest.
        Test-ProbeComplete -Content "boot=1`r`nshare=1`r`nexplorer=1`r`n" | Should -BeFalse
    }

    It 'is true only when probe_done=1 is the last line' {
        Test-ProbeComplete -Content "boot=1`r`nprobe_done=1`r`n" | Should -BeTrue
    }

    It 'is false for empty content and for probe_done=0' {
        Test-ProbeComplete -Content '' | Should -BeFalse
        Test-ProbeComplete -Content "probe_done=0`r`n" | Should -BeFalse
    }

    It 'is true when probe_failed=1 is present (the watchdog ended a stalled probe)' {
        # Run 44285721257: probe_failed ends the wait early, the same way
        # probe_done does. The verdict is still a failure, see
        # Assert-ProbeResult; this only shortens the wait.
        Test-ProbeComplete -Content "boot=1`r`nprobe_failed=1`r`n" | Should -BeTrue
    }

    It 'is false for probe_failed=0' {
        Test-ProbeComplete -Content "boot=1`r`nprobe_failed=0`r`n" | Should -BeFalse
    }
}

Describe 'Test-ScreenshotFrozen' {
    It 'is false when there is no probe file yet (still booting)' {
        Test-ScreenshotFrozen -PreviousHash 'aaa' -CurrentHash 'aaa' -PreviousProbeLength 0 -CurrentProbeLength 0 -ProbeExists $false -ProbeContent '' | Should -BeFalse
    }

    It 'is false on the first screenshot (no previous hash)' {
        Test-ScreenshotFrozen -PreviousHash '' -CurrentHash 'aaa' -PreviousProbeLength -1 -CurrentProbeLength 100 -ProbeExists $true -ProbeContent "boot=1`r`n" | Should -BeFalse
    }

    It 'is false when the screenshots differ' {
        Test-ScreenshotFrozen -PreviousHash 'aaa' -CurrentHash 'bbb' -PreviousProbeLength 100 -CurrentProbeLength 100 -ProbeExists $true -ProbeContent "boot=1`r`nexplorer=1`r`n" | Should -BeFalse
    }

    It 'is false when the probe grew between screenshots' {
        Test-ScreenshotFrozen -PreviousHash 'aaa' -CurrentHash 'aaa' -PreviousProbeLength 100 -CurrentProbeLength 150 -ProbeExists $true -ProbeContent "boot=1`r`nexplorer=1`r`n" | Should -BeFalse
    }

    It 'is true when the screen is frozen and the probe is silent' {
        # Run 44386689307: the guest froze with the screen and the probe
        # both silent, and the harness still waited out the full 45
        # minutes. Two identical shots plus an ungrown probe is a
        # frozen guest, not a slow one.
        Test-ScreenshotFrozen -PreviousHash 'aaa' -CurrentHash 'aaa' -PreviousProbeLength 100 -CurrentProbeLength 100 -ProbeExists $true -ProbeContent "boot=1`r`nexplorer=1`r`n" | Should -BeTrue
    }

    It 'is false during the installer deploy (a long quiet deploy is legitimate)' {
        Test-ScreenshotFrozen -PreviousHash 'aaa' -CurrentHash 'aaa' -PreviousProbeLength 100 -CurrentProbeLength 100 -ProbeExists $true -ProbeContent "boot=1`r`nmark_installer_deploy=20:31:02.39`r`n" | Should -BeFalse
    }

    It 'is false when the probe already completed' {
        Test-ScreenshotFrozen -PreviousHash 'aaa' -CurrentHash 'aaa' -PreviousProbeLength 100 -CurrentProbeLength 100 -ProbeExists $true -ProbeContent "boot=1`r`nprobe_done=1`r`n" | Should -BeFalse
    }

    It 'is false when the watchdog heartbeat grew between screenshots (run 48)' {
        # Run 47: identical screenshots and a share probe that had
        # not grown since the last shot — but the guest was alive and
        # the watchdog was still ticking (quiet=0 the whole run). A
        # growing heartbeat vetoes the frozen verdict.
        Test-ScreenshotFrozen -PreviousHash 'aaa' -CurrentHash 'aaa' -PreviousProbeLength 100 -CurrentProbeLength 100 -ProbeExists $true -ProbeContent "boot=1`r`nexplorer=1`r`n" -PreviousHeartbeatLength 100 -CurrentHeartbeatLength 150 -HeartbeatExists $true | Should -BeFalse
    }

    It 'is true when the screen is frozen, the probe is silent, and the heartbeat is silent too (run 48)' {
        # Run 46, the true freeze: the guest wedged so hard the
        # watchdog died with it, so the heartbeat stops growing as
        # well. All three signals still together means frozen.
        Test-ScreenshotFrozen -PreviousHash 'aaa' -CurrentHash 'aaa' -PreviousProbeLength 100 -CurrentProbeLength 100 -ProbeExists $true -ProbeContent "boot=1`r`nexplorer=1`r`n" -PreviousHeartbeatLength 100 -CurrentHeartbeatLength 100 -HeartbeatExists $true | Should -BeTrue
    }

    It 'falls back to the old behaviour when no heartbeat file exists yet (run 48)' {
        # The watchdog starts mid-run, so early screenshots have no
        # heartbeat file at all — the frozen verdict then rests on
        # the screenshots and the probe alone, as before.
        Test-ScreenshotFrozen -PreviousHash 'aaa' -CurrentHash 'aaa' -PreviousProbeLength 100 -CurrentProbeLength 100 -ProbeExists $true -ProbeContent "boot=1`r`nexplorer=1`r`n" -HeartbeatExists $false | Should -BeTrue
    }
}

Describe 'dot-sourcing the helper' {
    It 'binds the helper param block in the caller scope, resetting same-named variables' {
        # This is the trap that killed runs 43884981629 and 43891758991:
        # Test-Stage.ps1 dot-sources this file for its functions, and the
        # param block silently reset its $Iso to ''. Callers must save and
        # restore any same-named variable around the dot-source.
        $Iso = 'C:\sentinel\MICPE.iso'
        . "$PSScriptRoot/../src/ci/Invoke-QemuVerify.ps1" -ParseOnly
        $Iso | Should -Be ''
    }
}

Describe 'Invoke-QemuVerify sc start second-marker wait (run 54)' {
    BeforeAll {
        $script:qemuVerify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../src/ci/Invoke-QemuVerify.ps1') -Raw
    }

    It 'Test-ScStartComplete is true only when scstart_done=1 is present' {
        Test-ScStartComplete -Content "probe_done=1`r`nscstart_done=1`r`n" | Should -BeTrue
        Test-ScStartComplete -Content "probe_done=1`r`n" | Should -BeFalse
        Test-ScStartComplete -Content '' | Should -BeFalse
        Test-ScStartComplete -Content $null | Should -BeFalse
    }

    It 'Test-ProbeWaitDone never ends the wait before probe_done is seen' {
        Test-ProbeWaitDone -ShareContent 'probe_done=1' -LocalContent '' -ProbeDoneAt $null | Should -BeFalse
    }

    It 'Test-ProbeWaitDone ends the wait when probe_failed is present' {
        # The watchdog says the probe died — never wait for an
        # experiment that cannot run.
        Test-ProbeWaitDone -ShareContent 'probe_failed=1' -LocalContent '' -ProbeDoneAt (Get-Date) | Should -BeTrue
    }

    It 'Test-ProbeWaitDone ends the wait when scstart_done is seen in either file' {
        Test-ProbeWaitDone -ShareContent 'probe_done=1' -LocalContent "scstart_done=1`r`n" -ProbeDoneAt (Get-Date) | Should -BeTrue
        Test-ProbeWaitDone -ShareContent "probe_done=1`r`nscstart_done=1" -LocalContent '' -ProbeDoneAt (Get-Date) | Should -BeTrue
    }

    It 'Test-ProbeWaitDone keeps waiting while the experiment is still running' {
        Test-ProbeWaitDone -ShareContent 'probe_done=1' -LocalContent '' -ProbeDoneAt (Get-Date) | Should -BeFalse
    }

    It 'Test-ProbeWaitDone ends the wait when the bounded wait after probe_done elapses' {
        Test-ProbeWaitDone -ShareContent 'probe_done=1' -LocalContent '' -ProbeDoneAt (Get-Date).AddSeconds(-200) | Should -BeTrue
    }

    It 'the wait loop records probe_done time and consults Test-ProbeWaitDone before breaking' {
        $script:qemuVerify | Should -Match '\$probeDoneAt = \$null'
        $script:qemuVerify | Should -Match 'Test-ProbeWaitDone -ShareContent \$probe -LocalContent \$probeLocal -ProbeDoneAt \$probeDoneAt'
    }
}

Describe 'Test-CleanScreenshot' {
    BeforeAll {
        # Same -ParseOnly dot-source pattern as Find-CleanOvmfVars: the
        # verifier launches QEMU on load, so hand it real temp files for
        # the mandatory paths (Assert-PathExists runs even under -ParseOnly).
        $script:shotDir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-shots-$(Get-Random)"
        $script:shotShare = Join-Path $script:shotDir 'share'
        New-Item -ItemType Directory -Path $script:shotShare -Force | Out-Null
        $script:shotIso = Join-Path $script:shotDir 'test.iso'
        New-Item -ItemType File -Path $script:shotIso -Force | Out-Null
        $script:shotWork = Join-Path $script:shotDir 'work'
        New-Item -ItemType Directory -Path $script:shotWork -Force | Out-Null
        $script:shotCode = Join-Path $script:shotShare 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:shotCode, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:shotIso -OvmfPath $script:shotCode -WorkDir $script:shotWork
        $script:fixtures = Join-Path $PSScriptRoot 'fixtures'

        # Helper lives in BeforeAll: Pester runs Describe blocks in their
        # own scope, so a function defined in the Describe body is not
        # visible inside It.
        function New-SolidPpm {
            param([int] $Width, [int] $Height, [byte] $R, [byte] $G, [byte] $B)
            $header = [System.Text.Encoding]::ASCII.GetBytes("P6`n$Width $Height`n255`n")
            $raster = [byte[]]::new($Width * $Height * 3)
            for ($i = 0; $i -lt $raster.Length; $i += 3) {
                $raster[$i] = $R; $raster[$i + 1] = $G; $raster[$i + 2] = $B
            }
            $ppm = [byte[]]::new($header.Length + $raster.Length)
            [System.Buffer]::BlockCopy($header, 0, $ppm, 0, $header.Length)
            [System.Buffer]::BlockCopy($raster, 0, $ppm, $header.Length, $raster.Length)
            return $ppm
        }
    }

    AfterAll {
        Remove-Item -LiteralPath $script:shotDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'classifies the real round-10 shot-01 (TianoCore boot screen) as Boot' {
        # Fixture is a 64x40 crop of the real r84 shot-01.png, taken from
        # the top-left corner: pure black, the TianoCore screen. Round 10
        # shot-01..03 were all this screen (the system never got past the
        # firmware boot screen before dying on Recovery).
        $ppm = Join-Path $script:fixtures 'r84-shot-01-boot.ppm'
        $c = Test-CleanScreenshot -Path $ppm
        $c.Classification | Should -Be 'Boot'
        $c.BlackFraction | Should -BeGreaterThan 0.9
        $c.BlueFraction | Should -Be 0
    }

    It 'classifies the real round-10 shot-04 (Windows Recovery screen) as Recovery' {
        # Fixture is a 64x40 crop of the real r84 shot-04.png, taken from
        # the top-left corner: pure Windows Recovery blue (32,103,178).
        # Round 10 shot-04..07 were all this screen (cdrom.sys 0xc0000428);
        # the old count-only gate passed 7 of 7 on exactly this input.
        $ppm = Join-Path $script:fixtures 'r84-shot-04-recovery.ppm'
        $c = Test-CleanScreenshot -Path $ppm
        $c.Classification | Should -Be 'Recovery'
        $c.BlueFraction | Should -BeGreaterThan 0.9
        $c.BlackFraction | Should -Be 0
    }

    It 'classifies a varied desktop-like frame as Other, not Recovery' {
        $ppm = Join-Path $script:fixtures 'synthetic-desktop.ppm'
        $c = Test-CleanScreenshot -Path $ppm
        $c.Classification | Should -Be 'Other'
    }

    It 'classifies a solid BSOD blue (0,120,215) frame as BlueScreen, not Recovery' {
        # The classic bugcheck blue must trip the same gate as the
        # Recovery blue, but must not be reported as Recovery: round 14
        # died on a BSOD (IO1 INITIALIZATION FAILED) and the old code
        # blamed 0xc0000428 for it.
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-shots-bsod-$(Get-Random)"
        try {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $ppm = Join-Path $dir 'bsod.ppm'
            [System.IO.File]::WriteAllBytes($ppm, (New-SolidPpm -Width 64 -Height 40 -R 0 -G 120 -B 215))
            $c = Test-CleanScreenshot -Path $ppm
            $c.Classification | Should -Be 'BlueScreen'
            $c.BlueMeanR | Should -Be 0
        }
        finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'classifies a solid Recovery blue (32,103,178) frame as Recovery' {
        # The Recovery blue has red 32, so the mean-red rule must keep it
        # on the Recovery side of the 16 midpoint.
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-shots-rec-$(Get-Random)"
        try {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $ppm = Join-Path $dir 'rec.ppm'
            [System.IO.File]::WriteAllBytes($ppm, (New-SolidPpm -Width 64 -Height 40 -R 32 -G 103 -B 178))
            $c = Test-CleanScreenshot -Path $ppm
            $c.Classification | Should -Be 'Recovery'
            $c.BlueMeanR | Should -Be 32
        }
        finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'classifies the real round-14 shot-02 (BSOD, IO1 INITIALIZATION FAILED) as BlueScreen' {
        # Fixture is a 64x40 crop of the real r90 shot-02.ppm, taken from
        # the top-left corner: pure BSOD blue as rendered in QEMU
        # (0,61,146), mean red ~1. Round 14 shot-02..07 were all this
        # screen; the old code called it Recovery and blamed 0xc0000428.
        $ppm = Join-Path $script:fixtures 'r90-shot-02-bsod.ppm'
        $c = Test-CleanScreenshot -Path $ppm
        $c.Classification | Should -Be 'BlueScreen'
        $c.BlueFraction | Should -BeGreaterThan 0.9
        $c.BlueMeanR | Should -BeLessThan 16
    }

    It 'does not mistake a dark LogonUI-like background for Recovery' {
        # LogonUI sits on a dark blue gradient (roughly (30,40,80)): blue
        # is present but dark and desaturated, so it must not trip the
        # bright-blue Recovery rule, or every healthy boot would fail.
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-shots-logon-$(Get-Random)"
        try {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $ppm = Join-Path $dir 'logon.ppm'
            [System.IO.File]::WriteAllBytes($ppm, (New-SolidPpm -Width 64 -Height 40 -R 30 -G 40 -B 80))
            $c = Test-CleanScreenshot -Path $ppm
            $c.Classification | Should -Be 'Other'
        }
        finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'throws on a non-PPM file instead of silently classifying it' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-shots-bad-$(Get-Random)"
        try {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $ppm = Join-Path $dir 'bad.ppm'
            [System.IO.File]::WriteAllText($ppm, 'this is not a PPM file')
            { Test-CleanScreenshot -Path $ppm } | Should -Throw '*not a P6 PPM*'
        }
        finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'throws on a truncated PPM raster instead of reading past the buffer' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-shots-trunc-$(Get-Random)"
        try {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $ppm = Join-Path $dir 'trunc.ppm'
            $header = [System.Text.Encoding]::ASCII.GetBytes("P6`n64 40`n255`n")
            [System.IO.File]::WriteAllBytes($ppm, $header)
            { Test-CleanScreenshot -Path $ppm } | Should -Throw '*truncated PPM*'
        }
        finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'the verifier fails the run when any screenshot is a blue failure screen, and names its kind' {
        $script:cleanVerify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\\src\\ci\\Invoke-CleanQemuVerify.ps1') -Raw
        $script:cleanVerify | Should -Match 'Test-CleanScreenshot -Path'
        $script:cleanVerify | Should -Match "QEMU screen check failed"
        $script:cleanVerify | Should -Match 'bugcheck blue screen'
        $script:cleanVerify | Should -Match 'Windows Recovery screen'
        $script:cleanVerify | Should -Not -Match 'e\.g\. 0xc0000428'
        $script:cleanVerify | Should -Match 'every screenshot is a black screen'
    }
}

Describe 'Round 21 crash-dump capture helpers' {
    BeforeAll {
        # Same dot-source pattern as Find-CleanOvmfVars: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:capDir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-cap-$(Get-Random)"
        $script:capShare = Join-Path $script:capDir 'share'
        New-Item -ItemType Directory -Path $script:capShare -Force | Out-Null
        $script:capIso = Join-Path $script:capDir 'test.iso'
        New-Item -ItemType File -Path $script:capIso -Force | Out-Null
        $script:capWork = Join-Path $script:capDir 'work'
        New-Item -ItemType Directory -Path $script:capWork -Force | Out-Null
        $script:capCode = Join-Path $script:capShare 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:capCode, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:capIso -OvmfPath $script:capCode -WorkDir $script:capWork
    }

    AfterAll {
        Remove-Item -LiteralPath $script:capDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'parses a real 0x5A i~bugcheck output into code and four parameters' {
        # Example A from the round 21 research (Tom's Hardware, filecrypt):
        # Arg2/Arg3 are kernel pointers to UNICODE_STRINGs, Arg4 is the
        # NTSTATUS that failed the load.
        $out = @'
bugcheck=0x0000005a (CRITICAL_SERVICE_FAILED)
bugcheck.arg1=0x0000000000000001
bugcheck.arg2=0xffffba8f4e9f8c50
bugcheck.arg3=0xffffce06bf0caa90
bugcheck.arg4=0xffffffffc0000428
'@
        $parsed = ConvertFrom-CleanRizinBugCheck -Output $out
        $parsed.BugCheckCode | Should -Be '0x0000005a'
        $parsed.Arg1 | Should -Be '0x0000000000000001'
        $parsed.Arg2 | Should -Be '0xffffba8f4e9f8c50'
        $parsed.Arg3 | Should -Be '0xffffce06bf0caa90'
        $parsed.Arg4 | Should -Be '0xffffffffc0000428'
    }

    It 'parses the CmBootLastKnownGood example (round 21 research, example B)' {
        $out = @'
bugcheck=0x0000005a (CRITICAL_SERVICE_FAILED)
bugcheck.arg1=0x0000000000000001
bugcheck.arg2=0xffffdd8d275d1fd0
bugcheck.arg3=0xffffa202e8dfd6c0
bugcheck.arg4=0xfffffffc0e90002
'@
        $parsed = ConvertFrom-CleanRizinBugCheck -Output $out
        $parsed.BugCheckCode | Should -Be '0x0000005a'
        $parsed.Arg4 | Should -Be '0xfffffffc0e90002'
    }

    It 'returns null when Rizin printed no bugcheck line' {
        ConvertFrom-CleanRizinBugCheck -Output 'no dump loaded' | Should -BeNullOrEmpty
        ConvertFrom-CleanRizinBugCheck -Output '' | Should -BeNullOrEmpty
    }

    It 'tolerates a partial i~bugcheck (missing parameters stay empty)' {
        $out = @'
bugcheck=0x0000005a (CRITICAL_SERVICE_FAILED)
bugcheck.arg1=0x0000000000000001
'@
        $parsed = ConvertFrom-CleanRizinBugCheck -Output $out
        $parsed.BugCheckCode | Should -Be '0x0000005a'
        $parsed.Arg1 | Should -Be '0x0000000000000001'
        $parsed.Arg2 | Should -BeNullOrEmpty
        $parsed.Arg4 | Should -BeNullOrEmpty
    }

    It 'builds a diskpart script that creates an expandable VHDX, attaches, partitions and quick-formats NTFS' {
        $script = New-CleanDiskpartScript -VhdxPath 'C:\x\micpe-dumpdisk.vhdx' -SizeMb 8192 -Letter 'Z'
        $script | Should -Match 'create vdisk file="C:\\x\\micpe-dumpdisk\.vhdx" maximum=8192 type=expandable'
        $script | Should -Match 'select vdisk file="C:\\x\\micpe-dumpdisk\.vhdx"'
        $script | Should -Match 'attach vdisk'
        $script | Should -Match 'create partition primary'
        $script | Should -Match 'format fs=ntfs quick'
        $script | Should -Match 'assign letter=Z'
    }

    It 'returns the first free drive letter from Z Y X W V U T' {
        Find-CleanFreeDriveLetter -UsedLetters @('C', 'D') | Should -Be 'Z'
        Find-CleanFreeDriveLetter -UsedLetters @('C', 'Z', 'Y') | Should -Be 'X'
        Find-CleanFreeDriveLetter -UsedLetters @('Z', 'Y', 'X', 'W', 'V', 'U', 'T') | Should -BeNullOrEmpty
    }

    It 'resolves qemu-img next to qemu-system-x86_64' {
        Get-CleanQemuImgPath -QemuPath 'C:\Program Files\qemu\qemu-system-x86_64.exe' | Should -Be 'C:\Program Files\qemu\qemu-img.exe'
        Get-CleanQemuImgPath -QemuPath 'qemu-system-x86_64' | Should -Be 'qemu-img'
        # The separator found is kept (the function must not depend on
        # Split-Path/Join-Path, which are platform-specific: on the Linux
        # test host Join-Path throws DriveNotFoundException on 'C:').
        Get-CleanQemuImgPath -QemuPath '/usr/bin/qemu-system-x86_64' | Should -Be '/usr/bin/qemu-img.exe'
    }

    It 'attaches the crash-dump disk as ide index 0 (primary master, before the CD-ROM)' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify | Should -Match 'if=ide,index=0'
        $verify | Should -Match 'format=qcow2'
        $verify | Should -Match 'New-CleanCrashDumpDisk'
    }

    It 'captures the dump after QEMU exits, even when the screen gate threw, and writes micpe-bugcheck.txt' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify | Should -Match 'Invoke-CleanCrashDumpCapture'
        $verify | Should -Match 'micpe-bugcheck\.txt'
        $verify | Should -Match 'Get-CleanRizinPath'
        $verify | Should -Match 'i~bugcheck'
    }
}

Describe 'Round 22 crash-dump capture read-back fix' {
    BeforeAll {
        # Same dot-source pattern as the round 21 block: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:rbDir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-rb-$(Get-Random)"
        $script:rbShare = Join-Path $script:rbDir 'share'
        New-Item -ItemType Directory -Path $script:rbShare -Force | Out-Null
        $script:rbIso = Join-Path $script:rbDir 'test.iso'
        New-Item -ItemType File -Path $script:rbIso -Force | Out-Null
        $script:rbWork = Join-Path $script:rbDir 'work'
        New-Item -ItemType Directory -Path $script:rbWork -Force | Out-Null
        $script:rbCode = Join-Path $script:rbShare 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:rbCode, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:rbIso -OvmfPath $script:rbCode -WorkDir $script:rbWork
    }

    AfterAll {
        Remove-Item -LiteralPath $script:rbDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'selects the partition before assigning the drive letter (round 21 root cause)' {
        # Round 21 failed with "crash-dump disk attached but drive Z:
        # never appeared" because the attach script ran `assign` with
        # no volume selected: `attach vdisk` selects the disk, not a
        # volume, and `assign` works on the volume with focus. The
        # disk was created with exactly one primary partition, so
        # partition 1 is the volume.
        $script = New-CleanDiskpartAttachScript -DiskPath 'C:\x\micpe-dumpdisk-read.vhdx' -Letter 'Z'
        $script | Should -Match 'select vdisk file="C:\\x\\micpe-dumpdisk-read\.vhdx"'
        $script | Should -Match 'attach vdisk'
        $script | Should -Match 'select partition 1'
        $script | Should -Match 'assign letter=Z'
        # The partition select must come between the attach and the
        # assign -- the order is the fix, not just the presence.
        $script.IndexOf('attach vdisk') | Should -BeLessThan $script.IndexOf('select partition 1')
        $script.IndexOf('select partition 1') | Should -BeLessThan $script.IndexOf('assign letter=Z')
    }

    It 'converts the dump disk back to VHDX and falls back to VHD (vpc) when the attach fails' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        # Round 23: the conversion moved into ConvertTo-CleanDeSparseDisk
        # (plain copy after convert, so the output is not sparse) and is
        # parameterised by -Format; the two call sites still try VHDX
        # first and VHD (vpc) on attach failure.
        $verify | Should -Match 'convert -f qcow2 -O \$Format'
        $verify | Should -Match "-Format 'vhdx'"
        $verify | Should -Match "-Format 'vpc'"
        $verify | Should -Match 'VHDX attach failed; retrying as VHD \(vpc\)'
        $verify | Should -Match 'Invoke-CleanDiskAttach'
    }

    It 'polls for the drive letter and accepts a letter Windows automounted instead' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        # A single 3-second sleep plus one check was the round 21
        # failure mode (the letter never appeared in that window).
        $verify | Should -Match 'WaitSec = 30'
        $verify | Should -Match 'new letter.*showed up after the attach'
        $verify | Should -Match 'never appeared within'
    }

    It 'records diskpart output and the runner volumes in bugcheck.txt when the attach fails' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify | Should -Match 'attach diskpart output:'
        $verify | Should -Match 'volumes on the runner:'
        $verify | Should -Match 'There is no volume selected'
    }

    It 'preserves the converted disk file for upload instead of deleting it' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify | Should -Match 'preserved disk file for upload:'
        $verify | Should -Match 'DiskPath = \$diskFile'
        # The qcow2 (the intermediate) is still deleted; the converted
        # VHDX/VHD is what survives for upload.
        $verify | Should -Match 'Remove-Item -LiteralPath \$Qcow2Path'
    }

    It 'uploads the dump disk as an artifact (backup when Rizin could not parse it)' {
        $workflow = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $workflow | Should -Match 'verify-clean-out/micpe-dumpdisk-read\.vhdx'
        $workflow | Should -Match 'verify-clean-out/micpe-dumpdisk-read\.vhd'
    }

    It 'uploads the dump disk to the Release only under the 2 GB asset limit' {
        $workflow = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $workflow | Should -Match "micpe-dumpdisk-read\.vhdx"
        $workflow | Should -Match "micpe-dumpdisk-read\.vhd"
        # A complete dump of a 4 GB VM is ~4.3 GB; GitHub caps release
        # assets at 2 GB, so an oversize disk must be skipped with a
        # log line instead of failing the upload.
        $workflow | Should -Match '1900MB'
        $workflow | Should -Match 'over the ~1\.9 GB Release asset limit'
    }
}

Describe 'Round 23 guest-memory ELF scan and de-sparse read-back' {
    BeforeAll {
        # Same dot-source pattern as the round 21/22 blocks: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r23Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r23-$(Get-Random)"
        $script:r23Share = Join-Path $script:r23Dir 'share'
        New-Item -ItemType Directory -Path $script:r23Share -Force | Out-Null
        $script:r23Iso = Join-Path $script:r23Dir 'test.iso'
        New-Item -ItemType File -Path $script:r23Iso -Force | Out-Null
        $script:r23Work = Join-Path $script:r23Dir 'work'
        New-Item -ItemType Directory -Path $script:r23Work -Force | Out-Null
        $script:r23Code = Join-Path $script:r23Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r23Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r23Iso -OvmfPath $script:r23Code -WorkDir $script:r23Work

        # Get-Volume does not exist on the Linux test host, and
        # Add-CleanVolumeList is the function under test, so stub it
        # here (same scope the production functions were dot-sourced
        # into, so the call resolves to this stub). The stub reads
        # script variables, so each test can pick its volumes or make
        # it throw.
        $script:volData = @(
            [pscustomobject]@{ DriveLetter = 'C'; FileSystemLabel = 'System'; FileSystem = 'NTFS'; Size = 8589417920 }
            [pscustomobject]@{ DriveLetter = 'D'; FileSystemLabel = ''; FileSystem = 'NTFS'; Size = 107374182400 }
        )
        $script:volThrow = $false
        function Get-Volume {
            if ($script:volThrow) { throw 'no storage module' }
            return $script:volData
        }

        # Hex literals above Int64.MaxValue parse as NEGATIVE Int64 in
        # PowerShell (0xffffba8f4e9f8c50 becomes -76350314542000) and
        # cannot bind to a [UInt64] parameter, so build those values
        # with an explicit parse instead of a literal.
        function U64([string]$Hex) {
            [UInt64]::Parse($Hex, [System.Globalization.NumberStyles]::HexNumber)
        }

        # Loopback TCP from PowerShell is blocked on the sandboxed Linux
        # dev VM (verified 2026-11-26): TcpClient.Connect "succeeds"
        # but the connection never reaches the listener -- the sandbox
        # answers with a policy message instead -- while a Python
        # client connects fine. The fake-monitor test below therefore
        # probes first and skips here; it runs for real on the CI
        # Windows runner, where the QEMU monitor connection happens.
        function Test-CleanLoopbackTcp {
            $port = 45200 + (Get-Random -Maximum 2000)
            $listener = $null
            $client = $null
            $serverSide = $null
            try {
                $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $port)
                $listener.Start()
                $acceptTask = $listener.AcceptTcpClientAsync()
                $client = [System.Net.Sockets.TcpClient]::new()
                try { $client.Connect('127.0.0.1', $port) } catch { return $false }
                if (-not $acceptTask.Wait(2000)) { return $false }
                $serverSide = $acceptTask.Result
                $writer = [System.IO.StreamWriter]::new($serverSide.GetStream())
                $writer.AutoFlush = $true
                $writer.Write('ping')
                $client.GetStream().ReadTimeout = 2000
                $buf = [byte[]]::new(16)
                $n = $client.GetStream().Read($buf, 0, $buf.Length)
                if ($n -le 0) { return $false }
                return ([System.Text.Encoding]::ASCII.GetString($buf, 0, $n) -eq 'ping')
            }
            catch {
                return $false
            }
            finally {
                if ($serverSide) { $serverSide.Dispose() }
                if ($client) { $client.Dispose() }
                if ($listener) { $listener.Stop() }
            }
        }
    }

    AfterAll {
        Remove-Item -LiteralPath $script:r23Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'lists the runner volumes on every attach failure path, including the diskpart-error path' {
        # Round 22 lesson: the volume listing only ran on the
        # poll-timeout path, so the diskpart-error path (the one round
        # 22 actually hit) wrote no volume listing at all, even though
        # the RESULT line claimed "the diskpart output and volume
        # listing above are the evidence".
        $lines = [System.Collections.Generic.List[string]]::new()
        Add-CleanVolumeList -Lines $lines
        ($lines -join "`n") | Should -Match 'volumes on the runner: C: System NTFS'
        ($lines -join "`n") | Should -Match 'D:  NTFS'
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        # Every failure return in Invoke-CleanDiskAttach must list the
        # volumes: no free letter, diskpart error, and poll timeout.
        (@([regex]::Matches($verify, 'Add-CleanVolumeList -Lines \$Lines')).Count) | Should -BeGreaterOrEqual 3
    }

    It 'writes a diagnostics line instead of throwing when Get-Volume fails' {
        $script:volThrow = $true
        try {
            $lines = [System.Collections.Generic.List[string]]::new()
            { Add-CleanVolumeList -Lines $lines } | Should -Not -Throw
            ($lines -join "`n") | Should -Match 'could not list volumes: no storage module'
        }
        finally {
            $script:volThrow = $false
        }
    }

    It 'parses real Rizin /x search output into hit addresses, ignoring the ANSI erase-line prefix' {
        # Captured from Rizin 0.9.1 against the synthetic ELF core
        # (micpe-r23/fixture-guest-memory.elf): the real KDBG OwnerTag
        # at 0x102010 and the decoy at 0x108010.
        $out = "$([char]27)[2K`r0x00102010 4 hit.bytes.0`n0x00108010 4 hit.bytes.1`n"
        $hits = @(ConvertFrom-CleanRizinSearchHits -Output $out)
        $hits.Count | Should -Be 2
        $hits[0] | Should -Be 0x102010
        $hits[1] | Should -Be 0x108010
    }

    It 'returns no hits for an empty search output' {
        @(ConvertFrom-CleanRizinSearchHits -Output '') | Should -BeNullOrEmpty
        @(ConvertFrom-CleanRizinSearchHits -Output "$([char]27)[2K`r`n") | Should -BeNullOrEmpty
    }

    It 'parses real Rizin pv8 output into the five bugcheck qwords, in order' {
        # Captured from Rizin 0.9.1: the planted KiBugCheckData at
        # 0x104000 (round 21 research example A values).
        $out = @'
0x000000000000005a
0x0000000000000001
0xffffba8f4e9f8c50
0xffffce06bf0caa90
0xffffffffc0000428
'@
        $vals = @(ConvertFrom-CleanRizinValues -Output $out)
        $vals.Count | Should -Be 5
        $vals[0] | Should -Be 0x5A
        $vals[1] | Should -Be 1
        # The three pointers are above Int64.MaxValue: compare their
        # hex rendering, not a literal (a literal would parse as a
        # negative Int64 and never equal the UInt64 value).
        $vals[2].ToString('x16') | Should -Be 'ffffba8f4e9f8c50'
        $vals[3].ToString('x16') | Should -Be 'ffffce06bf0caa90'
        $vals[4].ToString('x16') | Should -Be 'ffffffffc0000428'
    }

    It 'skips non-value lines when parsing pv output' {
        $out = "WARNING: something`n0x000000000000005a`n`n0x0000000000000001`n"
        $vals = @(ConvertFrom-CleanRizinValues -Output $out)
        $vals.Count | Should -Be 2
        $vals[0] | Should -Be 0x5A
    }

    It 'accepts the real KiBugCheckData candidate (round 21 example A)' {
        $c = Test-CleanBugCheckCandidate -Code 0x5A -Arg1 1 `
            -Arg2 (U64 'ffffba8f4e9f8c50') -Arg3 (U64 'ffffce06bf0caa90') -Arg4 (U64 'ffffffffc0000428')
        $c.Valid | Should -BeTrue
    }

    It 'accepts the sign-extended NTSTATUS from the CmBootLastKnownGood example (round 21 example B)' {
        $c = Test-CleanBugCheckCandidate -Code 0x5A -Arg1 1 `
            -Arg2 (U64 'ffffdd8d275d1fd0') -Arg3 (U64 'ffffa202e8dfd6c0') -Arg4 (U64 'fffffffc0e90002')
        $c.Valid | Should -BeTrue
    }

    It 'rejects the decoy pattern whose pointers are not kernel addresses' {
        # The synthetic ELF decoy at 0x106000: 0x5A, 1, 0x401000,
        # 0x402000, 0xC0000428 -- the pointers are user-mode addresses.
        # (0xC0000428 also needs U64: as a literal it parses as a
        # negative [int] and cannot bind to [UInt64].)
        $c = Test-CleanBugCheckCandidate -Code 0x5A -Arg1 1 `
            -Arg2 0x401000 -Arg3 0x402000 -Arg4 (U64 'c0000428')
        $c.Valid | Should -BeFalse
        $c.Reason | Should -Match 'not a canonical kernel address'
    }

    It 'rejects a candidate with the wrong bugcheck code' {
        $c = Test-CleanBugCheckCandidate -Code 0x69 -Arg1 1 `
            -Arg2 (U64 'ffffba8f4e9f8c50') -Arg3 (U64 'ffffce06bf0caa90') -Arg4 (U64 'ffffffffc0000428')
        $c.Valid | Should -BeFalse
        $c.Reason | Should -Match 'not 0x5A'
    }

    It 'accepts a real KDBG (Size 0x3b0, canonical KernBase)' {
        $c = Test-CleanKdbgCandidate -Size 0x3b0 -KernBase (U64 'fffff80001234000')
        $c.Valid | Should -BeTrue
    }

    It 'rejects a KDBG decoy with a non-canonical KernBase' {
        $c = Test-CleanKdbgCandidate -Size 0x3b0 -KernBase 0x400000
        $c.Valid | Should -BeFalse
        $c.Reason | Should -Match 'not a canonical kernel address'
    }

    It 'rejects a KDBG hit with an implausible Size' {
        $c = Test-CleanKdbgCandidate -Size 0x10 -KernBase (U64 'fffff80001234000')
        $c.Valid | Should -BeFalse
    }

    It 'materializes the converted disk with a plain copy and verifies it is not sparse' {
        # Round 22: diskpart refused both the VHDX and the VHD with
        # "must be uncompressed and unencrypted and must not be
        # sparse" because qemu-img's output is sparse. A plain copy
        # loses the sparse attribute (Microsoft Q&A); fsutil sparse
        # setflag 0 on an already-sparse file may corrupt it, so the
        # copy -- not setflag -- is the fix.
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify | Should -Match 'ConvertTo-CleanDeSparseDisk'
        $verify | Should -Match 'Copy-Item -LiteralPath \$tmpPath -Destination \$OutPath'
        $verify | Should -Match 'fsutil sparse queryflag'
        $verify | Should -Match "convert: qemu-img convert -f qcow2 -O \{0\}"
    }

    It 'keeps the .vhdx when falling back to VHD instead of deleting it' {
        # Round 22 deleted the .vhdx in the fallback branch, so the
        # artifact and the Release only ever got the .vhd even though
        # the upload lists both. Scope the check to the capture
        # function: New-CleanCrashDumpDisk (the creation step) still
        # deletes ITS .vhdx after converting it to qcow2 for QEMU,
        # which is correct -- only the capture must keep both.
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $capture = $verify.Substring($verify.IndexOf('function Invoke-CleanCrashDumpCapture'))
        $capture | Should -Not -Match 'Remove-Item -LiteralPath \$vhdx'
        $capture | Should -Match 'preserved disk file for upload:'
    }

    It 'dumps guest memory through the monitor before quitting QEMU on a blue screen' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify | Should -Match 'Invoke-CleanGuestMemoryDump'
        $verify | Should -Match 'dump-guest-memory'
        $verify | Should -Match 'guest-memory\.elf'
        # The dump must happen before 'quit': once QEMU exits the
        # memory is gone.
        $verify.IndexOf('Invoke-CleanGuestMemoryDump') | Should -BeLessThan $verify.IndexOf("Invoke-CleanMonitorCommand -Port `$MonitorPort -Command 'quit'")
        # ... and only when the guest died on a bugcheck blue screen.
        $verify | Should -Match 'blueScreenSeen'
    }

    It 'scans the guest-memory ELF with Rizin when the disk produced no parameters' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify | Should -Match 'Invoke-CleanElfBugCheckScan'
        $verify | Should -Match '/x 4b444247'
        $verify | Should -Match '/x 5a000000000000000100000000000000'
        $verify | Should -Match 'Invoke-CleanRizinFile'
        # The ELF is deleted after the scan: 4 GB cannot leave the
        # runner (Release caps assets at ~1.9 GB).
        $verify | Should -Match 'guest-memory ELF dump deleted after scan'
    }

    It 'passes arguments with spaces as single argv entries (no shell splitting)' {
        # Regression test for the round 23 Rizin failure:
        # Start-Process -ArgumentList split '/x 4b444247' into two
        # arguments on Linux, so Rizin failed with "Wrong number of
        # arguments passed to /x" and the ELF scan found zero hits.
        # Invoke-CleanProcessToFile must pass each entry as exactly
        # one argv element: if 'a b' were split, the child would see
        # 'a|b|c|d|e' instead of 'a b|c d e'. (A -File probe script is
        # used, not -Command: pwsh -Command joins all following
        # arguments into the command string, so it cannot observe
        # argv splitting at all.)
        $pwsh = (Get-Process -Id $PID).Path
        $probeScript = Join-Path $script:r23Work 'argv-probe.ps1'
        Set-Content -LiteralPath $probeScript -Value 'Write-Output ($args -join "|")' -Encoding utf8
        $outFile = Join-Path $script:r23Work 'argv-out.txt'
        $errFile = Join-Path $script:r23Work 'argv-err.txt'
        $run = Invoke-CleanProcessToFile -FilePath $pwsh `
            -ArgumentList @('-NoProfile', '-File', $probeScript, 'a b', 'c d e') `
            -OutFile $outFile -ErrFile $errFile -TimeoutSec 60
        $run.ExitCode | Should -Be 0
        (Get-Content -LiteralPath $outFile -Raw).Trim() | Should -Be 'a b|c d e'
    }

    It 'runs Rizin through the exact-argv helper instead of Start-Process' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify | Should -Match 'Invoke-CleanProcessToFile -FilePath \$RizinPath'
        $verify | Should -Match 'ArgumentList\.Add'
        # The QEMU launch still uses Start-Process (its arguments
        # contain no spaces); only the Rizin calls must not.
        $verify | Should -Not -Match 'Start-Process -FilePath \$RizinPath'
    }

    It 'reads the monitor stream until the (qemu) prompt, without any TCP' {
        # Read-CleanMonitorUntilPrompt takes any [System.IO.Stream], so
        # the prompt-matching logic is testable on a MemoryStream even
        # where loopback TCP is blocked (see the probe above).
        $bytes = [System.Text.Encoding]::ASCII.GetBytes("QEMU 9.2.0 monitor - type 'help' for more information`r`n(qemu) ")
        $stream = [System.IO.MemoryStream]::new($bytes)
        $text = Read-CleanMonitorUntilPrompt -Stream $stream -TimeoutSec 5
        $text | Should -Match '\(qemu\)'
        $text | Should -Match 'QEMU 9.2.0 monitor'
    }

    It 'returns what arrived when the monitor goes away without a prompt' {
        $bytes = [System.Text.Encoding]::ASCII.GetBytes('partial output, no prompt')
        $stream = [System.IO.MemoryStream]::new($bytes)
        $text = Read-CleanMonitorUntilPrompt -Stream $stream -TimeoutSec 5
        $text | Should -Be 'partial output, no prompt'
    }

    It 'returns an empty string when the stream is already at end-of-stream' {
        $stream = [System.IO.MemoryStream]::new()
        $text = Read-CleanMonitorUntilPrompt -Stream $stream -TimeoutSec 5
        $text | Should -Be ''
    }

    It 'waits for the monitor prompt instead of returning after the first read gap' {
        if (-not (Test-CleanLoopbackTcp)) {
            Set-ItResult -Skipped -Because 'loopback TCP from PowerShell is blocked in this environment (sandbox other_tcp policy); this test runs on the CI Windows runner'
        }
        # A fake QEMU human monitor on TCP: banner + prompt, then a
        # 3 s "dump" before the completion prompt. The old read loop
        # returned after the first 2 s gap, while QEMU was still
        # writing the dump; the wait-for-prompt loop must sit through
        # the silence and return the completion text.
        $port = 45200 + (Get-Random -Maximum 2000)
        $job = Start-Job -ScriptBlock {
            param($Port)
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
            $listener.Start()
            try {
                # Accept in a loop: the test probes the port once to
                # confirm the listener is up, and that probe must not
                # consume the only accept.
                $handled = 0
                while ($handled -lt 5) {
                    $client = $listener.AcceptTcpClient()
                    $handled++
                    try {
                        $stream = $client.GetStream()
                        $writer = [System.IO.StreamWriter]::new($stream)
                        $writer.AutoFlush = $true
                        $writer.Write("QEMU 9.2.0 monitor - type 'help' for more information`r`n(qemu) ")
                        $reader = [System.IO.StreamReader]::new($stream)
                        $line = $reader.ReadLine()
                        if ([string]::IsNullOrEmpty($line)) { continue }
                        Start-Sleep -Seconds 3
                        $writer.Write("dump complete`r`n(qemu) ")
                        Start-Sleep -Milliseconds 500
                    }
                    catch {
                    }
                    finally {
                        $client.Close()
                    }
                }
            }
            finally {
                $listener.Stop()
            }
        } -ArgumentList $port
        try {
            # Wait for the listener before connecting (job start is slow).
            $up = $false
            $deadline = (Get-Date).AddSeconds(15)
            while ((Get-Date) -lt $deadline) {
                try {
                    $probe = [System.Net.Sockets.TcpClient]::new()
                    $probe.Connect('127.0.0.1', $port)
                    $probe.Dispose()
                    $up = $true
                    break
                }
                catch {
                    Start-Sleep -Milliseconds 200
                }
            }
            $up | Should -BeTrue -Because 'the fake monitor must be listening before the call'
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $reply = Invoke-CleanMonitorCommand -Port "$port" `
                -Command 'dump-guest-memory "C:/x/guest-memory.elf"' -WaitForPromptSec 30
            $sw.Stop()
            $reply | Should -Match 'dump complete'
            $reply | Should -Match '\(qemu\)'
            $sw.Elapsed.TotalSeconds | Should -BeGreaterThan 2.5 -Because 'the 3 s dump must have been waited out'
        }
        finally {
            $job | Stop-Job -ErrorAction SilentlyContinue
            $job | Remove-Job -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Round 24 crash-dump capture: null-safe read-back, volume listing, MBR signature, ELF validation' {
    BeforeAll {
        # Same dot-source pattern as the round 21/22/23 blocks: the
        # clean verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r24Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r24-$(Get-Random)"
        $script:r24Share = Join-Path $script:r24Dir 'share'
        New-Item -ItemType Directory -Path $script:r24Share -Force | Out-Null
        $script:r24Iso = Join-Path $script:r24Dir 'test.iso'
        New-Item -ItemType File -Path $script:r24Iso -Force | Out-Null
        $script:r24Work = Join-Path $script:r24Dir 'work'
        New-Item -ItemType Directory -Path $script:r24Work -Force | Out-Null
        $script:r24Code = Join-Path $script:r24Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r24Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r24Iso -OvmfPath $script:r24Code -WorkDir $script:r24Work

        # Get-Volume does not exist on the Linux test host, and
        # Add-CleanVolumeList is the function under test, so stub it
        # here (same scope the production functions were dot-sourced
        # into, so the call resolves to this stub). Same pattern as
        # the round 23 block.
        $script:r24VolData = @(
            [pscustomobject]@{ DriveLetter = 'C'; FileSystemLabel = 'System'; FileSystem = 'NTFS'; Size = 8589417920 }
            [pscustomobject]@{ DriveLetter = 'Z'; FileSystemLabel = 'MICPE-DUMP'; FileSystem = 'NTFS'; Size = 8589417920 }
        )
        $script:r24VolThrow = $false
        function Get-Volume {
            if ($script:r24VolThrow) { throw 'no storage module' }
            return $script:r24VolData
        }

        # Builds a minimal ELF64 core: a 64-byte header plus PT_LOAD
        # program headers. DeclaredSizes (when given) is what the
        # header claims; SegmentSizes is what is actually allocated,
        # so a 4 GiB declared segment can be tested from a ~4 KB file
        # (Test-CleanElfCore only reads the header + program headers).
        function New-R24ElfFixture {
            param(
                [string] $Path,
                [UInt64[]] $SegmentSizes = @(4096),
                [UInt64[]] $DeclaredSizes,
                [switch] $BadMagic,
                [switch] $NotCore,
                [switch] $NoLoad,
                [switch] $TruncateHeader
            )
            $phnum = $SegmentSizes.Count
            if ($NoLoad) { $phnum = 0 }
            $hdr = [byte[]]::new(64)
            $hdr[0] = 0x7F; $hdr[1] = 0x45; $hdr[2] = 0x4C; $hdr[3] = 0x46
            if ($BadMagic) { $hdr[1] = 0x58 }
            $hdr[4] = 2; $hdr[5] = 1; $hdr[6] = 1
            $type = if ($NotCore) { [UInt16]2 } else { [UInt16]4 }
            [Array]::Copy([BitConverter]::GetBytes($type), 0, $hdr, 16, 2)
            [Array]::Copy([BitConverter]::GetBytes([UInt16]62), 0, $hdr, 18, 2)
            [Array]::Copy([BitConverter]::GetBytes([UInt32]1), 0, $hdr, 20, 4)
            [Array]::Copy([BitConverter]::GetBytes([UInt64]64), 0, $hdr, 32, 8)
            [Array]::Copy([BitConverter]::GetBytes([UInt16]64), 0, $hdr, 52, 2)
            [Array]::Copy([BitConverter]::GetBytes([UInt16]56), 0, $hdr, 54, 2)
            [Array]::Copy([BitConverter]::GetBytes([UInt16]$phnum), 0, $hdr, 56, 2)
            $phdrs = [byte[]]::new(56 * $phnum)
            $off = 64
            for ($i = 0; $i -lt $phnum; $i++) {
                $p = $i * 56
                $declared = if ($DeclaredSizes) { $DeclaredSizes[$i] } else { $SegmentSizes[$i] }
                [Array]::Copy([BitConverter]::GetBytes([UInt32]1), 0, $phdrs, $p + 0, 4)
                [Array]::Copy([BitConverter]::GetBytes([UInt32]6), 0, $phdrs, $p + 4, 4)
                [Array]::Copy([BitConverter]::GetBytes([UInt64]$off), 0, $phdrs, $p + 8, 8)
                [Array]::Copy([BitConverter]::GetBytes([UInt64]0), 0, $phdrs, $p + 16, 8)
                [Array]::Copy([BitConverter]::GetBytes([UInt64]0), 0, $phdrs, $p + 24, 8)
                [Array]::Copy([BitConverter]::GetBytes([UInt64]$declared), 0, $phdrs, $p + 32, 8)
                [Array]::Copy([BitConverter]::GetBytes([UInt64]$declared), 0, $phdrs, $p + 40, 8)
                [Array]::Copy([BitConverter]::GetBytes([UInt64]0x1000), 0, $phdrs, $p + 48, 8)
                $off += $SegmentSizes[$i]
            }
            $total = 64 + 56 * $phnum
            foreach ($s in $SegmentSizes) { $total += $s }
            $file = [byte[]]::new($total)
            [Array]::Copy($hdr, 0, $file, 0, 64)
            if ($phnum -gt 0) { [Array]::Copy($phdrs, 0, $file, 64, $phdrs.Length) }
            if ($TruncateHeader) {
                $short = [byte[]]::new(32)
                [Array]::Copy($file, 0, $short, 0, 32)
                $file = $short
            }
            [System.IO.File]::WriteAllBytes($Path, $file)
            return $Path
        }

        # Mocked Rizin for the loose-cap and signature tests: the scan
        # calls Invoke-CleanRizinFile; this stub answers from a script
        # table instead of a real binary, so the tests prove the scan
        # examines hits past position 10 without needing a real ELF.
        # 15 loose hits at 0x1000 apart from 0x10000; the first 14 are
        # decoys (Arg2 not a canonical kernel address), the 15th is
        # the real candidate with Arg1=2 -- which the strict search
        # (Arg1=1) can never find.
        $script:r24LooseHits = @(0..14 | ForEach-Object { 0x10000 + ($_ * 0x1000) })
        function Invoke-CleanRizinFile {
            param(
                [string] $RizinPath,
                [string] $FilePath,
                [string] $Commands,
                [string] $WorkDir
            )
            if ($Commands -match '4b444247') { return '' }
            if ($Commands -match '5a000000000000000100000000000000') { return '' }
            if ($Commands -match '5a00000000000000') {
                return (($script:r24LooseHits | ForEach-Object { ('0x{0:x} 4 hit.bytes.0' -f $_) }) -join "`n")
            }
            if ($Commands -match 'pv8 @') {
                $out = [System.Collections.Generic.List[string]]::new()
                foreach ($m in [regex]::Matches($Commands, 'pv8 @ 0x([0-9a-fA-F]+)')) {
                    $addr = [Convert]::ToUInt64($m.Groups[1].Value, 16)
                    $val = [UInt64]0
                    foreach ($h in $script:r24LooseHits) {
                        $off = $addr - $h
                        if ($off -ge 0 -and $off -le 32 -and ($off % 8) -eq 0) {
                            $field = [int]($off / 8)
                            $idx = [int](($h - 0x10000) / 0x1000)
                            if ($field -eq 0) { $val = 0x5a }
                            elseif ($field -eq 1) { $val = 2 }
                            elseif ($field -eq 2) {
                                if ($idx -eq 14) { $val = [Convert]::ToUInt64('ffffba8f4e9f8c50', 16) } else { $val = 0x1234 }
                            }
                            elseif ($field -eq 3) {
                                if ($idx -eq 14) { $val = [Convert]::ToUInt64('ffffce06bf0caa90', 16) } else { $val = 0x1234 }
                            }
                            elseif ($field -eq 4) { $val = [Convert]::ToUInt64('ffffffffc0000428', 16) }
                            break
                        }
                    }
                    $out.Add(('0x{0:x16}' -f $val))
                }
                return ($out -join "`n")
            }
            return ''
        }
    }

    It 'formats volume contents without touching .Length on directories (round 23 regression)' {
        # The round 23 failure, reproduced: a freshly formatted NTFS
        # root always contains "System Volume Information", and the
        # old inline format read .Length on every entry; under
        # StrictMode the directory entry threw "The property 'Length'
        # cannot be found on this object" before the volume-contents
        # line was written, so the capture died after a successful
        # attach.
        $dir = Join-Path $script:r24Work 'vol'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $dir 'System Volume Information') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dir 'dedicateddumpfile.sys'), 'x')
        $entries = @(Get-ChildItem -LiteralPath $dir -Force)
        $out = Format-CleanVolumeContents -Entries $entries
        $out | Should -Match 'System Volume Information \(directory\)'
        $out | Should -Match 'dedicateddumpfile\.sys \(1 bytes\)'
    }

    It 'formats an empty volume listing as an empty string' {
        (Format-CleanVolumeContents -Entries @()) | Should -Be ''
    }

    It 'returns the MBR disk signature as a little-endian UInt32' {
        $mbr = [byte[]]::new(512)
        $mbr[510] = 0x55; $mbr[511] = 0xAA
        $mbr[0x1B8] = 0x78; $mbr[0x1B9] = 0x56; $mbr[0x1BA] = 0x34; $mbr[0x1BB] = 0x12
        (ConvertFrom-CleanMbrSignature -MbrBytes $mbr) | Should -Be 0x12345678
    }

    It 'returns null for a short or unsigned MBR' {
        (ConvertFrom-CleanMbrSignature -MbrBytes ([byte[]]::new(100))) | Should -BeNullOrEmpty
        $mbr = [byte[]]::new(512)
        (ConvertFrom-CleanMbrSignature -MbrBytes $mbr) | Should -BeNullOrEmpty
    }

    It 'reads the disk signature from the qcow2 MBR with qemu-img dd' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'the fake qemu-img is a Python script with a shebang; it only executes directly on Linux. The success path runs for real on the CI Windows runner with the real qemu-img'
        }
        $fake = Join-Path $script:r24Work 'fake-qemu-img.py'
        Set-Content -LiteralPath $fake -Value @'
#!/usr/bin/env python3
import sys
of = None
for a in sys.argv[1:]:
    if a.startswith('of='):
        of = a[3:]
if of is None:
    sys.exit(2)
mbr = bytearray(512)
mbr[0x1B8:0x1BC] = bytes([0x78, 0x56, 0x34, 0x12])
mbr[510] = 0x55
mbr[511] = 0xAA
with open(of, 'wb') as f:
    f.write(mbr)
'@ -Encoding utf8
        chmod +x $fake
        $qcow2 = Join-Path $script:r24Work 'fake.qcow2'
        New-Item -ItemType File -Path $qcow2 -Force | Out-Null
        $lines = [System.Collections.Generic.List[string]]::new()
        $sig = Get-CleanDiskSignature -QemuImgPath $fake -Qcow2Path $qcow2 -WorkDir $script:r24Work -Lines $lines
        $sig | Should -Be 0x12345678
        ($lines -join "`n") | Should -Match 'disk MBR signature: 0x12345678'
        # The temp MBR/out/err files are cleaned up.
        (Test-Path -LiteralPath (Join-Path $script:r24Work 'micpe-dumpdisk-mbr.bin')) | Should -BeFalse
    }

    It 'returns 0 when qemu-img dd fails' {
        # The current pwsh, given qemu-img's argv, exits non-zero on
        # both platforms (Linux: /usr/bin/dd rejects -f; Windows: dd
        # is not a command). Probe first: if it ever exits 0 here,
        # the failure path cannot be observed this way and the test
        # skips instead of asserting on a platform quirk.
        $pwsh = (Get-Process -Id $PID).Path
        $probeOut = Join-Path $script:r24Work 'dd-probe.out'
        $probeErr = Join-Path $script:r24Work 'dd-probe.err'
        $probe = Invoke-CleanProcessToFile -FilePath $pwsh `
            -ArgumentList @('dd', '-f', 'qcow2', '-O', 'raw', 'if=x', ('of={0}' -f (Join-Path $script:r24Work 'dd-probe-y')), 'bs=512', 'count=1') `
            -OutFile $probeOut -ErrFile $probeErr -TimeoutSec 60
        if ($probe.ExitCode -eq 0) {
            Set-ItResult -Skipped -Because 'pwsh exits 0 on the dd argv here, so the dd-failure path cannot be observed; it runs on the CI Windows runner'
        }
        $lines = [System.Collections.Generic.List[string]]::new()
        $sig = Get-CleanDiskSignature -QemuImgPath $pwsh -Qcow2Path (Join-Path $script:r24Work 'nope.qcow2') -WorkDir $script:r24Work -Lines $lines
        $sig | Should -Be 0
        ($lines -join "`n") | Should -Match 'qemu-img dd failed'
    }

    It 'returns 0 when qemu-img cannot start' {
        $lines = [System.Collections.Generic.List[string]]::new()
        $sig = Get-CleanDiskSignature -QemuImgPath (Join-Path $script:r24Work 'no-such-qemu-img.exe') -Qcow2Path (Join-Path $script:r24Work 'nope.qcow2') -WorkDir $script:r24Work -Lines $lines
        $sig | Should -Be 0
        ($lines -join "`n") | Should -Match 'could not read the MBR'
    }

    It 'validates a well-formed ELF64 core and reports its PT_LOAD segments' {
        $elf = Join-Path $script:r24Work 'core-valid.elf'
        New-R24ElfFixture -Path $elf -SegmentSizes @(4096, 8192)
        $check = Test-CleanElfCore -ElfPath $elf
        $check.Valid | Should -BeTrue
        $check.Segments | Should -Be 2
        $check.MappedBytes | Should -Be 12288
    }

    It 'reports a 4 GiB declared segment without reading the whole file' {
        # The parser only reads the header + program-header table, so
        # a multi-GB dump is cheap to validate; the declared size is
        # what matters for the "did Rizin cover the whole file"
        # question. The file itself is ~4 KB.
        $elf = Join-Path $script:r24Work 'core-huge.elf'
        New-R24ElfFixture -Path $elf -SegmentSizes @(4096) -DeclaredSizes @(4294967296)
        $check = Test-CleanElfCore -ElfPath $elf
        $check.Valid | Should -BeTrue
        $check.Segments | Should -Be 1
        $check.MappedBytes | Should -Be 4294967296
    }

    It 'rejects a bad magic, a non-core type, no PT_LOAD, a truncated file, and a missing file' {
        $bad = Join-Path $script:r24Work 'core-badmagic.elf'
        New-R24ElfFixture -Path $bad -BadMagic
        (Test-CleanElfCore -ElfPath $bad).Valid | Should -BeFalse
        $exec = Join-Path $script:r24Work 'core-exec.elf'
        New-R24ElfFixture -Path $exec -NotCore
        (Test-CleanElfCore -ElfPath $exec).Valid | Should -BeFalse
        (Test-CleanElfCore -ElfPath $exec).Reason | Should -Match 'ET_CORE'
        $noload = Join-Path $script:r24Work 'core-noload.elf'
        New-R24ElfFixture -Path $noload -NoLoad
        (Test-CleanElfCore -ElfPath $noload).Valid | Should -BeFalse
        $trunc = Join-Path $script:r24Work 'core-trunc.elf'
        New-R24ElfFixture -Path $trunc -TruncateHeader
        (Test-CleanElfCore -ElfPath $trunc).Valid | Should -BeFalse
        (Test-CleanElfCore -ElfPath (Join-Path $script:r24Work 'does-not-exist.elf')).Valid | Should -BeFalse
    }

    It 'writes the Get-Volume listing into the report lines' {
        $lines = [System.Collections.Generic.List[string]]::new()
        Add-CleanVolumeList -Lines $lines
        ($lines -join "`n") | Should -Match 'volumes on the runner:'
        ($lines -join "`n") | Should -Match 'MICPE-DUMP'
    }

    It 'writes a failure line when the volume listing itself fails' {
        $script:r24VolThrow = $true
        try {
            $lines = [System.Collections.Generic.List[string]]::new()
            Add-CleanVolumeList -Lines $lines
            ($lines -join "`n") | Should -Match 'could not list volumes'
        }
        finally {
            $script:r24VolThrow = $false
        }
    }

    It 'finds a loose candidate past the old 10-hit cap (Arg1=2, mocked Rizin)' {
        # Round 23 examined only the first 10 of 125 loose hits; a
        # real candidate at position 15 was never seen. Here Arg1=2,
        # so the strict search (which requires Arg1=1) finds nothing
        # and the loose search must reach hit 15 of 15 to accept it.
        # The real end-to-end proof is e2e_arg1_2_elf.ps1 with real
        # Rizin; this test proves the same cap logic in the suite.
        $elf = Join-Path $script:r24Work 'core-loose.elf'
        New-R24ElfFixture -Path $elf -SegmentSizes @(65536)
        $lines = [System.Collections.Generic.List[string]]::new()
        $result = Invoke-CleanElfBugCheckScan -RizinPath 'C:\fake\rizin.exe' -ElfPath $elf -WorkDir $script:r24Work -Lines $lines
        $result.BugCheck | Should -Not -BeNullOrEmpty
        $result.BugCheck.BugCheckCode | Should -Be '0x5a'
        $result.BugCheck.Arg1 | Should -Be '0x2'
        $result.BugCheck.Arg2 | Should -Be '0xffffba8f4e9f8c50'
        ($lines -join "`n") | Should -Match 'ELF core: 1 PT_LOAD segment'
        ($lines -join "`n") | Should -Match 'strict KiBugCheckData search: 0 hit'
        ($lines -join "`n") | Should -Match 'loose search: examined 15 of 15 hit\(s\) \(1 accepted, 14 rejected\)'
        ($lines -join "`n") | Should -Match 'RESULT \(loose, unconfirmed\)'
    }

    It 'searches guest memory for the dump-disk MBR signature (mocked Rizin)' {
        $elf = Join-Path $script:r24Work 'core-sig.elf'
        New-R24ElfFixture -Path $elf -SegmentSizes @(65536)
        $lines = [System.Collections.Generic.List[string]]::new()
        $result = Invoke-CleanElfBugCheckScan -RizinPath 'C:\fake\rizin.exe' -ElfPath $elf -WorkDir $script:r24Work -DiskSignature 0x12345678 -Lines $lines
        $result.DiskSignatureHits | Should -Be 0
        ($lines -join "`n") | Should -Match 'disk signature 0x12345678: 0 hit'
        ($lines -join "`n") | Should -Match 'disk signature NOT found in guest memory'
    }

    It 'scans anyway when the ELF core header is invalid, and says so' {
        # The validation is diagnostic, not a gate: a truncated or
        # unmapped dump still gets scanned, because Rizin may still
        # find hits the header check cannot see.
        $bad = Join-Path $script:r24Work 'core-scan-bad.elf'
        New-R24ElfFixture -Path $bad -BadMagic
        $lines = [System.Collections.Generic.List[string]]::new()
        $result = Invoke-CleanElfBugCheckScan -RizinPath 'C:\fake\rizin.exe' -ElfPath $bad -WorkDir $script:r24Work -Lines $lines
        ($lines -join "`n") | Should -Match 'ELF core validation failed'
        $result.BugCheck | Should -Not -BeNullOrEmpty
    }

    It 'skips the scan when there is no guest-memory dump file' {
        $lines = [System.Collections.Generic.List[string]]::new()
        $result = Invoke-CleanElfBugCheckScan -RizinPath 'C:\fake\rizin.exe' -ElfPath (Join-Path $script:r24Work 'no-such.elf') -WorkDir $script:r24Work -Lines $lines
        $result.BugCheck | Should -BeNullOrEmpty
        ($lines -join "`n") | Should -Match 'ELF memory scan skipped'
    }

    It 'lists volume contents without .Length on directories and lists volumes on attach success and in the catch' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $capture = $verify.Substring($verify.IndexOf('function Invoke-CleanCrashDumpCapture'))
        $capture.Contains('Format-CleanVolumeContents -Entries $volEntries') | Should -BeTrue
        # The round 23 bug: the old inline format read .Length on
        # every entry, including directories.
        $verify.Contains("'{0} ({1:N0} bytes)' -f `$_.Name, `$_.Length") | Should -BeFalse
        # Add-CleanVolumeList: 3 attach-failure paths + attach success
        # + catch = 5 call sites (round 22's test asserted >= 3).
        ([regex]::Matches($verify, 'Add-CleanVolumeList -Lines', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)).Count | Should -BeGreaterOrEqual 5
        $capture.Contains('if (-not $volumesListed) { Add-CleanVolumeList -Lines $lines }') | Should -BeTrue
        # The dump-file read is guarded: Test-Path before .Length, so
        # a missing dump file writes "NO DUMP FILE" instead of throwing.
        $capture.IndexOf('Test-Path -LiteralPath $dumpFile') | Should -BeLessThan $capture.IndexOf('(Get-Item -LiteralPath $dumpFile).Length')
        $capture.Contains('RESULT: NO DUMP FILE') | Should -BeTrue
    }

    It 'reads the MBR signature before converting and passes it to the ELF scan' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $capture = $verify.Substring($verify.IndexOf('function Invoke-CleanCrashDumpCapture'))
        # The qcow2 is deleted once an image attaches, so the
        # signature must be read before the conversion. (Match the
        # call sites, not the bare names: both names also appear in
        # the header comments above the code.)
        $capture.IndexOf('$sig = Get-CleanDiskSignature') | Should -BeLessThan $capture.IndexOf('$null = ConvertTo-CleanDeSparseDisk')
        $capture.Contains('-DiskSignature $diskSignature') | Should -BeTrue
        # The expected drive letter is stated as a design expectation,
        # not an observation; the volume listing and the signature
        # search are the observation that tests it.
        $capture.Contains('expected drive letter: C:') | Should -BeTrue
        $scan = $verify.Substring($verify.IndexOf('function Invoke-CleanElfBugCheckScan'))
        $scan.Contains('DiskSignatureHits') | Should -BeTrue
        $scan.Contains('disk signature 0x') | Should -BeTrue
        $scan.Contains('disk signature found in guest memory') | Should -BeTrue
        $scan.Contains('disk signature NOT found in guest memory') | Should -BeTrue
    }

    It 'validates the ELF core before scanning and examines more hits' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $scan = $verify.Substring($verify.IndexOf('function Invoke-CleanElfBugCheckScan'))
        $scan.Contains('Test-CleanElfCore -ElfPath $ElfPath') | Should -BeTrue
        $scan.Contains('ELF core:') | Should -BeTrue
        $scan.Contains('ELF core validation failed:') | Should -BeTrue
        $scan.Contains('[Math]::Min(200, $looseHits.Count)') | Should -BeTrue
        $scan.Contains('[Math]::Min(50, $strictHits.Count)') | Should -BeTrue
        $scan.Contains('[Math]::Min(20, $kdbgHits.Count)') | Should -BeTrue
        $scan.Contains('strict search: examined') | Should -BeTrue
        $scan.Contains('loose search: examined') | Should -BeTrue
    }
}

Describe 'Round 26 live KD session and bootlog search' {
    BeforeAll {
        # Same dot-source pattern as the round 21/22/23/24 blocks: the
        # clean verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r26Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r26-$(Get-Random)"
        $script:r26Share = Join-Path $script:r26Dir 'share'
        New-Item -ItemType Directory -Path $script:r26Share -Force | Out-Null
        $script:r26Iso = Join-Path $script:r26Dir 'test.iso'
        New-Item -ItemType File -Path $script:r26Iso -Force | Out-Null
        $script:r26Work = Join-Path $script:r26Dir 'work'
        New-Item -ItemType Directory -Path $script:r26Work -Force | Out-Null
        $script:r26Code = Join-Path $script:r26Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r26Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r26Iso -OvmfPath $script:r26Code -WorkDir $script:r26Work

        # A synthetic cdb -logo transcript of a 0x5A bugcheck caught
        # live: connect line, the bu command echo (which contains the
        # marker text inside its quotes -- the parser must not mistake
        # it for the .echo output), the breakpoint hit with the register
        # dump and the two `du` strings, then the bugcheck banner.
        $script:r26KdLog = @'
Microsoft (R) Windows Debugger Version 10.0.26100.1 AMD64
Copyright (c) Microsoft Corporation. All rights reserved.

Connected to Windows 10 22621 x64 target at (Thu Nov 26 12:00:00 2026), ptr64 TRUE
Kernel Debugger connection established.
kd> bu nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; du poi(@r8+8); du poi(@r9+8); ? poi(@rsp+0x20); g"
kd> g
*** KEBUGCHECKEX HIT ***
rax=0000000000000000 rbx=ffffba8f4e9f8c50 rcx=000000000000005a rdx=0000000000000001
r8=ffffba8f4e9f8c50  r9=ffffce06bf0caa90 r10=0000000000000000
\Registry\Machine\SYSTEM\CurrentControlSet\Services\SomeDriver
\SystemRoot\System32\drivers\SomeDriver.sys
Evaluate expression: 18446744073709551640 = ffffffffc0000428
*** Fatal System Error: 0x0000005a
      (0x0000000000000001,0xffffba8f4e9f8c50,0xffffce06bf0caa90,0xffffffffc0000428)
'@

        # Mocked Rizin for the bootlog search: three "Loaded driver"
        # hits, one "Did not load driver" hit at the highest address,
        # and a `ps` read that returns the tail of the log from there.
        $script:r26LoadedHits = @(0x20000, 0x21000, 0x22000)
        $script:r26NotLoadedHits = @(0x23000)
        $script:r26BootlogEmpty = $false
        $script:r26PsOutput = @(
            'Did not load driver \SystemRoot\System32\drivers\fltMgr.sys'
            'Loaded driver \SystemRoot\System32\drivers\lastgood.sys'
        ) -join "`r`n"
        function Invoke-CleanRizinFile {
            param(
                [string] $RizinPath,
                [string] $FilePath,
                [string] $Commands,
                [string] $WorkDir
            )
            if ($script:r26BootlogEmpty) { return '' }
            if ($Commands -match '4c6f6164656420647269766572') {
                return (($script:r26LoadedHits | ForEach-Object { ('0x{0:x} 4 hit.bytes.0' -f $_) }) -join "`n")
            }
            if ($Commands -match '446964206e6f74206c6f616420647269766572') {
                return (($script:r26NotLoadedHits | ForEach-Object { ('0x{0:x} 4 hit.bytes.0' -f $_) }) -join "`n")
            }
            if ($Commands -match 'ps @') { return $script:r26PsOutput }
            return ''
        }
    }

    It 'parses the bugcheck banner and the two du strings out of a live KD log' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r26KdLog
        $parsed.BugCheck.BugCheckCode | Should -Be '0x0000005a'
        $parsed.BugCheck.Arg1 | Should -Be '0x0000000000000001'
        $parsed.BugCheck.Arg2 | Should -Be '0xffffba8f4e9f8c50'
        $parsed.BugCheck.Arg3 | Should -Be '0xffffce06bf0caa90'
        $parsed.BugCheck.Arg4 | Should -Be '0xffffffffc0000428'
        $parsed.Arg2String | Should -Be '\Registry\Machine\SYSTEM\CurrentControlSet\Services\SomeDriver'
        $parsed.Arg3String | Should -Be '\SystemRoot\System32\drivers\SomeDriver.sys'
        $parsed.Connected | Should -BeTrue
        $parsed.BrokeIn | Should -BeTrue
    }

    It 'does not mistake the bu command echo for the breakpoint firing' {
        # The `kd> bu ...` line contains the marker text inside its
        # quotes; a log that ends there must report BrokeIn false.
        $log = @'
Connected to Windows 10 22621 x64 target at (Thu Nov 26 12:00:00 2026), ptr64 TRUE
kd> bu nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; du poi(@r8+8); du poi(@r9+8); ? poi(@rsp+0x20); g"
kd> g
'@
        $parsed = ConvertFrom-CleanKdLog -Content $log
        $parsed.BrokeIn | Should -BeFalse
        $parsed.BugCheck | Should -BeNullOrEmpty
        $parsed.Reason | Should -Match 'breakpoint never fired'
    }

    It 'reports an empty KD log as empty instead of inventing parameters' {
        $parsed = ConvertFrom-CleanKdLog -Content ''
        $parsed.BugCheck | Should -BeNullOrEmpty
        $parsed.Connected | Should -BeFalse
        $parsed.Reason | Should -Match 'empty'
    }

    It 'reports a KD log that never connected (timeout branch)' {
        # cdb retries the TCP connect and logs "Waiting to reconnect"
        # until it is killed; the parser must say the session never
        # connected, not guess at parameters.
        $log = @'
Microsoft (R) Windows Debugger Version 10.0.26100.1 AMD64
Waiting to reconnect...
Waiting to reconnect...
'@
        $parsed = ConvertFrom-CleanKdLog -Content $log
        $parsed.BugCheck | Should -BeNullOrEmpty
        $parsed.Connected | Should -BeFalse
        $parsed.Reason | Should -Match 'never connected'
    }

    It 'reports a connected KD session whose breakpoint never fired' {
        $log = @'
Connected to Windows 10 22621 x64 target at (Thu Nov 26 12:00:00 2026), ptr64 TRUE
kd> g
'@
        $parsed = ConvertFrom-CleanKdLog -Content $log
        $parsed.BugCheck | Should -BeNullOrEmpty
        $parsed.Connected | Should -BeTrue
        $parsed.Reason | Should -Match 'breakpoint never fired'
    }

    It 'reports a fired breakpoint with no banner instead of inventing parameters' {
        $log = @'
Connected to Windows 10 22621 x64 target at (Thu Nov 26 12:00:00 2026), ptr64 TRUE
*** KEBUGCHECKEX HIT ***
rax=0000000000000000 rcx=000000000000005a
'@
        $parsed = ConvertFrom-CleanKdLog -Content $log
        $parsed.BrokeIn | Should -BeTrue
        $parsed.BugCheck | Should -BeNullOrEmpty
        $parsed.Reason | Should -Match 'no bugcheck banner'
    }

    It 'returns null from Get-CleanCdbPath on a host without cdb' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'cdb.exe may genuinely be installed on a Windows host (the CI runner image ships it); the not-found branch is covered by the Linux run, and the Windows run covers the parser and wiring instead'
        }
        (Get-CleanCdbPath) | Should -BeNullOrEmpty
    }

    It 'Start-CleanKdSession returns null without throwing when cdb is missing (wiring failure branch)' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'same as the Get-CleanCdbPath test: cdb.exe may exist on Windows, and starting a real session here would leak a debugger process that retries its TCP connect forever'
        }
        $kdLog = Join-Path $script:r26Work 'micpe-kd.log'
        $kdInit = Join-Path $script:r26Work 'kd-init.txt'
        $proc = Start-CleanKdSession -KdPort '50001' -WorkDir $script:r26Work -KdLogPath $kdLog -InitScriptPath $kdInit
        $proc | Should -BeNullOrEmpty
        # The init script is only written once cdb is found.
        (Test-Path -LiteralPath $kdInit) | Should -BeFalse
    }

    It 'wires the serial port to the KD TCP server instead of a file (serial transport)' {
        # Round 34: the serial port is a TCP chardev for the serial
        # transport and 'none' for kdnet (the KD pass debugs over
        # the network now); the monitor stays on TCP (a different
        # -monitor line, untouched here).
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify.Contains("`"tcp:127.0.0.1:`$KdPort,server,nowait`"") | Should -BeTrue
        $verify.Contains("if (`$KdTransport -eq 'kdnet') { 'none' }") | Should -BeTrue
        $verify.Contains("'-serial', `"pipe:") | Should -BeFalse
        $verify.Contains("'file:`$serialLog'") | Should -BeFalse
        $verify | Should -Match "\[string\] \`$KdPort = '50001'"
        $verify | Should -Match '\[switch\] \$NoKdSession'
    }

    It 'starts the KD session after the monitor is up and kills it before the capture parses its log' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify.IndexOf("'QEMU monitor is up; booting'") | Should -BeLessThan $verify.IndexOf('Start-CleanKdSession -KdPort')
        $verify.IndexOf('Start-CleanKdSession -KdPort') | Should -BeLessThan $verify.IndexOf('Invoke-CleanKdBreakIn -Process')
        # Round 19: the BootWaitSec sleep became a break-in budget,
        # so the KD session starts before the break-in, and the
        # break-in sits before the first screenshot.
        $verify.IndexOf('Invoke-CleanKdBreakIn -Process') | Should -BeLessThan $verify.IndexOf("Label 'boot'")
        # The kill sits in the finally block, after QEMU exits and
        # before the capture call (so the -logo file is flushed when
        # it is parsed).
        $verify.IndexOf('$script:kdProc.Kill()') | Should -BeLessThan $verify.IndexOf('Invoke-CleanCrashDumpCapture -Qcow2Path')
        $verify.Contains('-KdLogPath $kdLog') | Should -BeTrue
        # The capture also runs when a KD log exists even if the disk
        # and the ELF are both gone.
        $verify.Contains('(Test-Path -LiteralPath $kdLog)') | Should -BeTrue
    }

    It 'uploads the KD log with the clean verify artifacts and the Release' {
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $buildYml | Should -Match 'verify-clean-out/micpe-kd\.log'
        $buildYml | Should -Match "'micpe-kd\.log'"
        # The old serial log is gone from the clean paths (the
        # non-clean verify still produces it, so its entry stays).
        $buildYml.Contains('verify-clean-out/micpe-serial.log') | Should -BeFalse
    }

    It 'writes the live KD parameters into micpe-bugcheck.txt when the disk and ELF are both absent' {
        # The integration proof for the KD path: no qcow2, no ELF, only
        # a KD log -- the capture must still parse it and write the
        # RESULT line (the early return still runs the finally, which
        # writes the report).
        $kdLog = Join-Path $script:r26Work 'micpe-kd.log'
        Set-Content -LiteralPath $kdLog -Value $script:r26KdLog -Encoding utf8
        $result = Invoke-CleanCrashDumpCapture -QemuImgPath 'C:\fake\qemu-img.exe' -WorkDir $script:r26Work -KdLogPath $kdLog
        $result.BugCheck.BugCheckCode | Should -Be '0x0000005a'
        $result.BugCheck.Arg2 | Should -Be '0xffffba8f4e9f8c50'
        $report = Get-Content -LiteralPath (Join-Path $script:r26Work 'micpe-bugcheck.txt') -Raw
        $report | Should -Match 'RESULT \(live KD\): BugCheckCode=0x0000005a'
        $report | Should -Match 'Arg2 \(service registry path, live KD\): \\Registry\\Machine\\SYSTEM\\CurrentControlSet\\Services\\SomeDriver'
        $report | Should -Match 'Arg3 \(driver image path, live KD\): \\SystemRoot\\System32\\drivers\\SomeDriver\.sys'
    }

    It 'writes the KD failure reason into micpe-bugcheck.txt when the log has no bugcheck' {
        $kdLog = Join-Path $script:r26Work 'micpe-kd-empty.log'
        Set-Content -LiteralPath $kdLog -Value 'Waiting to reconnect...' -Encoding utf8
        $result = Invoke-CleanCrashDumpCapture -QemuImgPath 'C:\fake\qemu-img.exe' -WorkDir $script:r26Work -KdLogPath $kdLog
        $result.BugCheck | Should -BeNullOrEmpty
        $report = Get-Content -LiteralPath (Join-Path $script:r26Work 'micpe-bugcheck.txt') -Raw
        $report | Should -Match 'live KD produced no bugcheck parameters: KD never connected'
    }

    It 'reads the bootlog tail out of guest memory (mocked Rizin)' {
        $lines = [System.Collections.Generic.List[string]]::new()
        $found = Invoke-CleanBootlogSearch -RizinPath 'C:\fake\rizin.exe' -ElfPath (Join-Path $script:r26Work 'guest.elf') -WorkDir $script:r26Work -Lines $lines
        $found.Found | Should -BeTrue
        $found.LoadedCount | Should -Be 3
        $found.NotLoadedCount | Should -Be 1
        $found.LastLines.Count | Should -Be 2
        ($lines -join "`n") | Should -Match 'bootlog tail \(highest hit, 0x23000, NotLoaded\)'
        ($lines -join "`n") | Should -Match 'last driver loaded before the crash: \\SystemRoot\\System32\\drivers\\lastgood\.sys'
    }

    It 'reports the bootlog as missing when neither pattern hits' {
        $script:r26BootlogEmpty = $true
        $lines = [System.Collections.Generic.List[string]]::new()
        $found = Invoke-CleanBootlogSearch -RizinPath 'C:\fake\rizin.exe' -ElfPath (Join-Path $script:r26Work 'guest.elf') -WorkDir $script:r26Work -Lines $lines
        $script:r26BootlogEmpty = $false
        $found.Found | Should -BeFalse
        ($lines -join "`n") | Should -Match 'bootlog NOT found in guest memory'
    }

    It 'calls the bootlog search from the ELF scan' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $scan = $verify.Substring($verify.IndexOf('function Invoke-CleanElfBugCheckScan'))
        $scan.Contains('Invoke-CleanBootlogSearch -RizinPath $RizinPath -ElfPath $ElfPath -WorkDir $WorkDir -Lines $Lines') | Should -BeTrue
    }
}

Describe 'Round 27 KD launch probe' {
    BeforeAll {
        # Same dot-source pattern as the round 26 block: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r27Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r27-$(Get-Random)"
        $script:r27Share = Join-Path $script:r27Dir 'share'
        New-Item -ItemType Directory -Path $script:r27Share -Force | Out-Null
        $script:r27Iso = Join-Path $script:r27Dir 'test.iso'
        New-Item -ItemType File -Path $script:r27Iso -Force | Out-Null
        $script:r27Work = Join-Path $script:r27Dir 'work'
        New-Item -ItemType Directory -Path $script:r27Work -Force | Out-Null
        $script:r27Code = Join-Path $script:r27Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r27Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r27Iso -OvmfPath $script:r27Code -WorkDir $script:r27Work
        $script:r27Pwsh = (Get-Process -Id $PID).Path
        $script:r27KdLog = Join-Path $script:r27Work 'micpe-kd.log'
        $script:r27KdInit = Join-Path $script:r27Work 'kd-init.txt'
    }

    It 'builds the exact argv for the baseline variant (round 33: TCP connect string again)' {
        $argv = Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit -Variant 'baseline'
        $argv.Count | Should -Be 8
        $argv[0] | Should -Be '-k'
        $argv[1] | Should -Be 'com:ipport=50001,port=127.0.0.1'
        $argv[2] | Should -Be '-y'
        $argv[3] | Should -Be ('SRV*{0}\kd-symbols*https://msdl.microsoft.com/download/symbols' -f $script:r27Work)
        $argv[4] | Should -Be '-logo'
        $argv[5] | Should -Be $script:r27KdLog
        $argv[6] | Should -Be '-c'
        $argv[7] | Should -Be ('$$><{0}' -f $script:r27KdInit)
    }

    It 'adds baud=115200 only for the baud variant' {
        $base = Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit -Variant 'baseline'
        $baud = Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit -Variant 'baud'
        $base[1] | Should -Be 'com:ipport=50001,port=127.0.0.1'
        $baud[1] | Should -Be 'com:ipport=50001,port=127.0.0.1,baud=115200'
        ($baud.Count - $base.Count) | Should -Be 0
    }

    It 'drops the symbol path for the nosymbols variant and the log for nologo' {
        $nosym = Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit -Variant 'nosymbols'
        $nosym | Should -Not -Contain '-y'
        $nosym | Should -Contain '-c'
        $nolog = Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit -Variant 'nologo'
        $nolog | Should -Not -Contain '-logo'
        $nolog | Should -Contain '-c'
    }

    It 'uses the inline breakpoint command (no script file) for inline-c and drops -c for noc' {
        $inline = Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit -Variant 'inline-c'
        $inline | Should -Contain '-c'
        ($inline -join ' ') | Should -Match 'bu nt!KeBugCheckEx'
        ($inline -join ' ') | Should -Not -Match '\$\$>'
        $noc = Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit -Variant 'noc'
        $noc | Should -Not -Contain '-c'
    }

    It 'rejects kd as an argv variant (kd is a binary choice, not an argv shape)' {
        { Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit -Variant 'kd' } | Should -Throw
    }

    It 'writes the init script with the breakpoint back (round 34: bu/bl/BU ISSUED restored)' {
        Write-CleanKdInitScript -InitScriptPath $script:r27KdInit
        $lines = Get-Content -LiteralPath $script:r27KdInit
        # Round 34: the breakpoint is back (round 27-32 order). The
        # round 33 minimal script never ran at all, so it proved
        # nothing about `bu`; round 34 changes the transport, so the
        # breakpoint must be there in the same round to catch the
        # parameters once the script runs. Round 18 (seed rerun 18):
        # two shutdown breakpoints follow the KeBugCheckEx one, and
        # round 24 adds the `bu nt!PspExitProcess` process-exit
        # breakpoint after them. Round 31 removes the wininit panic
        # breakpoint, the `sxe ld:wininit` trap and the bare `ld
        # wininit` (nine rounds deferred, zero产出), so the script
        # is 11 lines (round 44: return breakpoint deleted; NtLoadKey entry at index 6; round 40: NtLoadKey breakpoint at index 6).
        $lines.Count | Should -Be 11
        $lines[0] | Should -Be '.echo *** KD-INIT START ***'
        $lines[1] | Should -Match 'bu nt!KeBugCheckEx'
        $lines[1] | Should -Match 'KEBUGCHECKEX HIT'
        $lines[2] | Should -Match 'bu nt!NtShutdownSystem'
        $lines[3] | Should -Match 'bu nt!HalpPowerWriteResetCommand'
        $lines[4] | Should -Match 'bu nt!PspExitProcess'
        $lines[5] | Should -Match 'bu nt!NtTerminateProcess'
        $lines[7] | Should -Be 'bl'
        $lines[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $lines[9] | Should -Be 'g'
        $lines[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
    }

    It 'finds kd.exe next to cdb.exe and returns null when it is absent' {
        $fakeDir = Join-Path $script:r27Work 'fake-sdk'
        New-Item -ItemType Directory -Path $fakeDir -Force | Out-Null
        $fakeCdb = Join-Path $fakeDir 'cdb.exe'
        New-Item -ItemType File -Path $fakeCdb -Force | Out-Null
        (Get-CleanKdPath -CdbPath $fakeCdb) | Should -BeNullOrEmpty
        $fakeKd = Join-Path $fakeDir 'kd.exe'
        New-Item -ItemType File -Path $fakeKd -Force | Out-Null
        (Get-CleanKdPath -CdbPath $fakeCdb) | Should -Be $fakeKd
        (Get-CleanKdPath -CdbPath $null) | Should -BeNullOrEmpty
    }

    It 'returns null for the debugger version of a missing file' {
        (Get-CleanDebuggerVersion -Path (Join-Path $script:r27Work 'no-such-debugger.exe')) | Should -BeNullOrEmpty
    }

    It 'reports a listening TCP port as up' {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        try {
            $listener.Start()
            $port = ([string]$listener.LocalEndpoint.Port)
            (Test-CleanTcpPort -Port $port -TimeoutSec 3) | Should -BeTrue
        }
        finally { $listener.Stop() }
    }

    It 'returns false when nothing listens (unless the sandbox fakes TCP connects)' {
        # Probe first: this sandbox fakes .NET TcpClient.Connect as
        # success even with no listener (round 23 lesson); if it lies
        # here, the negative branch cannot be observed locally and
        # the test skips instead of asserting on the lie.
        $probeClient = [System.Net.Sockets.TcpClient]::new()
        try {
            $probeTask = $probeClient.ConnectAsync('127.0.0.1', 59998)
            $probeDone = $probeTask.Wait(3000)
            $lies = $probeDone -and -not $probeTask.IsFaulted -and -not $probeTask.IsCanceled -and $probeClient.Connected
        }
        finally { $probeClient.Dispose() }
        if ($lies) {
            Set-ItResult -Skipped -Because 'this sandbox fakes .NET TCP connects as success; the negative branch runs for real on the CI Windows runner'
        }
        (Test-CleanTcpPort -Port '59998' -TimeoutSec 3) | Should -BeFalse
    }

    It 'writes the drained console tasks to the console files' {
        $outTask = [System.Threading.Tasks.Task[string]]::FromResult('hello stdout')
        $errTask = [System.Threading.Tasks.Task[string]]::FromResult('hello stderr')
        $fakeProc = [pscustomobject]@{}
        $fakeProc | Add-Member -NotePropertyName 'KdOutTask' -NotePropertyValue $outTask
        $fakeProc | Add-Member -NotePropertyName 'KdErrTask' -NotePropertyValue $errTask
        $outFile = Join-Path $script:r27Work 'console.out'
        $errFile = Join-Path $script:r27Work 'console.err'
        Save-CleanKdConsoleOutput -Process $fakeProc -OutFile $outFile -ErrFile $errFile
        (Get-Content -LiteralPath $outFile -Raw) | Should -Be 'hello stdout'
        (Get-Content -LiteralPath $errFile -Raw) | Should -Be 'hello stderr'
    }

    It 'does nothing when the process has no console tasks' {
        $fakeProc = [pscustomobject]@{}
        $outFile = Join-Path $script:r27Work 'n1.out'
        $errFile = Join-Path $script:r27Work 'n1.err'
        { Save-CleanKdConsoleOutput -Process $fakeProc -OutFile $outFile -ErrFile $errFile } | Should -Not -Throw
        (Test-Path -LiteralPath $outFile) | Should -BeFalse
        (Test-Path -LiteralPath $errFile) | Should -BeFalse
        { Save-CleanKdConsoleOutput -Process $null -OutFile $outFile -ErrFile $errFile } | Should -Not -Throw
    }

    It 'reports a probe attempt alive when the debugger is still running at the timeout (fake pwsh sleep)' {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        try {
            $listener.Start()
            $attempt = Invoke-CleanKdProbeAttempt -DebuggerPath $script:r27Pwsh `
                -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep 30') `
                -Listener $listener -WorkDir $script:r27Work -Label 'alive' -ObserveSeconds 2
            $attempt.Alive | Should -BeTrue
            $attempt.ExitCode | Should -BeNullOrEmpty
        }
        finally { $listener.Stop() }
    }

    It 'reports a probe attempt dead with its exit code when the debugger exits fast (fake pwsh exit 57)' {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        try {
            $listener.Start()
            $attempt = Invoke-CleanKdProbeAttempt -DebuggerPath $script:r27Pwsh `
                -ArgumentList @('-NoProfile', '-Command', 'exit 57') `
                -Listener $listener -WorkDir $script:r27Work -Label 'dead' -ObserveSeconds 5
            $attempt.Alive | Should -BeFalse
            $attempt.ExitCode | Should -Be 57
            (Test-Path -LiteralPath $attempt.OutFile) | Should -BeTrue
            (Test-Path -LiteralPath $attempt.ErrFile) | Should -BeTrue
        }
        finally { $listener.Stop() }
    }

    It 'writes the console files when the debugger exits immediately (fake pwsh debugger)' {
        # pwsh rejects the unknown -k switch in ~0.3 s (exit 64), so
        # the immediate-exit branch runs; the error text lands in one
        # of the two console files (which one is pwsh-version
        # dependent -- at least one must be non-empty).
        $outFile = Join-Path $script:r27Work 'micpe-kd-console.out'
        $errFile = Join-Path $script:r27Work 'micpe-kd-console.err'
        $proc = Start-CleanKdSession -KdPort '50001' -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit `
            -DebuggerPath $script:r27Pwsh -Variant 'baseline' -ConsoleOutPath $outFile -ConsoleErrPath $errFile -StartupWaitSec 3
        try {
            $proc | Should -BeNullOrEmpty
        }
        finally {
            if ($null -ne $proc) { try { $proc.Kill() } catch {} }
        }
        (Test-Path -LiteralPath $outFile) | Should -BeTrue
        (Test-Path -LiteralPath $errFile) | Should -BeTrue
        $combined = ((Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue) + (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue))
        $combined.Trim().Length | Should -BeGreaterThan 0
    }

    It 'refuses the noc variant for the real session (probe-only)' {
        $proc = Start-CleanKdSession -KdPort '50001' -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit `
            -DebuggerPath $script:r27Pwsh -Variant 'noc' -StartupWaitSec 1
        $proc | Should -BeNullOrEmpty
    }

    It 'runs every variant and reports none alive when the debugger always exits (fake pwsh cdb)' {
        # pwsh as the "cdb": every KD argv dies on the unknown -k
        # switch in ~0.3 s, so all six binary-present variants fail
        # fast (kd.exe is absent next to pwsh, so 'kd' is skipped).
        $result = Invoke-CleanKdProbe -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit `
            -ProbePort 50199 -ObserveSeconds 2 -CdbPath $script:r27Pwsh
        $result.Variant | Should -BeNullOrEmpty
        ($result.Attempts | ForEach-Object { $_.Label }) -join ',' | Should -Be 'baseline,baud,nosymbols,nologo,inline-c,noc'
        foreach ($a in $result.Attempts) { $a.Alive | Should -BeFalse }
        (Test-Path -LiteralPath $result.SummaryPath) | Should -BeTrue
        $summary = Get-Content -LiteralPath $result.SummaryPath -Raw
        $summary | Should -Match 'no variant stays alive'
        foreach ($a in $result.Attempts) {
            (Test-Path -LiteralPath $a.OutFile) | Should -BeTrue
            (Test-Path -LiteralPath $a.ErrFile) | Should -BeTrue
        }
    }

    It 'returns null from the probe when cdb is missing' {
        # No -CdbPath and no real cdb on this Linux host: the probe
        # is inconclusive, not a failure.
        $result = Invoke-CleanKdProbe -WorkDir $script:r27Work -KdLogPath $script:r27KdLog -InitScriptPath $script:r27KdInit -ProbePort 50198 -ObserveSeconds 1
        $result | Should -BeNullOrEmpty
    }

    It 'runs the probe before QEMU starts and uses the winning variant for the real session' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify.IndexOf('Invoke-CleanKdProbe -WorkDir') | Should -BeLessThan $verify.IndexOf('starting QEMU:')
        $verify.IndexOf('Test-CleanTcpPort -Port $KdPort') | Should -BeLessThan $verify.IndexOf('Start-CleanKdSession -KdPort')
        $verify.Contains('-Variant $probeVariant') | Should -BeTrue
        $verify.Contains('-DebuggerPath $probeDebugger') | Should -BeTrue
        $verify.Contains('Save-CleanKdConsoleOutput -Process $script:kdProc -OutFile $kdConsoleOut -ErrFile $kdConsoleErr') | Should -BeTrue
    }

    It 'uploads the probe summary and console files with the clean verify artifacts and the Release' {
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $buildYml | Should -Match 'verify-clean-out/micpe-kd-probe\.txt'
        $buildYml | Should -Match 'verify-clean-out/micpe-kd-console\.out'
        $buildYml | Should -Match 'verify-clean-out/micpe-kd-console\.err'
        $buildYml | Should -Match 'verify-clean-out/micpe-kd-probe-\*'
        $buildYml | Should -Match "'micpe-kd-probe\.txt'"
        $buildYml | Should -Match "'micpe-kd-console\.out'"
    }

    It 'writes the probe summary and console tails into micpe-bugcheck.txt when the KD log is missing' {
        $probe = Join-Path $script:r27Work 'micpe-kd-probe.txt'
        Set-Content -LiteralPath $probe -Value @('KD launch probe (round 27, fake TCP listener)', 'variant baseline: EXITED fast (exit -2147024809)') -Encoding ASCII
        $cout = Join-Path $script:r27Work 'micpe-kd-console.out'
        Set-Content -LiteralPath $cout -Value @('Microsoft (R) Windows Debugger Version 10.0.26100.1 AMD64', 'Waiting to reconnect...') -Encoding utf8
        $cerr = Join-Path $script:r27Work 'micpe-kd-console.err'
        Set-Content -LiteralPath $cerr -Value @('') -Encoding utf8
        $missingLog = Join-Path $script:r27Work 'no-such-kd.log'
        $result = Invoke-CleanCrashDumpCapture -QemuImgPath 'C:\fake\qemu-img.exe' -WorkDir $script:r27Work `
            -KdLogPath $missingLog -KdProbePath $probe -KdConsoleOutPath $cout -KdConsoleErrPath $cerr
        $result.BugCheck | Should -BeNullOrEmpty
        $report = Get-Content -LiteralPath (Join-Path $script:r27Work 'micpe-bugcheck.txt') -Raw
        $report | Should -Match 'KD launch probe \(round 27, fake TCP listener\)'
        $report | Should -Match 'variant baseline: EXITED fast \(exit -2147024809\)'
        $report | Should -Match 'KD console tail \(micpe-kd-console\.out'
        $report | Should -Match 'Waiting to reconnect'
    }
}

Describe 'Round 28 KD probe winner wiring' {
    BeforeAll {
        # Same dot-source pattern as the round 27 block: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r28Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r28-$(Get-Random)"
        $script:r28Share = Join-Path $script:r28Dir 'share'
        New-Item -ItemType Directory -Path $script:r28Share -Force | Out-Null
        $script:r28Iso = Join-Path $script:r28Dir 'test.iso'
        New-Item -ItemType File -Path $script:r28Iso -Force | Out-Null
        $script:r28Work = Join-Path $script:r28Dir 'work'
        New-Item -ItemType Directory -Path $script:r28Work -Force | Out-Null
        $script:r28Code = Join-Path $script:r28Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r28Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r28Iso -OvmfPath $script:r28Code -WorkDir $script:r28Work
        $script:r28Pwsh = (Get-Process -Id $PID).Path
        $script:r28KdLog = Join-Path $script:r28Work 'micpe-kd.log'
        $script:r28KdInit = Join-Path $script:r28Work 'kd-init.txt'
    }

    It 'returns the argv variant (not the probe label) when kd.exe wins' {
        # Round 27 bug: the probe returned the winning LABEL ('kd')
        # as Variant, and Start-CleanKdSession's ValidateSet rightly
        # rejected it ('kd' is a binary choice, not an argv shape),
        # so the real session never started. The probe must return
        # the argv variant ('baseline' for the kd winner) with the
        # kd.exe path -- the exact value that reaches the session.
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'the fake kd.exe is a Python script with a shebang; it only executes directly on Linux. The wiring is still covered by the session-variant rejection test below'
        }
        $sdk = Join-Path $script:r28Work 'fake-sdk'
        New-Item -ItemType Directory -Path $sdk -Force | Out-Null
        # Fake cdb.exe: a symlink to pwsh, which rejects the unknown
        # -k switch and exits fast (round 27 behaviour). Fake kd.exe:
        # a Python script that ignores its argv and sleeps, so the
        # kd variant is the first survivor.
        $fakeCdb = Join-Path $sdk 'cdb.exe'
        New-Item -ItemType SymbolicLink -Path $fakeCdb -Target $script:r28Pwsh | Out-Null
        $fakeKd = Join-Path $sdk 'kd.exe'
        Set-Content -LiteralPath $fakeKd -Value @('#!/usr/bin/env python3', 'import time', 'time.sleep(30)') -Encoding ascii
        chmod +x $fakeKd
        $result = Invoke-CleanKdProbe -WorkDir $script:r28Work -KdLogPath $script:r28KdLog -InitScriptPath $script:r28KdInit `
            -ProbePort 50197 -ObserveSeconds 2 -CdbPath $fakeCdb
        $result.Label | Should -Be 'kd'
        $result.Variant | Should -Be 'baseline'
        $result.DebuggerPath | Should -Be $fakeKd
        $summary = Get-Content -LiteralPath $result.SummaryPath -Raw
        $summary | Should -Match 'result: variant kd \(.*kd\.exe\) selected for the real session'
        # The returned Variant must be accepted downstream: this is
        # the exact value Start-CleanKdSession hands to
        # Get-CleanKdArgList, so it must not throw here.
        { Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r28Work -KdLogPath $script:r28KdLog -InitScriptPath $script:r28KdInit -Variant $result.Variant } | Should -Not -Throw
    }

    It 'rejects the kd label as a session variant (the probe translates it first)' {
        # The session takes an argv variant; 'kd' is a probe label
        # (binary choice), not an argv shape. If the probe ever
        # handed 'kd' to the session again, this must fail loudly
        # instead of dying silently in CI.
        { Start-CleanKdSession -KdPort '50001' -WorkDir $script:r28Work -KdLogPath $script:r28KdLog -InitScriptPath $script:r28KdInit `
            -DebuggerPath $script:r28Pwsh -Variant 'kd' -StartupWaitSec 1 } | Should -Throw
    }

    It 'uses the real ISO file name in checksums.sha256' {
        # Round 27: checksums.sha256 said MICPE.iso while the
        # Release asset is MICPE-clean.iso (hashes matched, names
        # did not). The name must come from the built ISO path, not
        # a hardcoded string.
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $buildYml.Contains('$(Split-Path -Leaf $iso)') | Should -BeTrue
        $buildYml.Contains('"$isoHash  MICPE.iso"') | Should -BeFalse
    }
}

Describe 'Round 29 no-KD control pass' {
    BeforeAll {
        # Same dot-source pattern as the round 27/28 blocks: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r29Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r29-$(Get-Random)"
        $script:r29Share = Join-Path $script:r29Dir 'share'
        New-Item -ItemType Directory -Path $script:r29Share -Force | Out-Null
        $script:r29Iso = Join-Path $script:r29Dir 'test.iso'
        New-Item -ItemType File -Path $script:r29Iso -Force | Out-Null
        $script:r29Work = Join-Path $script:r29Dir 'work'
        New-Item -ItemType Directory -Path $script:r29Work -Force | Out-Null
        $script:r29Code = Join-Path $script:r29Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r29Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r29Iso -OvmfPath $script:r29Code -WorkDir $script:r29Work
        # Round 28 shape: the debugger connected, then the transport
        # dropped -- no bugcheck banner, no breakpoint. The report
        # must still name the debugger that actually ran.
        $script:r29KdLogConnected = @'
Microsoft (R) Windows Debugger Version 10.0.26100.9457 AMD64
Copyright (c) Microsoft Corporation. All rights reserved.

Connected to Windows 10 22621 x64 target at (Thu Nov 26 08:37:38.920 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
Windows 10 Kernel Version 22621 MP (1 procs) Free x64
Edition build lab: 22621.1.amd64fre.ni_release.220506-1250
Kernel base = 0xfffff804`6fa00000 PsLoadedModuleList = 0xfffff804`70613450
System Uptime: 0 days 0:00:00.016
... Retry sending the same data packet for 64 times.
The transport connection between host kernel debugger and target Windows seems lost.
'@
    }

    It 'formats the three monitor responses as report lines, dropping the prompt and blank lines' {
        $lines = Format-CleanMonitorStatus -InfoStatus "VM status: paused (running)`n(qemu)" `
            -InfoRegisters "rax=0000000000000000 rcx=000000000000005a`nrip=0000000000000000`n(qemu)" `
            -InfoCpus "CPU #0: thread_id=12345`n(qemu)"
        ($lines -join "`n") | Should -Match 'monitor info status:'
        ($lines -join "`n") | Should -Match 'VM status: paused \(running\)'
        ($lines -join "`n") | Should -Match 'monitor info registers:'
        ($lines -join "`n") | Should -Match 'rax=0000000000000000 rcx=000000000000005a'
        ($lines -join "`n") | Should -Match 'monitor info cpus:'
        ($lines -join "`n") | Should -Match 'CPU #0: thread_id=12345'
        ($lines -join "`n") | Should -Not -Match '\(qemu\)'
    }

    It 'reports (no response) for a monitor query that said nothing' {
        $lines = Format-CleanMonitorStatus -InfoStatus '' -InfoRegisters $null -InfoCpus "  `n"
        ($lines -join "`n") | Should -Match 'monitor info status:\s*\n  \(no response\)'
        ($lines -join "`n") | Should -Match 'monitor info registers:\s*\n  \(no response\)'
        ($lines -join "`n") | Should -Match 'monitor info cpus:\s*\n  \(no response\)'
    }

    It 'writes the monitor status into micpe-bugcheck.txt' {
        $result = Invoke-CleanCrashDumpCapture -QemuImgPath 'C:\fake\qemu-img.exe' -WorkDir $script:r29Work `
            -MonitorStatus @('monitor info status:', '  VM status: paused (running)', 'monitor info registers:', '  rax=0000000000000000')
        $result.BugCheck | Should -BeNullOrEmpty
        $report = Get-Content -LiteralPath (Join-Path $script:r29Work 'micpe-bugcheck.txt') -Raw
        $report | Should -Match '--- QEMU monitor status \(queried before quit\) ---'
        $report | Should -Match 'VM status: paused \(running\)'
    }

    It 'omits the monitor section when no monitor status was captured' {
        $result = Invoke-CleanCrashDumpCapture -QemuImgPath 'C:\fake\qemu-img.exe' -WorkDir $script:r29Work
        $result.BugCheck | Should -BeNullOrEmpty
        $report = Get-Content -LiteralPath (Join-Path $script:r29Work 'micpe-bugcheck.txt') -Raw
        $report | Should -Not -Match 'QEMU monitor status'
    }

    It 'names the debugger that actually ran in the KD report header' {
        $kdLog = Join-Path $script:r29Work 'micpe-kd-connected.log'
        Set-Content -LiteralPath $kdLog -Value $script:r29KdLogConnected -Encoding utf8
        $result = Invoke-CleanCrashDumpCapture -QemuImgPath 'C:\fake\qemu-img.exe' -WorkDir $script:r29Work -KdLogPath $kdLog -KdDebuggerName 'kd.exe'
        $result.BugCheck | Should -BeNullOrEmpty
        $report = Get-Content -LiteralPath (Join-Path $script:r29Work 'micpe-bugcheck.txt') -Raw
        $report | Should -Match '--- live KD session \(kd\.exe\) ---'
        $report | Should -Match 'live KD: kd\.exe did connect to the guest'
        # The round 28 report still said "round 26, cdb.exe" while
        # the session ran kd.exe; the stale label must be gone.
        $report | Should -Not -Match 'round 26, cdb\.exe'
    }

    It 'falls back to a generic debugger name when no session ran' {
        $kdLog = Join-Path $script:r29Work 'micpe-kd-connected-noname.log'
        Set-Content -LiteralPath $kdLog -Value $script:r29KdLogConnected -Encoding utf8
        $result = Invoke-CleanCrashDumpCapture -QemuImgPath 'C:\fake\qemu-img.exe' -WorkDir $script:r29Work -KdLogPath $kdLog
        $result.BugCheck | Should -BeNullOrEmpty
        $report = Get-Content -LiteralPath (Join-Path $script:r29Work 'micpe-bugcheck.txt') -Raw
        $report | Should -Match '--- live KD session ---'
        $report | Should -Match 'live KD: the debugger did connect to the guest'
        $report | Should -Not -Match 'live KD session \('
    }

    It 'queries the monitor before quit and before the guest-memory dump' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        # The main-flow finally is the last 'finally {' in the file.
        $finallyBlock = $verify.Substring($verify.LastIndexOf('finally {'))
        $finallyBlock.IndexOf("'info status'") | Should -BeLessThan $finallyBlock.IndexOf("'quit'")
        $finallyBlock.IndexOf("'info registers'") | Should -BeLessThan $finallyBlock.IndexOf("'quit'")
        # Round 30: 'info vcpus' is an unknown command on this QEMU
        # (both round 29 passes said so); the query is 'info cpus'.
        $finallyBlock.IndexOf("'info cpus'") | Should -BeLessThan $finallyBlock.IndexOf("'quit'")
        $finallyBlock.IndexOf("'info vcpus'") | Should -Be -1
        # The status query sits at the top of the finally, ahead of
        # the ELF dump, so it runs even when the dump throws.
        $finallyBlock.IndexOf('Format-CleanMonitorStatus') | Should -BeLessThan $finallyBlock.IndexOf('Invoke-CleanGuestMemoryDump')
    }

    It 'records the debugger binary on the live KD session process' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $session = $verify.Substring($verify.IndexOf('function Start-CleanKdSession'))
        $session.Contains("Add-Member -NotePropertyName 'KdDebuggerName'") | Should -BeTrue
    }

    It 'passes the debugger name and the monitor status into the capture' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify.Contains('-KdDebuggerName $kdDebuggerName -MonitorStatus @($monitorStatusLines)') | Should -BeTrue
    }

    It 'runs the verify twice in the workflow: KD pass as the gate, no-KD control as the diagnosis' {
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $verifyStep = $buildYml.Substring($buildYml.IndexOf('- name: Verify clean build in QEMU'))
        $verifyStep = $verifyStep.Substring(0, $verifyStep.IndexOf('- name: Verify (static)'))
        # Same ISO, same QEMU, same timing; the control pass only adds
        # -NoKdSession (no debugger attaches, probe skipped) and its
        # own WorkDir so the evidence never overwrites the KD pass.
        $verifyStep.Contains('-WorkDir $kdWorkDir') | Should -BeTrue
        $verifyStep.Contains('-WorkDir $controlWorkDir -NoKdSession') | Should -BeTrue
        $verifyStep.IndexOf('-WorkDir $kdWorkDir') | Should -BeLessThan $verifyStep.IndexOf('-WorkDir $controlWorkDir -NoKdSession')
        $verifyStep.Contains('verify-clean-out-control') | Should -BeTrue
        # Only the KD pass decides the step: the control runs even
        # when the KD pass failed, and the step throws only on the KD
        # pass outcome.
        $verifyStep.Contains('if ($kdFailed)') | Should -BeTrue
        $verifyStep.Contains('clean QEMU verify (control pass, no KD) failed:') | Should -BeTrue
    }

    It 'uploads the control pass evidence with the clean verify artifacts' {
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $buildYml | Should -Match 'verify-clean-out-control/screenshots/\*\.ppm'
        $buildYml | Should -Match 'verify-clean-out-control/micpe-bugcheck\.txt'
        $buildYml | Should -Match 'verify-clean-out-control/micpe-qemu\.log'
    }

    It 'attaches the control pass evidence to the Release under distinct names' {
        # The KD pass already owns shot-01..07.png and
        # micpe-bugcheck.txt, so the control files are renamed to
        # avoid asset collisions.
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $buildYml | Should -Match 'shot-control-'
        $buildYml | Should -Match 'micpe-bugcheck-control\.txt'
    }
}

Describe 'Round 30 KD transport drop: symbol pre-stage and init echo' {
    BeforeAll {
        # Same dot-source pattern as the round 27-29 blocks: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r30Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r30-$(Get-Random)"
        $script:r30Share = Join-Path $script:r30Dir 'share'
        New-Item -ItemType Directory -Path $script:r30Share -Force | Out-Null
        $script:r30Iso = Join-Path $script:r30Dir 'test.iso'
        New-Item -ItemType File -Path $script:r30Iso -Force | Out-Null
        $script:r30Work = Join-Path $script:r30Dir 'work'
        New-Item -ItemType Directory -Path $script:r30Work -Force | Out-Null
        $script:r30Code = Join-Path $script:r30Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r30Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r30Iso -OvmfPath $script:r30Code -WorkDir $script:r30Work
        $script:r30KdInit = Join-Path $script:r30Work 'kd-init.txt'
        # Round 29 micpe-kd.log shape: connected, then the transport
        # retry storm, no script output at all. The round 30 markers
        # must be readable from exactly this shape with the echoes
        # inserted at the right places.
        $script:r30KdLogDrop = @'
Microsoft (R) Windows Debugger Version 10.0.26100.9457 AMD64
Copyright (c) Microsoft Corporation. All rights reserved.

Connected to Windows 10 22621 x64 target at (Thu Nov 26 10:25:21.403 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
Windows 10 Kernel Version 22621 MP (1 procs) Free x64
Edition build lab: 22621.1.amd64fre.ni_release.220506-1250
Kernel base = 0xfffff802`76600000 PsLoadedModuleList = 0xfffff802`77213450
System Uptime: 0 days 0:00:00.015
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
... Retry sending the same data packet for 64 times.
The transport connection between host kernel debugger and target Windows seems lost.
DBGHELP: Timeout to store: d:\a\mic-pe\mic-pe\verify-clean-out\kd-symbols*https://msdl.microsoft.com/download/symbols
'@
    }

    It 'writes the init script with echo markers around bu and g, in order (round 34)' {
        # Round 34: the breakpoint is back. The markers must bracket
        # the commands that matter: START first, then bu/bl/BU
        # ISSUED, then g, then G ISSUED last. G ISSUED only prints
        # if a later break-in resumes the script tail -- its
        # absence with BU ISSUED present does NOT mean `g` never
        # got through (round 20: BU ISSUED present, G ISSUED
        # absent, yet the target resumed and hit the shutdown
        # breakpoint).
        Write-CleanKdInitScript -InitScriptPath $script:r30KdInit
        $init = Get-Content -LiteralPath $script:r30KdInit
        $init[0] | Should -Be '.echo *** KD-INIT START ***'
        $init[1] | Should -Match 'bu nt!KeBugCheckEx'
        # Round 18 (seed rerun 18): two shutdown breakpoints sit
        # between the KeBugCheckEx one and `bl`; round 24 adds the
        # `bu nt!PspExitProcess` process-exit breakpoint after
        # them. Round 31 deletes the wininit panic breakpoint, the
        # `sxe ld:wininit` trap and the bare `ld wininit` (nine
        # rounds deferred, zero产出), so NtTerminateProcess sits at
        # index 5 and the script is 11 lines (round 44: return breakpoint deleted; NtLoadKey entry at index 6; round 40: NtLoadKey at index 6).
        $init[2] | Should -Match 'bu nt!NtShutdownSystem'
        $init[3] | Should -Match 'bu nt!HalpPowerWriteResetCommand'
        $init[4] | Should -Match 'bu nt!PspExitProcess'
        $init[5] | Should -Match 'bu nt!NtTerminateProcess'
        $init[7] | Should -Be 'bl'
        $init[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $init[9] | Should -Be 'g'
        $init[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
        $init.Count | Should -Be 11
    }

    It 'locates symchk.exe next to cdb.exe and returns null without it' {
        $sdk = Join-Path $script:r30Work 'fake-sdk-r30'
        New-Item -ItemType Directory -Path $sdk -Force | Out-Null
        $fakeCdb = Join-Path $sdk 'cdb.exe'
        New-Item -ItemType File -Path $fakeCdb -Force | Out-Null
        Get-CleanSymchkPath -CdbPath $fakeCdb | Should -BeNullOrEmpty
        $fakeSymchk = Join-Path $sdk 'symchk.exe'
        New-Item -ItemType File -Path $fakeSymchk -Force | Out-Null
        Get-CleanSymchkPath -CdbPath $fakeCdb | Should -Be $fakeSymchk
        Get-CleanSymchkPath -CdbPath '' | Should -BeNullOrEmpty
    }

    It 'detects a cached kernel PDB in a GUID subfolder and reports an empty cache as cold' {
        # Round 32: the cached file is ntkrnlmp.pdb, not ntoskrnl.pdb
        # (round 31: symchk exit 0, PDB Matched TRUE, PdbFilename
        # ...\ntkrnlmp.pdb -- the round 30 check looked for
        # ntoskrnl.pdb and reported a false 'not cached').
        $cache = Join-Path $script:r30Work 'kd-symbols-test'
        Test-CleanSymbolCache -CacheDir $cache | Should -BeFalse
        New-Item -ItemType Directory -Path $cache -Force | Out-Null
        Test-CleanSymbolCache -CacheDir $cache | Should -BeFalse
        $guidDir = Join-Path $cache 'ntkrnlmp.pdb\A1B2C3D4E5F60718293A4B5C6D7E8F90A1'
        New-Item -ItemType Directory -Path $guidDir -Force | Out-Null
        New-Item -ItemType File -Path (Join-Path $guidDir 'ntkrnlmp.pdb') -Force | Out-Null
        Test-CleanSymbolCache -CacheDir $cache | Should -BeTrue
        # A uniprocessor kernel still records ntoskrnl.pdb; the
        # fallback must keep working.
        $cache2 = Join-Path $script:r30Work 'kd-symbols-test-nt'
        $guidDir2 = Join-Path $cache2 'ntoskrnl.pdb\A1B2C3D4E5F60718293A4B5C6D7E8F90A1'
        New-Item -ItemType Directory -Path $guidDir2 -Force | Out-Null
        New-Item -ItemType File -Path (Join-Path $guidDir2 'ntoskrnl.pdb') -Force | Out-Null
        Test-CleanSymbolCache -CacheDir $cache2 | Should -BeTrue
    }

    It 'reads the init echo markers from a connected-but-dropped KD log' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r30KdLogDrop
        $parsed.Connected | Should -BeTrue
        $parsed.BugCheck | Should -BeNullOrEmpty
        $parsed.InitStarted | Should -BeTrue
        $parsed.InitBuIssued | Should -BeTrue
        $parsed.InitGIssued | Should -BeFalse
        # Round 21 (seed rerun 21): the old reason claimed `g` never
        # issued whenever G ISSUED was absent -- round 20 disproved
        # it (BU ISSUED present, G ISSUED absent, yet the target
        # resumed and hit the shutdown breakpoint). BU ISSUED is
        # the line right before `g`, so reaching it means the
        # script reached `g`; the G ISSUED marker only prints if a
        # later break-in resumes the script tail.
        $parsed.Reason | Should -Match 'reached g'
        $parsed.Reason | Should -Not -Match 'g was never issued'
    }

    It 'keeps the round 26 reason for a log with no init markers (pre-round-30 logs)' {
        $parsed = ConvertFrom-CleanKdLog -Content @'
Microsoft (R) Windows Debugger Version 10.0.26100.9457 AMD64
Connected to Windows 10 22621 x64 target at (Thu Nov 26 08:37:38.920 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
... Retry sending the same data packet for 64 times.
The transport connection between host kernel debugger and target Windows seems lost.
'@
        $parsed.Connected | Should -BeTrue
        $parsed.InitStarted | Should -BeFalse
        $parsed.InitBuIssued | Should -BeFalse
        $parsed.InitGIssued | Should -BeFalse
        $parsed.Reason | Should -Match 'breakpoint never fired'
    }

    It 'pre-stages ntkrnlmp.pdb with fake wimlib and symchk and writes the summary' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'the fake wimlib/symchk are Python scripts with shebangs; they only execute directly on Linux'
        }
        $fakeWim = Join-Path $script:r30Work 'fake-boot.wim'
        New-Item -ItemType File -Path $fakeWim -Force | Out-Null
        $bin = Join-Path $script:r30Work 'fake-bin'
        New-Item -ItemType Directory -Path $bin -Force | Out-Null
        # Fake wimlib-imagex: `extract <wim> 1 \Windows\System32\ntoskrnl.exe --dest-dir=<dir>`
        # drops a dummy ntoskrnl.exe in the dest dir.
        $fakeWimlib = Join-Path $bin 'wimlib-imagex'
        Set-Content -LiteralPath $fakeWimlib -Value @(
            '#!/usr/bin/env python3'
            'import sys, os'
            'dest = [a for a in sys.argv if a.startswith("--dest-dir=")][0][len("--dest-dir="):]'
            'os.makedirs(dest, exist_ok=True)'
            'open(os.path.join(dest, "ntoskrnl.exe"), "wb").write(b"FAKE-NTOSKRNL")'
        ) -Encoding ascii
        chmod +x $fakeWimlib
        # Fake symchk: `/v <ntoskrnl.exe> /s SRV*<cache>*https://msdl...`
        # plants ntkrnlmp.pdb in the cache the way the real symchk does
        # (a GUID-named subfolder under ntkrnlmp.pdb -- round 32: the
        # multiprocessor kernel records ntkrnlmp.pdb, not ntoskrnl.pdb).
        $fakeSymchk = Join-Path $bin 'symchk'
        Set-Content -LiteralPath $fakeSymchk -Value @(
            '#!/usr/bin/env python3'
            'import sys, os'
            'sym = sys.argv[sys.argv.index("/s") + 1]'
            'cache = sym.split("*")[1]'
            'd = os.path.join(cache, "ntkrnlmp.pdb", "A1B2C3D4E5F60718293A4B5C6D7E8F90A1")'
            'os.makedirs(d, exist_ok=True)'
            'open(os.path.join(d, "ntkrnlmp.pdb"), "wb").write(b"FAKE-PDB")'
        ) -Encoding ascii
        chmod +x $fakeSymchk
        $work = Join-Path $script:r30Work 'prestage-work'
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $result = Invoke-CleanSymbolPrestage -BootWimPath $fakeWim -WorkDir $work -SymchkPath $fakeSymchk -WimlibPath $fakeWimlib -TimeoutSec 30
        $result.Success | Should -BeTrue
        $result.PdbPath | Should -Match 'ntkrnlmp\.pdb'
        Test-Path -LiteralPath $result.SummaryPath | Should -BeTrue
        $summary = Get-Content -LiteralPath $result.SummaryPath -Raw
        $summary | Should -Match 'outcome: cached'
        $summary | Should -Match 'kernel pdb: .*ntkrnlmp\.pdb'
        # Second call: already cached, no download needed.
        $again = Invoke-CleanSymbolPrestage -BootWimPath $fakeWim -WorkDir $work -SymchkPath $fakeSymchk -WimlibPath $fakeWimlib -TimeoutSec 30
        $again.Success | Should -BeTrue
        $again.Reason | Should -Match 'already in the local cache'
    }

    It 'reports a failed symchk as not cached without throwing' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'the fake wimlib/symchk are Python scripts with shebangs; they only execute directly on Linux'
        }
        $fakeWim = Join-Path $script:r30Work 'fake-boot2.wim'
        New-Item -ItemType File -Path $fakeWim -Force | Out-Null
        $bin = Join-Path $script:r30Work 'fake-bin2'
        New-Item -ItemType Directory -Path $bin -Force | Out-Null
        $fakeWimlib = Join-Path $bin 'wimlib-imagex'
        Set-Content -LiteralPath $fakeWimlib -Value @(
            '#!/usr/bin/env python3'
            'import sys, os'
            'dest = [a for a in sys.argv if a.startswith("--dest-dir=")][0][len("--dest-dir="):]'
            'os.makedirs(dest, exist_ok=True)'
            'open(os.path.join(dest, "ntoskrnl.exe"), "wb").write(b"FAKE-NTOSKRNL")'
        ) -Encoding ascii
        chmod +x $fakeWimlib
        # Fake symchk that fails: exit 1, no PDB planted.
        $fakeSymchk = Join-Path $bin 'symchk'
        Set-Content -LiteralPath $fakeSymchk -Value @('#!/usr/bin/env python3', 'import sys', 'sys.exit(1)') -Encoding ascii
        chmod +x $fakeSymchk
        $work = Join-Path $script:r30Work 'prestage-work-fail'
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        # A scriptblock runs in a child scope, so the result is
        # captured through a hashtable (assignment inside the block
        # would not reach the outer $result).
        $out = @{}
        { $out.Result = Invoke-CleanSymbolPrestage -BootWimPath $fakeWim -WorkDir $work -SymchkPath $fakeSymchk -WimlibPath $fakeWimlib -TimeoutSec 30 } | Should -Not -Throw
        $result = $out.Result
        $result.Success | Should -BeFalse
        $result.Reason | Should -Match 'symchk exited 1'
        Test-Path -LiteralPath $result.SummaryPath | Should -BeTrue
        (Get-Content -LiteralPath $result.SummaryPath -Raw) | Should -Match 'outcome: not cached'
    }

    It 'skips the pre-stage without throwing when no boot.wim path is given' {
        $work = Join-Path $script:r30Work 'prestage-work-nowskim'
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        # A scriptblock runs in a child scope, so the result is
        # captured through a hashtable (assignment inside the block
        # would not reach the outer $result).
        $out = @{}
        { $out.Result = Invoke-CleanSymbolPrestage -WorkDir $work -TimeoutSec 30 } | Should -Not -Throw
        $result = $out.Result
        $result.Success | Should -BeFalse
        $result.Reason | Should -Match 'no boot.wim path'
        Test-Path -LiteralPath $result.SummaryPath | Should -BeTrue
    }

    It 'writes the pre-stage summary into micpe-bugcheck.txt and reports the init markers' {
        $kdLog = Join-Path $script:r30Work 'micpe-kd-drop.log'
        Set-Content -LiteralPath $kdLog -Value $script:r30KdLogDrop -Encoding utf8
        $summary = Join-Path $script:r30Work 'micpe-symbol-prestage.txt'
        Set-Content -LiteralPath $summary -Value @('symbol pre-stage (round 34: ntkrnlmp.pdb into the local KD symbol cache)', 'outcome: cached', 'reason: symchk fetched the kernel PDB (ntkrnlmp.pdb) into the local cache (the KD session will not download it live)', 'cache: C:\fake\kd-symbols', 'kernel pdb: C:\fake\kd-symbols\ntkrnlmp.pdb\A1B2C3D4E5F60718293A4B5C6D7E8F90A1\ntkrnlmp.pdb') -Encoding utf8
        $result = Invoke-CleanCrashDumpCapture -QemuImgPath 'C:\fake\qemu-img.exe' -WorkDir $script:r30Work -KdLogPath $kdLog -KdDebuggerName 'kd.exe' -SymbolPrestagePath $summary
        $result.BugCheck | Should -BeNullOrEmpty
        $report = Get-Content -LiteralPath (Join-Path $script:r30Work 'micpe-bugcheck.txt') -Raw
        $report | Should -Match '--- symbol pre-stage \(round 34, ntkrnlmp\.pdb\) ---'
        $report | Should -Match 'outcome: cached'
        $report | Should -Match 'live KD init script: started=True, bu-issued=True, g-issued=False'
        $report | Should -Match 'reached g'
    }

    It 'omits the pre-stage section when no summary file exists' {
        $result = Invoke-CleanCrashDumpCapture -QemuImgPath 'C:\fake\qemu-img.exe' -WorkDir $script:r30Work -SymbolPrestagePath (Join-Path $script:r30Work 'no-such-summary.txt')
        $result.BugCheck | Should -BeNullOrEmpty
        $report = Get-Content -LiteralPath (Join-Path $script:r30Work 'micpe-bugcheck.txt') -Raw
        $report | Should -Not -Match 'symbol pre-stage'
    }

    It 'passes BootWimPath to the KD pass only, not the control pass, in the workflow' {
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $verifyStep = $buildYml.Substring($buildYml.IndexOf('- name: Verify clean build in QEMU'))
        $verifyStep = $verifyStep.Substring(0, $verifyStep.IndexOf('- name: Verify (static)'))
        # The KD pass is the gate: it pre-stages symbols from the
        # boot.wim the Build step exported as BOOT_WIM_PATH.
        $verifyStep.Contains('-BootWimPath $bootWim') | Should -BeTrue
        $verifyStep.Contains('$bootWim = if ($env:BOOT_WIM_PATH)') | Should -BeTrue
        # The control pass must stay identical to round 29: no
        # pre-stage, no BootWimPath (its evidence is the no-KD
        # baseline, and the pre-stage is KD-only by design).
        $controlCall = $verifyStep.Substring($verifyStep.IndexOf('-WorkDir $controlWorkDir -NoKdSession'))
        $controlCall.Contains('-BootWimPath') | Should -BeFalse
    }

    It 'uploads the pre-stage summary with the clean verify artifacts' {
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $buildYml | Should -Match 'verify-clean-out/micpe-symbol-prestage\.txt'
    }
}

Describe 'Round 33 TCP rollback (round 31-32 pipe transport removed)' {
    BeforeAll {
        # Same dot-source pattern as the round 27-30 blocks: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r31Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r31-$(Get-Random)"
        $script:r31Share = Join-Path $script:r31Dir 'share'
        New-Item -ItemType Directory -Path $script:r31Share -Force | Out-Null
        $script:r31Iso = Join-Path $script:r31Dir 'test.iso'
        New-Item -ItemType File -Path $script:r31Iso -Force | Out-Null
        $script:r31Work = Join-Path $script:r31Dir 'work'
        New-Item -ItemType Directory -Path $script:r31Work -Force | Out-Null
        $script:r31Code = Join-Path $script:r31Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r31Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r31Iso -OvmfPath $script:r31Code -WorkDir $script:r31Work
        $script:r31Pwsh = (Get-Process -Id $PID).Path
        $script:r31KdLog = Join-Path $script:r31Work 'micpe-kd.log'
        $script:r31KdInit = Join-Path $script:r31Work 'kd-init.txt'
    }

    It 'builds a TCP connect string for the baseline variant' {
        # Round 33: the pipe connect string is gone with the round
        # 31-32 pipe experiment -- the session is TCP again.
        $argv = Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r31Work -KdLogPath $script:r31KdLog -InitScriptPath $script:r31KdInit -Variant 'baseline'
        $argv[1] | Should -Be 'com:ipport=50001,port=127.0.0.1'
        ($argv -join ' ') | Should -Not -Match 'com:pipe|\\\\\.\\pipe'
    }

    It 'accepts baud as a session variant again' {
        # Round 33: baud is back with the TCP chardev. pwsh rejects
        # the -k switch and exits fast, so the session returns null
        # (no debugger attached) -- but it must NOT throw on the
        # variant itself, the way the round 31 ValidateSet did.
        $proc = Start-CleanKdSession -KdPort '50001' -WorkDir $script:r31Work -KdLogPath $script:r31KdLog -InitScriptPath $script:r31KdInit -DebuggerPath $script:r31Pwsh -Variant 'baud' -StartupWaitSec 1
        $proc | Should -BeNullOrEmpty
    }

    It 'wires the QEMU serial port to TCP for serial and to none for kdnet, while the monitor stays on TCP' {
        # Round 34: the -serial argument is conditional on the
        # transport -- kdnet has no serial chardev at all ('none'),
        # serial keeps the TCP chardev. The bare pipe name (round
        # 32) and the full \\.\pipe\ path (round 31) are both gone.
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify.Contains("if (`$KdTransport -eq 'kdnet') { 'none' }") | Should -BeTrue
        $verify.Contains("`"tcp:127.0.0.1:`$KdPort,server,nowait`"") | Should -BeTrue
        $verify.Contains("'-serial', `"pipe:") | Should -BeFalse
        $verify.Contains("'-monitor', `"tcp:127.0.0.1:`$MonitorPort,server,nowait`"") | Should -BeTrue
    }

    It 'names the fake TCP listener in the probe summary (fake pwsh cdb)' {
        # pwsh as the "cdb": every variant dies on the unknown -k
        # switch, so the probe reports none alive -- but the summary
        # must say the peer was a TCP listener, not a pipe server.
        $result = Invoke-CleanKdProbe -WorkDir $script:r31Work -KdLogPath $script:r31KdLog -InitScriptPath $script:r31KdInit `
            -ProbePort 50196 -ObserveSeconds 2 -CdbPath $script:r31Pwsh
        $result.Variant | Should -BeNullOrEmpty
        $summary = Get-Content -LiteralPath $result.SummaryPath -Raw
        $summary.Contains('KD launch probe (round 27, fake TCP listener') | Should -BeTrue
        $summary.Contains('fake listener: 127.0.0.1:50196') | Should -BeTrue
        $summary.Contains('fake pipe server') | Should -BeFalse
    }

    It 'records symchk diagnostics in the summary when symchk exits 0 without planting a PDB' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'the fake wimlib/symchk are Python scripts with shebangs; they only execute directly on Linux'
        }
        $fakeWim = Join-Path $script:r31Work 'fake-boot.wim'
        New-Item -ItemType File -Path $fakeWim -Force | Out-Null
        $bin = Join-Path $script:r31Work 'fake-bin'
        New-Item -ItemType Directory -Path $bin -Force | Out-Null
        # Fake wimlib-imagex: drops a dummy ntoskrnl.exe (13 bytes)
        # in the dest dir.
        $fakeWimlib = Join-Path $bin 'wimlib-imagex'
        Set-Content -LiteralPath $fakeWimlib -Value @(
            '#!/usr/bin/env python3'
            'import sys, os'
            'dest = [a for a in sys.argv if a.startswith("--dest-dir=")][0][len("--dest-dir="):]'
            'os.makedirs(dest, exist_ok=True)'
            'open(os.path.join(dest, "ntoskrnl.exe"), "wb").write(b"FAKE-NTOSKRNL")'
        ) -Encoding ascii
        chmod +x $fakeWimlib
        # Fake symchk: prints known lines to both streams, exits 0,
        # plants NO pdb -- the round 30 failure shape. Round 30
        # reported only 'exited 0 but no PDB'; the summary must now
        # carry the command line, exit code, input size and both
        # output tails so the next check round can tell a wrong path
        # from a wrong cache directory from a silent no-op.
        $fakeSymchk = Join-Path $bin 'symchk'
        Set-Content -LiteralPath $fakeSymchk -Value @(
            '#!/usr/bin/env python3'
            'import sys'
            'print("SYMCHK-FAKE-OUT")'
            'print("SYMCHK-FAKE-ERR", file=sys.stderr)'
        ) -Encoding ascii
        chmod +x $fakeSymchk
        $work = Join-Path $script:r31Work 'prestage-work-diag'
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $result = Invoke-CleanSymbolPrestage -BootWimPath $fakeWim -WorkDir $work -SymchkPath $fakeSymchk -WimlibPath $fakeWimlib -TimeoutSec 30
        $result.Success | Should -BeFalse
        $result.Reason | Should -Match 'symchk exited 0 but no ntkrnlmp\.pdb'
        $summary = Get-Content -LiteralPath $result.SummaryPath -Raw
        $summary | Should -Match 'outcome: not cached'
        $summary | Should -Match '--- symchk diagnostics \(round 34\) ---'
        $summary | Should -Match 'symchk command:'
        $summary | Should -Match 'symchk exit code: 0'
        $summary | Should -Match 'ntoskrnl.exe bytes: 13'
        $summary | Should -Match 'SYMCHK-FAKE-OUT'
        $summary | Should -Match 'SYMCHK-FAKE-ERR'
    }

    It 'uploads the pre-stage summary with the Release extras, not only the artifacts' {
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        # Scope to the Release extras foreach: the artifact list
        # already has the file (round 30), but the Release list did
        # not, so it never reached the Release. The bare quoted
        # name appears only in that foreach.
        $extrasLine = @($buildYml -split "`r`n|`n" | Where-Object { $_ -match 'foreach \(\$logName in' })[0]
        $extrasLine | Should -Not -BeNullOrEmpty
        $extrasLine.Contains('micpe-symbol-prestage.txt') | Should -BeTrue
    }
}

Describe 'Round 32 bare-name pipe, QEMU stderr capture, KD pipe wait' {
    BeforeAll {
        # Same dot-source pattern as the round 27-31 blocks: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r32Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r32-$(Get-Random)"
        $script:r32Share = Join-Path $script:r32Dir 'share'
        New-Item -ItemType Directory -Path $script:r32Share -Force | Out-Null
        $script:r32Iso = Join-Path $script:r32Dir 'test.iso'
        New-Item -ItemType File -Path $script:r32Iso -Force | Out-Null
        $script:r32Work = Join-Path $script:r32Dir 'work'
        New-Item -ItemType Directory -Path $script:r32Work -Force | Out-Null
        $script:r32Code = Join-Path $script:r32Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r32Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r32Iso -OvmfPath $script:r32Code -WorkDir $script:r32Work
    }

    It 'prefers ntkrnlmp.pdb over ntoskrnl.pdb when both are cached' {
        $cache = Join-Path $script:r32Work 'kd-symbols-both'
        foreach ($name in @('ntkrnlmp.pdb', 'ntoskrnl.pdb')) {
            $guidDir = Join-Path $cache "$name\A1B2C3D4E5F60718293A4B5C6D7E8F90A1"
            New-Item -ItemType Directory -Path $guidDir -Force | Out-Null
            New-Item -ItemType File -Path (Join-Path $guidDir $name) -Force | Out-Null
        }
        $found = Get-CleanCachedKernelPdb -CacheDir $cache
        $found.Name | Should -Be 'ntkrnlmp.pdb'
        Test-CleanSymbolCache -CacheDir $cache | Should -BeTrue
        Get-CleanCachedKernelPdb -CacheDir (Join-Path $script:r32Work 'no-such-cache') | Should -BeNullOrEmpty
    }

    It 'redirects QEMU stdout/stderr to files and records its exit code' {
        # Round 31: QEMU died ~100 s in and nothing recorded why --
        # the -D micpe-qemu.log only holds -d debug logging (empty
        # without -d flags) and Start-Process never redirected the
        # process streams.
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        # Round 50: the Start-Process call moved into
        # Start-CleanQemuProcess, so the redirect now names the
        # function's parameters ($StdoutLogPath / $StderrLogPath)
        # and the main flow passes the same two files into it --
        # the redirect itself is unchanged, only the call site.
        $verify.Contains('-RedirectStandardOutput $StdoutLogPath') | Should -BeTrue
        $verify.Contains('-RedirectStandardError $StderrLogPath') | Should -BeTrue
        $verify.Contains('-StdoutLogPath $qemuStdoutLog') | Should -BeTrue
        $verify.Contains('-StderrLogPath $qemuStderrLog') | Should -BeTrue
        $verify.Contains("Join-Path `$WorkDir 'micpe-qemu-stderr.log'") | Should -BeTrue
        # The boot-wait check throws loud with the exit code and the
        # stderr path instead of hammering a dead monitor.
        $verify | Should -Match 'QEMU exited during boot \(exit \{0\}\); see \{1\}'
        # The finally block logs the exit code whenever QEMU died.
        $verify | Should -Match 'QEMU exit code: \{0\} \(stderr: \{1\}\)'
    }

    It 'waits for the KD TCP port and skips the session when it never comes up' {
        # Round 31 proved kd.exe does NOT retry the connect (exit
        # -2147024894 the moment the pipe was absent); the old
        # "start it anyway" line is gone (the new comment quotes the
        # phrase only to record that it was wrong). Round 33: the
        # wait is on the TCP port again, not the pipe.
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify.Contains('never came up; skipping the live KD session') | Should -BeTrue
        $verify.Contains('starting the debugger anyway (it retries the connect)') | Should -BeFalse
        $verify | Should -Match 'for \(\$waitSec = 0; \$waitSec -le 30'
        $verify | Should -Match 'Test-CleanTcpPort -Port \$KdPort'
        $verify | Should -Match 'KD TCP port 127\.0\.0\.1:\{0\} listening: \{1\}'
    }

    It 'uploads the QEMU stderr log with the artifacts and the Release extras (both passes)' {
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $buildYml | Should -Match 'verify-clean-out/micpe-qemu-stderr\.log'
        $buildYml | Should -Match 'verify-clean-out-control/micpe-qemu-stderr\.log'
        $buildYml | Should -Match 'verify-clean-out/micpe-qemu-stdout\.log'
        $extrasLine = @($buildYml -split "`r`n|`n" | Where-Object { $_ -match 'foreach \(\$logName in' })[0]
        $extrasLine | Should -Not -BeNullOrEmpty
        $extrasLine.Contains('micpe-qemu-stderr.log') | Should -BeTrue
        $extrasLine.Contains('micpe-qemu-stdout.log') | Should -BeTrue
        # The control pass's streams ride the Release through the
        # $controlStream loop (a $ in a -Match pattern would anchor).
        $buildYml.Contains('foreach ($controlStream in') | Should -BeTrue
    }
}

Describe 'Round 33 minimal init script (g only) and TCP rollback' {
    BeforeAll {
        # Same dot-source pattern as the round 27-32 blocks: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r33Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r33-$(Get-Random)"
        $script:r33Share = Join-Path $script:r33Dir 'share'
        New-Item -ItemType Directory -Path $script:r33Share -Force | Out-Null
        $script:r33Iso = Join-Path $script:r33Dir 'test.iso'
        New-Item -ItemType File -Path $script:r33Iso -Force | Out-Null
        $script:r33Work = Join-Path $script:r33Dir 'work'
        New-Item -ItemType Directory -Path $script:r33Work -Force | Out-Null
        $script:r33Code = Join-Path $script:r33Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r33Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r33Iso -OvmfPath $script:r33Code -WorkDir $script:r33Work
        $script:r33KdLog = Join-Path $script:r33Work 'micpe-kd.log'
        $script:r33KdInit = Join-Path $script:r33Work 'kd-init.txt'
    }

    It 'writes the init script with the breakpoint back: START, bu, bl, BU ISSUED, g, G ISSUED (round 34)' {
        # Round 34: the round 33 minimal script never ran (START
        # absent from the round 33 kd.log), so it proved nothing
        # about `bu` -- only that the drop is in the transport. The
        # transport changes this round (kdnet), so the breakpoint
        # comes back in the same round to catch the parameters once
        # the script runs.
        Write-CleanKdInitScript -InitScriptPath $script:r33KdInit
        $init = Get-Content -LiteralPath $script:r33KdInit
        $init.Count | Should -Be 11
        $init[0] | Should -Be '.echo *** KD-INIT START ***'
        $init[1] | Should -Match 'bu nt!KeBugCheckEx'
        $init[1] | Should -Match 'du poi\(@r8\+8\)'
        $init[2] | Should -Match 'bu nt!NtShutdownSystem'
        $init[3] | Should -Match 'bu nt!HalpPowerWriteResetCommand'
        $init[4] | Should -Match 'bu nt!PspExitProcess'
        # Round 31: the wininit panic breakpoint, the `sxe
        # ld:wininit` trap and the bare `ld wininit` are deleted
        # (nine rounds deferred, zero产出), so NtTerminateProcess
        # sits at index 5 and `bl` at index 6.
        $init[5] | Should -Match 'bu nt!NtTerminateProcess'
        $init[7] | Should -Be 'bl'
        $init[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $init[9] | Should -Be 'g'
        $init[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
    }

    It 'probes MiniNT with !reg in the NtTerminateProcess breakpoint (round 35)' {
        # Round 35 (r35-diag/mechanism-note.md §6): the BCD sets
        # winpe=Yes, so the kernel should create MiniNT and lsass
        # takes the WinPE branch -- but that is inferred from the BCD,
        # not observed live. The NtTerminateProcess breakpoint now
        # asks the target registry whether MiniNT exists, so the
        # next kd.log says which branch ran. TargetSoftware is NOT
        # probed: FindAllCertificatesByOidValue unloads it before
        # returning, so it is always absent by the time lsass exits.
        # Round 36 proved MiniNT does NOT exist at runtime
        # (r37-diag/mechanism-note.md §4); round 37 seeds the key in
        # the offline SYSTEM hive, so the probe now verifies the seed
        # landed (the key is found) instead of the kernel creating it.
        Write-CleanKdInitScript -InitScriptPath $script:r33KdInit
        $init = Get-Content -LiteralPath $script:r33KdInit
        $init.Count | Should -Be 11
        $init[5] | Should -Match 'bu nt!NtTerminateProcess'
        $init[5] | Should -Match 'MININT'
        $init[5] | Should -Match '!reg querykey'
        $init[5] | Should -Match 'MiniNT'
        $init[5] | Should -Match 'ControlSet001'
    }

    It 'keeps the breakpoint design in the session header comment for round 34' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify | Should -Match 'bu nt!KeBugCheckEx'
        $verify | Should -Match 'KEBUGCHECKEX HIT'
        $verify | Should -Match 'du poi\(@r8\+8\)'
    }

    It 'wires the QEMU serial port to TCP for serial and to none for kdnet (the round 31-32 pipe is gone)' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify.Contains("if (`$KdTransport -eq 'kdnet') { 'none' }") | Should -BeTrue
        $verify.Contains("`"tcp:127.0.0.1:`$KdPort,server,nowait`"") | Should -BeTrue
        $verify.Contains("'-serial', `"pipe:") | Should -BeFalse
        $verify | Should -Match "\[string\] \`$KdPort = '50001'"
        $verify | Should -Not -Match '\$KdPipeName'
    }

    It 'waits for the KD TCP port (up to 30 s) before starting the debugger' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify | Should -Match 'Test-CleanTcpPort -Port \$KdPort -TimeoutSec 5'
        $verify | Should -Match 'for \(\$waitSec = 0; \$waitSec -le 30'
        $verify | Should -Match 'KD TCP port 127\.0\.0\.1:\{0\} listening: \{1\}'
        $verify.Contains('never came up; skipping the live KD session') | Should -BeTrue
        $verify | Should -Not -Match 'Test-CleanKdPipe'
    }

    It 'labels the pre-stage summary and diagnostics as round 34' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify.Contains("symbol pre-stage (round 34: ntkrnlmp.pdb into the local KD symbol cache)") | Should -BeTrue
        $verify.Contains("--- symchk diagnostics (round 34) ---") | Should -BeTrue
        $verify.Contains("--- symbol pre-stage (round 34, ntkrnlmp.pdb) ---") | Should -BeTrue
        $verify | Should -Not -Match 'round 33: ntkrnlmp\.pdb'
        $verify | Should -Not -Match 'symchk diagnostics \(round 33\)'
    }

    It 'explains a g-issued log without BU ISSUED as never-armed, and with BU ISSUED as breakpoint-never-fired (round 34)' {
        # Round 34: `bu` is back in the script, so a log with G
        # ISSUED but no BU ISSUED is not a minimal script -- the
        # breakpoint section never echoed (the transport dropped
        # mid-script, or an older round 33 log). A log WITH the
        # breakpoint keeps the round 30 reason.
        $withG = @'
Connected to Windows 10 22621 x64 target at (Thu Nov 26 15:50:35.705 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
*** KD-INIT G ISSUED ***
'@
        $parsed = ConvertFrom-CleanKdLog -Content $withG
        $parsed.InitStarted | Should -BeTrue
        $parsed.InitBuIssued | Should -BeFalse
        $parsed.InitGIssued | Should -BeTrue
        $parsed.Reason | Should -Match 'never armed'
        $parsed.Reason | Should -Not -Match 'no breakpoint this round'
        $withBu = @'
Connected to Windows 10 22621 x64 target at (Thu Nov 26 15:50:35.705 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
*** KD-INIT G ISSUED ***
'@
        $parsedBu = ConvertFrom-CleanKdLog -Content $withBu
        $parsedBu.InitBuIssued | Should -BeTrue
        $parsedBu.InitGIssued | Should -BeTrue
        $parsedBu.Reason | Should -Match 'breakpoint never fired'
        # kdnet: a log that never connected names the UDP OFFER
        # side, not the serial TCP port.
        $waiting = @'
Microsoft (R) Windows Debugger Version 10.0.26100.9457 AMD64
Waiting to reconnect...
'@
        $parsedKdnet = ConvertFrom-CleanKdLog -Content $waiting -Transport kdnet
        $parsedKdnet.Connected | Should -BeFalse
        $parsedKdnet.Reason | Should -Match 'kdnet'
        $parsedKdnet.Reason | Should -Match 'no OFFER'
        $parsedSerial = ConvertFrom-CleanKdLog -Content $waiting -Transport serial
        $parsedSerial.Reason | Should -Match 'serial TCP port'
    }
}

Describe 'Round 34 kdnet transport (serial KD drop bypassed)' {
    BeforeAll {
        # Same dot-source pattern as the round 27-33 blocks: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r34Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r34-$(Get-Random)"
        $script:r34Share = Join-Path $script:r34Dir 'share'
        New-Item -ItemType Directory -Path $script:r34Share -Force | Out-Null
        $script:r34Iso = Join-Path $script:r34Dir 'test.iso'
        New-Item -ItemType File -Path $script:r34Iso -Force | Out-Null
        $script:r34Work = Join-Path $script:r34Dir 'work'
        New-Item -ItemType Directory -Path $script:r34Work -Force | Out-Null
        $script:r34Code = Join-Path $script:r34Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r34Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r34Iso -OvmfPath $script:r34Code -WorkDir $script:r34Work
        $script:r34Pwsh = (Get-Process -Id $PID).Path
        $script:r34KdLog = Join-Path $script:r34Work 'micpe-kd.log'
        $script:r34KdInit = Join-Path $script:r34Work 'kd-init.txt'
    }

    It 'builds the kdnet connect string for the baseline variant' {
        # Round 34: kd.exe listens on the UDP port and the guest's
        # kdnet sends OFFER packets to it (hostip is BCD-side, not
        # part of the host connect string). Same 8-element shape as
        # the serial baseline, only the -k value changes.
        $argv = Get-CleanKdArgList -KdPort '50002' -WorkDir $script:r34Work -KdLogPath $script:r34KdLog -InitScriptPath $script:r34KdInit -Variant 'baseline' -Transport kdnet
        $argv.Count | Should -Be 8
        $argv[0] | Should -Be '-k'
        $argv[1] | Should -Be 'net:port=50002,key=1.2.3.4'
        $argv[2] | Should -Be '-y'
        $argv[3] | Should -Be ('SRV*{0}\kd-symbols*https://msdl.microsoft.com/download/symbols' -f $script:r34Work)
        $argv[4] | Should -Be '-logo'
        $argv[5] | Should -Be $script:r34KdLog
        $argv[6] | Should -Be '-c'
        $argv[7] | Should -Be ('$$><{0}' -f $script:r34KdInit)
        ($argv -join ' ') | Should -Not -Match 'com:'
    }

    It 'ignores baud for kdnet and honors an explicit key' {
        $baud = Get-CleanKdArgList -KdPort '50002' -WorkDir $script:r34Work -KdLogPath $script:r34KdLog -InitScriptPath $script:r34KdInit -Variant 'baud' -Transport kdnet
        $baud[1] | Should -Be 'net:port=50002,key=1.2.3.4'
        ($baud -join ' ') | Should -Not -Match 'baud='
        $keyed = Get-CleanKdArgList -KdPort '50002' -WorkDir $script:r34Work -KdLogPath $script:r34KdLog -InitScriptPath $script:r34KdInit -Variant 'baseline' -Transport kdnet -KdNetKey 'a1b2.c3d4.e5f6.7890'
        $keyed[1] | Should -Be 'net:port=50002,key=a1b2.c3d4.e5f6.7890'
    }

    It 'keeps the serial connect string as the default transport' {
        # The probe and the control pass still use the serial
        # default; only the kdnet KD pass opts in.
        $argv = Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r34Work -KdLogPath $script:r34KdLog -InitScriptPath $script:r34KdInit -Variant 'baseline'
        $argv[1] | Should -Be 'com:ipport=50001,port=127.0.0.1'
    }

    It 'launches the kdnet session without throwing on the transport (fake pwsh debugger)' {
        # pwsh as the "kd.exe": it dies on the unknown -k switch, so
        # the session returns null -- but it must NOT throw on the
        # transport or the key, the way a ValidateSet gap would.
        $proc = Start-CleanKdSession -KdPort '50002' -WorkDir $script:r34Work -KdLogPath $script:r34KdLog -InitScriptPath $script:r34KdInit -DebuggerPath $script:r34Pwsh -Variant 'baseline' -Transport kdnet -StartupWaitSec 1
        $proc | Should -BeNullOrEmpty
    }

    It 'skips the probe for kdnet and picks kd.exe directly' {
        # A fake kdnet peer does not exist (UDP + encrypted), and
        # the debugger choice is settled (kd.exe, round 27). The
        # probe runs for the serial transport only; the kdnet branch
        # resolves kd.exe next to cdb.exe itself.
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify.Contains('KD probe skipped: kdnet has no fake peer') | Should -BeTrue
        $verify.Contains("if (-not `$NoKdSession -and `$KdTransport -eq 'serial')") | Should -BeTrue
        $verify.Contains('Get-CleanKdPath -CdbPath (Get-CleanCdbPath)') | Should -BeTrue
        $verify | Should -Match 'kd\.exe not found next to cdb\.exe'
    }

    It 'pins the guest NIC explicitly and drops the serial chardev for kdnet' {
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify.Contains("'-nic', 'user,model=e1000'") | Should -BeTrue
        $verify.Contains("if (`$KdTransport -eq 'kdnet') { 'none' }") | Should -BeTrue
    }

    It 'asks the monitor for the NIC PCI address before quit (info pci)' {
        # The BCD busparams 0.3.0 names the NIC's PCI slot; this
        # query is the record that proves the NIC was where the BCD
        # says it is (or shows where it actually is, if kdnet never
        # connects).
        $verify = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\ci\Invoke-CleanQemuVerify.ps1') -Raw
        $verify.Contains("'info pci'") | Should -BeTrue
        $verify | Should -Match '\[string\] \$InfoPci'
        $verify.Contains("-InfoPci `$monitorResponses['info pci']") | Should -BeTrue
        $pci = Format-CleanMonitorStatus -InfoStatus 'VM status: running' -InfoRegisters 'RIP=fffff8040a41a6cc' -InfoCpus 'CPU #0: pc=0x0000000000000000' -InfoPci 'Bus 0, device 3, function 0: Ethernet controller: PCI device 8086:100e'
        ($pci -join "`n") | Should -Match 'info pci:'
        ($pci -join "`n") | Should -Match '8086:100e'
    }

    It 'passes kdnet through to the workflow KD pass, not the control pass' {
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\.github\workflows\build.yml') -Raw
        $verifyStep = $buildYml.Substring($buildYml.IndexOf('- name: Verify clean build in QEMU'))
        $verifyStep = $verifyStep.Substring(0, $verifyStep.IndexOf('- name: Verify (static)'))
        $kdCall = $verifyStep.Substring($verifyStep.IndexOf('-WorkDir $kdWorkDir'))
        $kdCall = $kdCall.Substring(0, $kdCall.IndexOf("`n"))
        $kdCall.Contains('-KdTransport kdnet') | Should -BeTrue
        $kdCall.Contains('-KdPort 50002') | Should -BeTrue
        $controlCall = $verifyStep.Substring($verifyStep.IndexOf('-WorkDir $controlWorkDir -NoKdSession'))
        $controlCall = $controlCall.Substring(0, $controlCall.IndexOf("`n"))
        $controlCall.Contains('-KdTransport') | Should -BeFalse
        $controlCall.Contains('-KdPort') | Should -BeFalse
    }

    It 'writes the kdnet settings into both BCDs (build script wiring)' {
        # The BCD is baked into the ISO at build time, so the kdnet
        # settings must be in Set-CleanBcdKernelDebug itself -- the
        # verify step cannot change them per pass.
        $build = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\build\Build-CleanPe.ps1') -Raw
        $bcdFn = ($build -split 'function Set-CleanBcdKernelDebug')[1] -split 'function Invoke-CleanIsoStep' | Select-Object -First 1
        $bcdFn | Should -Match 'dbgsettings net hostip:'
        $bcdFn | Should -Match "busparams"
        $bcdFn | Should -Match '10\.0\.2\.2'
        $bcdFn | Should -Match '50002'
        $bcdFn | Should -Match '1\.2\.3\.4'
        $bcdFn | Should -Match '0\.3\.0'
        $bcdFn | Should -Not -Match 'dbgsettings serial'
    }
}

Describe 'Round 35 QEMU argv construction (round 34 CommandNotFoundException)' {
    BeforeAll {
        # Same dot-source pattern as the round 27-34 blocks: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r35Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r35-$(Get-Random)"
        $script:r35Share = Join-Path $script:r35Dir 'share'
        New-Item -ItemType Directory -Path $script:r35Share -Force | Out-Null
        $script:r35Iso = Join-Path $script:r35Dir 'test.iso'
        New-Item -ItemType File -Path $script:r35Iso -Force | Out-Null
        $script:r35Work = Join-Path $script:r35Dir 'work'
        New-Item -ItemType Directory -Path $script:r35Work -Force | Out-Null
        $script:r35Code = Join-Path $script:r35Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r35Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r35Iso -OvmfPath $script:r35Code -WorkDir $script:r35Work
        $script:r35Vars = Join-Path $script:r35Work 'OVMF_VARS.fd'
        $script:r35QemuLog = Join-Path $script:r35Work 'micpe-qemu.log'
    }

    It 'returns none as the -serial value for kdnet (the round 34 line, executed)' {
        # Round 34: run 45884865461 died here -- the -serial line
        # used a bare `(if ...)` inside the array literal, which
        # PowerShell reads as a call to a command named `if`
        # (CommandNotFoundException), and both passes died ~0.2 s
        # after 'crash-dump disk ready' with QEMU never started.
        # This test EXECUTES the construction (Get-CleanQemuArgList)
        # instead of asserting the source text Contains the line, so
        # the same failure is caught locally: it fails on the
        # round 34 code and passes after the `$(if ...)` fix.
        $args = Get-CleanQemuArgList -IsoPath $script:r35Iso -OvmfPath $script:r35Code -VarsPath $script:r35Vars -QemuLogPath $script:r35QemuLog -KdTransport kdnet -KdPort '50002'
        $serialIdx = [Array]::IndexOf($args, '-serial')
        $serialIdx | Should -BeGreaterThan -1
        $args[$serialIdx + 1] | Should -Be 'none'
    }

    It 'returns the TCP chardev as the -serial value for serial' {
        $args = Get-CleanQemuArgList -IsoPath $script:r35Iso -OvmfPath $script:r35Code -VarsPath $script:r35Vars -QemuLogPath $script:r35QemuLog -KdTransport serial -KdPort '50001'
        $serialIdx = [Array]::IndexOf($args, '-serial')
        $serialIdx | Should -BeGreaterThan -1
        $args[$serialIdx + 1] | Should -Be 'tcp:127.0.0.1:50001,server,nowait'
    }

    It 'keeps every other argument identical across transports' {
        # The -serial value is the only transport-dependent element:
        # a drift anywhere else would change the QEMU launch for one
        # pass only, and the two passes must stay comparable.
        $kdnet = Get-CleanQemuArgList -IsoPath $script:r35Iso -OvmfPath $script:r35Code -VarsPath $script:r35Vars -QemuLogPath $script:r35QemuLog -KdTransport kdnet -KdPort '50002'
        $serial = Get-CleanQemuArgList -IsoPath $script:r35Iso -OvmfPath $script:r35Code -VarsPath $script:r35Vars -QemuLogPath $script:r35QemuLog -KdTransport serial -KdPort '50001'
        $kdnet.Count | Should -Be $serial.Count
        $serialIdx = [Array]::IndexOf($kdnet, '-serial')
        $serialIdx | Should -BeGreaterThan -1
        for ($i = 0; $i -lt $kdnet.Count; $i++) {
            if ($i -eq ($serialIdx + 1)) { continue }
            $kdnet[$i] | Should -Be $serial[$i]
        }
        ($kdnet -join ' ') | Should -Match 'user,model=e1000'
        $kdnet | Should -Contain '-m'
        $kdnet | Should -Contain '4096'
        $kdnet | Should -Contain '-cdrom'
        $kdnet | Should -Contain $script:r35Iso
        $kdnet[$kdnet.Count - 1] | Should -Be $script:r35QemuLog
    }

    It 'appends the crash-dump disk drive when given, and omits it otherwise' {
        $withDisk = Get-CleanQemuArgList -IsoPath $script:r35Iso -OvmfPath $script:r35Code -VarsPath $script:r35Vars -QemuLogPath $script:r35QemuLog -DumpDiskQcow2 'C:\x\micpe-dumpdisk.qcow2'
        $withDisk | Should -Contain 'file=C:\x\micpe-dumpdisk.qcow2,format=qcow2,if=ide,index=0'
        $noDisk = Get-CleanQemuArgList -IsoPath $script:r35Iso -OvmfPath $script:r35Code -VarsPath $script:r35Vars -QemuLogPath $script:r35QemuLog
        ($noDisk -join ' ') | Should -Not -Match 'micpe-dumpdisk'
    }
}

Describe 'Round 36 KD init registers and black-screen verdict exemption' {
    BeforeAll {
        # Same dot-source pattern as the round 27-35 blocks: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r36Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r36-$(Get-Random)"
        $script:r36Share = Join-Path $script:r36Dir 'share'
        New-Item -ItemType Directory -Path $script:r36Share -Force | Out-Null
        $script:r36Iso = Join-Path $script:r36Dir 'test.iso'
        New-Item -ItemType File -Path $script:r36Iso -Force | Out-Null
        $script:r36Work = Join-Path $script:r36Dir 'work'
        New-Item -ItemType Directory -Path $script:r36Work -Force | Out-Null
        $script:r36Code = Join-Path $script:r36Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r36Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r36Iso -OvmfPath $script:r36Code -WorkDir $script:r36Work
        $script:cleanVerify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r36KdInit = Join-Path $script:r36Work 'kd-init.txt'
        $script:r36KdLog = Join-Path $script:r36Work 'micpe-kd.log'

        # A synthetic cdb -logo transcript in the NEW (round 36)
        # shape: the breakpoint command prints the five entry
        # registers with one `?` per register, then the `du` lines
        # (which are `????` for 0x4C -- Arg2/Arg3 are not strings),
        # then the banner. Values are the real round 35 ones
        # (KeBugCheckEx 0x4C / 0xC000021A).
        $script:r36KdLogNew = @'
Connected to Windows 10 22621 x64 target at (Thu Nov 26 21:30:53.647 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
*** KEBUGCHECKEX HIT ***
rax=ffff9307d5d11200 rbx=0000000000000002 rcx=000000000000004c
rdx=00000000c000021a rsi=0000000000000002 rdi=fffff986a5fb7440
Evaluate expression: 76 = 00000000`0000004c
Evaluate expression: -1073741302 = ffffffff`c000021a
Evaluate expression: -7118271056679 = fffff986`a605f2d8
Evaluate expression: -7118271056486 = fffff930`7d5a5b990
Evaluate expression: -7118271056832 = fffff986`a5fb7440
ffffffff`c0000428  "????????????????????????????????"
*** Fatal System Error: 0xc000021a
                       (0xFFFFC305A4509110,0xFFFFFFFFC0000428,0xFFFFC305A48FFAD0,0x0000000000000000)
*** KD-INIT G ISSUED ***
'@

        # Same shape, but the banner never arrived (cdb killed
        # first): the entry registers are then the only parameters.
        $script:r36KdLogNoBanner = @'
Connected to Windows 10 22621 x64 target at (Thu Nov 26 21:30:53.647 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KEBUGCHECKEX HIT ***
rax=ffff9307d5d11200 rbx=0000000000000002 rcx=000000000000004c
Evaluate expression: 76 = 00000000`0000004c
Evaluate expression: -1073741302 = ffffffff`c000021a
Evaluate expression: -7118271056679 = fffff986`a605f2d8
Evaluate expression: -7118271056486 = fffff930`7d5a5b990
Evaluate expression: -7118271056832 = fffff986`a5fb7440
'@

        # Old shape (round 26-35): a single `?` line (Arg4 only).
        # The parser must NOT map it positionally as the code.
        $script:r36KdLogOld = @'
Connected to Windows 10 22621 x64 target at (Thu Nov 26 12:00:00 2026), ptr64 TRUE
*** KEBUGCHECKEX HIT ***
rax=0000000000000000 rbx=ffffba8f4e9f8c50 rcx=000000000000005a rdx=0000000000000001
r8=ffffba8f4e9f8c50  r9=ffffce06bf0caa90 r10=0000000000000000
\Registry\Machine\SYSTEM\CurrentControlSet\Services\SomeDriver
\SystemRoot\System32\drivers\SomeDriver.sys
Evaluate expression: 18446744073709551640 = ffffffffc0000428
*** Fatal System Error: 0x0000005a
      (0x0000000000000001,0xffffba8f4e9f8c50,0xffffce06bf0caa90,0xffffffffc0000428)
'@
    }

    It 'writes the init script with the five explicit register prints, in order, and no .if (round 36)' {
        Write-CleanKdInitScript -InitScriptPath $script:r36KdInit
        $lines = Get-Content -LiteralPath $script:r36KdInit
        # Round 31: the wininit panic breakpoint, the `sxe
        # ld:wininit` trap and the bare `ld wininit` are deleted
        # (nine rounds deferred, zero产出), so the script is 10
        # lines.
        $lines.Count | Should -Be 11
        $lines[1] | Should -Match 'bu nt!KeBugCheckEx'
        $lines[1] | Should -Match '\? @rcx; \? @rdx; \? @r8; \? @r9; \? poi\(@rsp\+0x20\)'
        # The `du` lines stay (they are the 0x5A strings), but no
        # verdict may wait on them: a `.if` that failed to parse
        # would swallow `g` and freeze the guest at KeBugCheckEx.
        $lines[1] | Should -Match 'du poi\(@r8\+8\); du poi\(@r9\+8\)'
        $lines[1] | Should -Not -Match '\.if'
        # Order: the `?` register prints come before the `du` lines.
        $lines[1].IndexOf('? @rcx') | Should -BeLessThan $lines[1].IndexOf('du poi')
    }

    It 'keeps the inline-c argv variant on the same new breakpoint command' {
        $inline = Get-CleanKdArgList -KdPort '50002' -WorkDir $script:r36Work -KdLogPath $script:r36KdLog -InitScriptPath $script:r36KdInit -Variant 'inline-c' -Transport kdnet
        $inline -join ' ' | Should -Match '\? @rcx; \? @rdx; \? @r8; \? @r9; \? poi\(@rsp\+0x20\)'
        $inline -join ' ' | Should -Not -Match '\.if'
    }

    It 'parses the five ? lines into the KeBugCheckEx call arguments (round 35 values)' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r36KdLogNew -Transport kdnet
        $parsed.Connected | Should -BeTrue
        $parsed.BrokeIn | Should -BeTrue
        $parsed.KeBugCheckExArgs.Code | Should -Be '0x000000000000004c'
        $parsed.KeBugCheckExArgs.Arg1 | Should -Be '0xffffffffc000021a'
        $parsed.KeBugCheckExArgs.Arg2 | Should -Be '0xfffff986a605f2d8'
        $parsed.KeBugCheckExArgs.Arg3 | Should -Be '0xfffff9307d5a5b990'
        $parsed.KeBugCheckExArgs.Arg4 | Should -Be '0xfffff986a5fb7440'
        # The banner is the hard-error arguments, NOT the same
        # numbers: the two must not be mixed.
        $parsed.BugCheck.BugCheckCode | Should -Be '0xc000021a'
        $parsed.BugCheck.Arg2 | Should -Be '0xffffffffc0000428'
        # The `du` lines are `????` for 0x4C: no strings to report.
        $parsed.Arg2String | Should -BeNullOrEmpty
        $parsed.Arg3String | Should -BeNullOrEmpty
    }

    It 'reports the register arguments when the breakpoint fired but no banner followed' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r36KdLogNoBanner -Transport kdnet
        $parsed.BrokeIn | Should -BeTrue
        $parsed.BugCheck | Should -BeNullOrEmpty
        $parsed.KeBugCheckExArgs.Code | Should -Be '0x000000000000004c'
        $parsed.KeBugCheckExArgs.Arg1 | Should -Be '0xffffffffc000021a'
        $parsed.Reason | Should -Match '0x000000000000004c'
        $parsed.Reason | Should -Match 'no bugcheck banner'
    }

    It 'does not mis-map the single ? line of an old-format log as the code' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r36KdLogOld
        $parsed.KeBugCheckExArgs | Should -BeNullOrEmpty
        # The old behaviour is unchanged: banner + du strings parse.
        $parsed.BugCheck.BugCheckCode | Should -Be '0x0000005a'
        $parsed.Arg2String | Should -Be '\Registry\Machine\SYSTEM\CurrentControlSet\Services\SomeDriver'
        $parsed.Arg3String | Should -Be '\SystemRoot\System32\drivers\SomeDriver.sys'
    }

    It 'Test-CleanKdBugcheckCaptured is true for a connected log with a hit or a banner, false otherwise' {
        Set-Content -LiteralPath $script:r36KdLog -Value $script:r36KdLogNew -NoNewline
        Test-CleanKdBugcheckCaptured -KdLogPath $script:r36KdLog -KdTransport kdnet | Should -BeTrue
        # Banner only, no breakpoint hit: still a capture (the
        # banner proves the guest bugchecked under the debugger).
        $bannerOnly = @'
Connected to Windows 10 22621 x64 target at (Thu Nov 26 21:30:53.647 2026 (UTC + 0:00)), ptr64 TRUE
*** Fatal System Error: 0xc000021a
                       (0xFFFFC305A4509110,0xFFFFFFFFC0000428,0xFFFFC305A48FFAD0,0x0000000000000000)
'@
        Set-Content -LiteralPath $script:r36KdLog -Value $bannerOnly -NoNewline
        Test-CleanKdBugcheckCaptured -KdLogPath $script:r36KdLog -KdTransport kdnet | Should -BeTrue
        # Connected but never bugchecked: not a capture.
        Set-Content -LiteralPath $script:r36KdLog -Value @'
Connected to Windows 10 22621 x64 target at (Thu Nov 26 21:30:53.647 2026 (UTC + 0:00)), ptr64 TRUE
kd> g
'@ -NoNewline
        Test-CleanKdBugcheckCaptured -KdLogPath $script:r36KdLog -KdTransport kdnet | Should -BeFalse
        # Missing log (control pass) and empty log: not a capture.
        Test-CleanKdBugcheckCaptured -KdLogPath (Join-Path $script:r36Work 'no-such-log.log') -KdTransport kdnet | Should -BeFalse
        Test-CleanKdBugcheckCaptured -KdLogPath '' -KdTransport kdnet | Should -BeFalse
        Set-Content -LiteralPath $script:r36KdLog -Value '' -NoNewline
        Test-CleanKdBugcheckCaptured -KdLogPath $script:r36KdLog -KdTransport kdnet | Should -BeFalse
    }

    It 'Get-CleanBlackScreenGateError waives the black-screen verdict when KD captured a bugcheck, and keeps it otherwise' {
        $allBoot = @(
            [pscustomobject]@{ Classification = 'Boot' }
            [pscustomobject]@{ Classification = 'Boot' }
            [pscustomobject]@{ Classification = 'Boot' }
        )
        # Captured: no black-screen failure (the guest bugchecked
        # under the debugger; the caller fails it on the bugcheck,
        # not on the screen).
        Get-CleanBlackScreenGateError -Classifications $allBoot -KdCaptured $true | Should -BeNullOrEmpty
        # Not captured: the original black-screen failure stands.
        $err = Get-CleanBlackScreenGateError -Classifications $allBoot -KdCaptured $false
        $err | Should -Match 'every screenshot is a black screen'
        # Something rendered: no black-screen failure either way.
        $mixed = @(
            [pscustomobject]@{ Classification = 'Boot' }
            [pscustomobject]@{ Classification = 'LogonUI' }
        )
        Get-CleanBlackScreenGateError -Classifications $mixed -KdCaptured $false | Should -BeNullOrEmpty
        Get-CleanBlackScreenGateError -Classifications $mixed -KdCaptured $true | Should -BeNullOrEmpty
        Get-CleanBlackScreenGateError -Classifications @() -KdCaptured $false | Should -BeNullOrEmpty
    }

    It 'the screen gate names the captured bugcheck instead of the black screen (round 36 verdict)' {
        # The gate code itself: the black-screen throw is reached
        # only when no bugcheck was captured; a captured bugcheck
        # throws with the bugcheck code instead.
        $script:cleanVerify | Should -Match 'Get-CleanBlackScreenGateError'
        $script:cleanVerify | Should -Match 'live KD captured bugcheck'
        $script:cleanVerify | Should -Match 'not a black-screen boot stall'
    }
}

Describe 'Round 42 seed (rerun 18) KD shutdown breakpoints' {
    BeforeAll {
        # Same dot-source pattern as the round 36 block: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r18Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r18-$(Get-Random)"
        $script:r18Share = Join-Path $script:r18Dir 'share'
        New-Item -ItemType Directory -Path $script:r18Share -Force | Out-Null
        $script:r18Iso = Join-Path $script:r18Dir 'test.iso'
        New-Item -ItemType File -Path $script:r18Iso -Force | Out-Null
        $script:r18Work = Join-Path $script:r18Dir 'work'
        New-Item -ItemType Directory -Path $script:r18Work -Force | Out-Null
        $script:r18Code = Join-Path $script:r18Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r18Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r18Iso -OvmfPath $script:r18Code -WorkDir $script:r18Work
        $script:cleanVerify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r18KdInit = Join-Path $script:r18Work 'kd-init.txt'

        # A synthetic kdnet transcript for the r17 black-screen run:
        # the guest powered itself off (HalpPowerWriteResetCommand,
        # no bugcheck, no display). The shutdown breakpoints fire;
        # the stack and the process list follow each marker. Values
        # are the real r17 ones (kernel base 0xfffff804`29c00000,
        # RIP HalpPowerWriteResetCommand+0xf3).
        $script:r18KdLogShutdown = @'
Connected to Windows 10 22621 x64 target at (Sat Nov 28 19:47:11.855 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
*** KD-INIT G ISSUED ***
Windows 10 Kernel Version 22621 MP (1 procs) Free x64
Kernel base = 0xfffff804`29c00000 PsLoadedModuleList = 0xfffff804`2a813010
System Uptime: 0 days 0:00:02.513
refs.sys loaded.
*** NTSHUTDOWNSYSTEM HIT ***
fffff804`2f5ccc10  fffff804`2a1a2b3c nt!NtShutdownSystem+0x0
PROCESS ffffe10c931dfa00
    SessionId: 0  Cid: 0000    Peb: 00000000  ParentCid: 0000
    DirBase: 00000000  ObjectTable: 00000000  HandleCount:  0.
    Image: System
*** HALPPOWERWRITERESETCOMMAND HIT ***
fffff804`2f5ccc10  fffff804`2a0f943c nt!HalpPowerWriteResetCommand+0x0
Shutdown occurred at (Sat Nov 28 19:49:02.937 2026 (UTC + 0:00))...unloading all symbol tables.
'@
    }

    It 'writes the init script with the shutdown breakpoints (round 18; round 31 removes the panic one)' {
        Write-CleanKdInitScript -InitScriptPath $script:r18KdInit
        $lines = Get-Content -LiteralPath $script:r18KdInit
        # Round 31: the `sxe ld:wininit` trap, the panic breakpoint
        # and the bare `ld wininit` are all deleted (nine rounds
        # deferred, zero产出); the PspExitProcess LASTERROR read is
        # deleted too (five rounds of `Memory access error`,
        # zero产出). NtTerminateProcess moves up to index 5 and
        # gains the LSA error-history reads.
        $lines.Count | Should -Be 11
        $lines[0] | Should -Be '.echo *** KD-INIT START ***'
        $lines[1] | Should -Match 'bu nt!KeBugCheckEx'
        $lines[2] | Should -Match 'bu nt!NtShutdownSystem'
        $lines[2] | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        # The shutdown entry breakpoint dumps the call stack, the
        # registers, the calling thread (!thread: which process
        # called NtShutdownSystem), the PEB module list (!peb: which
        # module the user-mode return address belongs to), and the
        # process list (is smss/winlogon running?), then resumes --
        # the shutdown must proceed, not freeze. Round 24: the
        # command reloads the user-mode symbols (`.reload /user`)
        # and runs `k` a second time, so the user-mode frames
        # resolve live. Round 27: the `.trap` read at the end is
        # gone -- the round 26 log falsified it (trap frame zeroes
        # the registers, `du` mis-parses, rdi already 0).
        $lines[2] | Should -Match '\bk\b; r; \.reload /user; k; !thread; !peb; !process 0 0; g"$'
        $lines[2] | Should -Not -Match '\.trap'
        $lines[3] | Should -Match 'bu nt!HalpPowerWriteResetCommand'
        $lines[3] | Should -Match 'HALPPOWERWRITERESETCOMMAND HIT'
        # The power-write breakpoint is minimal (the system is
        # mid-shutdown, interrupts off): stack + registers only.
        $lines[3] | Should -Match '\bk\b; r; g"$'
        # Round 24: the process-exit breakpoint sits between the
        # kernel breakpoints and the wininit load trap. Round 27:
        # the exit command runs `.reload /user; k` after the
        # first `k`, so the user-mode frames resolve live.
        $lines[4] | Should -Be 'bu nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; g"'
        $lines[5] | Should -Be 'bu nt!NtTerminateProcess ".echo *** NTTERMINATE HIT ***; !thread; ? @rcx; ? @rdx; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; .reload /user; .echo *** LSAERR ***; .catch { ? dwo(lsasrv+0x177c48) }; .catch { ? poi(lsasrv+0x177c40) }; .echo *** LSAERR 0 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x0) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x8) }; .echo *** LSAERR 1 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x10) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x18) }; .echo *** LSAERR 2 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x20) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x28) }; .echo *** LSAERR 3 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x30) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x38) }; .echo *** LSAERR 4 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x40) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x48) }; .echo *** LSAERR LAST ***; .catch { ? poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10)) }; .catch { du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8)) }; .echo *** MININT-NS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT}; .echo *** MININT-POSNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\CrashControl}; .echo *** MININT-SELECTNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\Select}; .echo *** MININT-HIVELIST ***; .catch { !reg hivelist }; g"'
        $lines[7] | Should -Be 'bl'
        $lines[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $lines[9] | Should -Be 'g'
        $lines[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
        # No `.if` anywhere: a breakpoint command that fails to parse
        # would swallow `g` and freeze the guest at the breakpoint.
        ($lines -join "`n") | Should -Not -Match '\.if'
    }

    It 'parses the shutdown markers into ShutdownRequested / PowerWriteHit (round 18)' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r18KdLogShutdown -Transport kdnet
        $parsed.Connected | Should -BeTrue
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.PowerWriteHit | Should -BeTrue
        # A shutdown is not a bugcheck: no bugcheck fields.
        $parsed.BugCheck | Should -BeNullOrEmpty
        $parsed.BrokeIn | Should -BeFalse
    }

    It 'does not false-positive on the bu command echo (round 18)' {
        # The `bu` command line itself contains the marker text
        # inside its quotes; the anchored match must not fire on it.
        $log = @'
Connected to Windows 10 22621 x64 target at (Sat Nov 28 19:47:11.855 2026 (UTC + 0:00)), ptr64 TRUE
kd> bu nt!NtShutdownSystem ".echo *** NTSHUTDOWNSYSTEM HIT ***; k; r; !thread; !peb; !process 0 0; g"
kd> bu nt!HalpPowerWriteResetCommand ".echo *** HALPPOWERWRITERESETCOMMAND HIT ***; k; r; g"
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
*** KD-INIT G ISSUED ***
refs.sys loaded.
Shutdown occurred at (Sat Nov 28 19:49:02.937 2026 (UTC + 0:00))...unloading all symbol tables.
'@
        $parsed = ConvertFrom-CleanKdLog -Content $log -Transport kdnet
        $parsed.ShutdownRequested | Should -BeFalse
        $parsed.PowerWriteHit | Should -BeFalse
    }

    It 'the screen gate names the captured shutdown instead of the black screen (round 18 verdict)' {
        $script:cleanVerify | Should -Match 'live KD captured a guest-initiated shutdown'
        $script:cleanVerify | Should -Match 'not a black-screen boot stall'
    }
}

Describe 'Round 41 black-screen re-capture' {
    BeforeAll {
        # Same dot-source pattern as the round 36 block: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r41Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r41-$(Get-Random)"
        $script:r41Share = Join-Path $script:r41Dir 'share'
        New-Item -ItemType Directory -Path $script:r41Share -Force | Out-Null
        $script:r41Iso = Join-Path $script:r41Dir 'test.iso'
        New-Item -ItemType File -Path $script:r41Iso -Force | Out-Null
        $script:r41Work = Join-Path $script:r41Dir 'work'
        New-Item -ItemType Directory -Path $script:r41Work -Force | Out-Null
        $script:r41Code = Join-Path $script:r41Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r41Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r41Iso -OvmfPath $script:r41Code -WorkDir $script:r41Work
        $script:r41Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
    }

    AfterAll {
        Remove-Item -LiteralPath $script:r41Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 're-captures only when the last shot is a black screen and QEMU is still running' {
        # Round 40 control pass: shot-07 pure black, no BSOD captured,
        # 0x5A unconfirmable -- one more shot after a wait is the fix.
        Test-CleanBlackScreenRecapture -LastClassification 'Boot' -QemuRunning $true | Should -BeTrue
        Test-CleanBlackScreenRecapture -LastClassification 'BlueScreen' -QemuRunning $true | Should -BeFalse
        Test-CleanBlackScreenRecapture -LastClassification 'Recovery' -QemuRunning $true | Should -BeFalse
        Test-CleanBlackScreenRecapture -LastClassification 'LogonUI' -QemuRunning $true | Should -BeFalse
        Test-CleanBlackScreenRecapture -LastClassification 'Other' -QemuRunning $true | Should -BeFalse
        Test-CleanBlackScreenRecapture -LastClassification '' -QemuRunning $true | Should -BeFalse
        # QEMU exited: the monitor is dead, a re-capture cannot work.
        Test-CleanBlackScreenRecapture -LastClassification 'Boot' -QemuRunning $false | Should -BeFalse
    }

    It 'wires the re-capture into the verify flow after shot-07 (round 41)' {
        # The call site classifies shot-07, decides with the pure
        # function, and captures shot-08 after a 30 s wait; the
        # classification loop below picks it up automatically.
        $script:r41Verify | Should -Match 'Test-CleanBlackScreenRecapture'
        $script:r41Verify | Should -Match 're-capture after black screen'
        $script:r41Verify | Should -Match 'last shot is a black screen; waiting 30 s'
        $script:r41Verify | Should -Match 'Test-CleanScreenshot -Path \$lastShotPath'
    }
}

Describe 'Round 42 seed (rerun 19) KD break-in delivery' {
    BeforeAll {
        # Same dot-source pattern as the round 36/41 blocks: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r19Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r19-$(Get-Random)"
        $script:r19Share = Join-Path $script:r19Dir 'share'
        New-Item -ItemType Directory -Path $script:r19Share -Force | Out-Null
        $script:r19Iso = Join-Path $script:r19Dir 'test.iso'
        New-Item -ItemType File -Path $script:r19Iso -Force | Out-Null
        $script:r19Work = Join-Path $script:r19Dir 'work'
        New-Item -ItemType Directory -Path $script:r19Work -Force | Out-Null
        $script:r19Code = Join-Path $script:r19Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r19Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r19Iso -OvmfPath $script:r19Code -WorkDir $script:r19Work
        $script:r19Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r19MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r19Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R19MockKd {
            # Launches MockKd.ps1 (the fake kd.exe) with the same argv
            # Start-CleanKdSession builds, stdin redirected so the
            # break-in can write `.break` to it. Returns the Process.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r19Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r19MockProcs.Add($proc)
            return $proc
        }

        function Stop-R19MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }
    }

    AfterAll {
        foreach ($p in $script:r19MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r19Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'delivers .break after connect and the init script runs (markers appear)' {
        $init = Join-Path $script:r19Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r19Work 'micpe-kd.log'
        $proc = Start-R19MockKd -KdLogPath $log -InitPath $init
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 12 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.Connected | Should -BeTrue
            $result.BreakSent | Should -BeTrue
            $result.InitScriptRan | Should -BeTrue
            $result.BuIssued | Should -BeTrue
            $result.Done | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $content | Should -Match '(?m)^\s*\*\*\* KD-INIT START \*\*\*\s*$'
            $content | Should -Match '(?m)^\s*\*\*\* KD-INIT BU ISSUED \*\*\*\s*$'
            # .break was sent exactly once (no duplicate break-ins).
            @([regex]::Matches($content, 'kd> \.break')).Count | Should -Be 1
        }
        finally { Stop-R19MockKd -Proc $proc }
    }

    It 'reproduces round 18 without the break-in: markers never appear' {
        # Characterization of the r18 failure mode: the mock never
        # breaks in on its own, so without a `.break` the -c script
        # never runs -- exactly what the r18 micpe-kd.log shows.
        $init = Join-Path $script:r19Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r19Work 'micpe-kd-r18.log'
        $proc = Start-R19MockKd -KdLogPath $log -InitPath $init
        try {
            Start-Sleep -Seconds 4
            $content = Get-Content -LiteralPath $log -Raw
            $content | Should -Match 'Connected to Windows'
            $content | Should -Not -Match '(?m)^\s*\*\*\* KD-INIT START \*\*\*\s*$'
        }
        finally { Stop-R19MockKd -Proc $proc }
    }

    It 'skips the break when the script already ran at connect' {
        $init = Join-Path $script:r19Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r19Work 'micpe-kd-lucky.log'
        $proc = Start-R19MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-breakatconnect')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $result.BuIssued | Should -BeTrue
            # No forced break: the target was already running with
            # the breakpoints set; stopping it for no reason would
            # freeze the guest at a break prompt.
            $result.BreakSent | Should -BeFalse
            $content = Get-Content -LiteralPath $log -Raw
            $content | Should -Not -Match 'kd> \.break'
        }
        finally { Stop-R19MockKd -Proc $proc }
    }

    It 'returns Connected=false when the log never shows a connection' {
        $init = Join-Path $script:r19Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r19Work 'micpe-kd-noconnect.log'
        $proc = Start-R19MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-noconnect')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 6 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.Connected | Should -BeFalse
            $result.BreakSent | Should -BeFalse
            $result.Done | Should -BeFalse
        }
        finally { Stop-R19MockKd -Proc $proc }
    }

    It 'replays the init script via stdin when -c never fires' {
        # Pessimistic -c semantics: the forced break happens but the
        # -c token only fires at the true initial breakpoint, so the
        # script still has not run -- the break-in must then send
        # the init lines directly instead of giving up.
        $init = Join-Path $script:r19Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r19Work 'micpe-kd-noc.log'
        $proc = Start-R19MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-noc-on-break')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 16 -PollIntervalSec 1 -InitTimeoutSec 5
            $result.Connected | Should -BeTrue
            $result.BreakSent | Should -BeTrue
            $result.Replayed | Should -BeTrue
            $result.InitScriptRan | Should -BeTrue
            $result.BuIssued | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $content | Should -Match '(?m)^\s*\*\*\* KD-INIT START \*\*\*\s*$'
            $content | Should -Match '(?m)^\s*\*\*\* KD-INIT BU ISSUED \*\*\*\s*$'
            # The replayed bu lines arrive as typed commands.
            $content | Should -Match 'kd> bu nt!KeBugCheckEx'
        }
        finally { Stop-R19MockKd -Proc $proc }
    }

    It 'redirects the debugger stdin (the break-in channel)' {
        $psi = New-CleanKdProcessStartInfo -DebuggerPath 'C:\fake\kd.exe' -ArgumentList @('-k', 'net:port=50002,key=1.2.3.4')
        $psi.RedirectStandardInput | Should -BeTrue
        $psi.RedirectStandardOutput | Should -BeTrue
        $psi.RedirectStandardError | Should -BeTrue
        $psi.UseShellExecute | Should -BeFalse
        $psi.CreateNoWindow | Should -BeTrue
        $psi.FileName | Should -Be 'C:\fake\kd.exe'
        $psi.ArgumentList.Count | Should -Be 2
    }

    It 'wires the break-in into the boot-wait sleeps (screenshot schedule unchanged)' {
        # Each boot-wait sleep is now a break-in budget: the function
        # spends exactly that long (polling the KD log and sending
        # .break when the connect appears), so shot-01 still lands
        # BootWaitSec after the KD session starts.
        $script:r19Verify | Should -Match 'Invoke-CleanKdBreakIn -Process \$script:kdProc -KdLogPath \$kdLog -InitScriptPath \$kdInit -State \$script:kdBreakInState -BudgetSec \$BootWaitSec'
        $script:r19Verify | Should -Match 'Invoke-CleanKdBreakIn -Process \$script:kdProc -KdLogPath \$kdLog -InitScriptPath \$kdInit -State \$script:kdBreakInState -BudgetSec \$BootGapSec'
        $script:r19Verify | Should -Match 'Invoke-CleanKdBreakIn -Process \$script:kdProc -KdLogPath \$kdLog -InitScriptPath \$kdInit -State \$script:kdBreakInState -BudgetSec \$LoginWaitSec'
        @([regex]::Matches($script:r19Verify, 'Invoke-CleanKdBreakIn -Process \$script:kdProc')).Count | Should -Be 4
        # The break-in sits between the KD session start and the
        # first screenshot.
        $script:r19Verify.IndexOf('Start-CleanKdSession -KdPort') | Should -BeLessThan $script:r19Verify.IndexOf('Invoke-CleanKdBreakIn -Process')
        $script:r19Verify.IndexOf('Invoke-CleanKdBreakIn -Process') | Should -BeLessThan $script:r19Verify.IndexOf("Label 'boot'")
    }
}

Describe 'Round 42 seed (rerun 20) KD break on connect' {
    BeforeAll {
        # Same dot-source pattern as the round 19 block: the clean
        # verifier launches QEMU on load, so dot-source it with
        # -ParseOnly and hand it real temp files for the mandatory paths.
        $script:r20Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r20-$(Get-Random)"
        $script:r20Share = Join-Path $script:r20Dir 'share'
        New-Item -ItemType Directory -Path $script:r20Share -Force | Out-Null
        $script:r20Iso = Join-Path $script:r20Dir 'test.iso'
        New-Item -ItemType File -Path $script:r20Iso -Force | Out-Null
        $script:r20Work = Join-Path $script:r20Dir 'work'
        New-Item -ItemType Directory -Path $script:r20Work -Force | Out-Null
        $script:r20Code = Join-Path $script:r20Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r20Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r20Iso -OvmfPath $script:r20Code -WorkDir $script:r20Work
        $script:r20Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r20MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r20Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R20MockKd {
            # Same launcher as the round 19 block: MockKd.ps1 with
            # the argv Start-CleanKdSession builds, stdin redirected.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r20Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r20MockProcs.Add($proc)
            return $proc
        }

        function Stop-R20MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }
    }

    AfterAll {
        foreach ($p in $script:r20MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r20Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'Get-CleanKdArgList adds -d and -bonc for kdnet when BreakOnConnect is set' {
        # Microsoft Learn, KD Command-Line Options: -bonc breaks into
        # the target as soon as the session begins; -d breaks as soon
        # as a kernel module is loaded. Either one gives the -c
        # script its first break-in, which kdnet on its own never
        # delivers (r17-r19: connect at uptime ~2.5 s, no break-in,
        # no markers). -b is documented as no longer supported, so
        # it is not used. The flags sit after the -k pair so the
        # round 34 argv positions (argv[0] -k, argv[1] connect
        # string) do not move.
        $argv = Get-CleanKdArgList -KdPort '50002' -WorkDir $script:r20Work -KdLogPath (Join-Path $script:r20Work 'micpe-kd.log') -InitScriptPath (Join-Path $script:r20Work 'kd-init.txt') -Variant 'baseline' -Transport kdnet -BreakOnConnect
        $argv.Count | Should -Be 10
        $argv[0] | Should -Be '-k'
        $argv[1] | Should -Be 'net:port=50002,key=1.2.3.4'
        $argv[2] | Should -Be '-d'
        $argv[3] | Should -Be '-bonc'
        $argv[4] | Should -Be '-y'
        ($argv -join ' ') | Should -Match '-d -bonc'
        ($argv -join ' ') | Should -Match '\$\$><'
    }

    It 'Get-CleanKdArgList does not add the flags without BreakOnConnect, for either transport' {
        # Opt-in only: the round 34 eight-element kdnet argv and the
        # serial probe argv are unchanged unless the caller asks.
        $kdnet = Get-CleanKdArgList -KdPort '50002' -WorkDir $script:r20Work -KdLogPath (Join-Path $script:r20Work 'micpe-kd.log') -InitScriptPath (Join-Path $script:r20Work 'kd-init.txt') -Variant 'baseline' -Transport kdnet
        $kdnet.Count | Should -Be 8
        ($kdnet -join ' ') | Should -Not -Match '(^| )-d( |$)'
        ($kdnet -join ' ') | Should -Not -Match '-bonc'
        $serial = Get-CleanKdArgList -KdPort '50001' -WorkDir $script:r20Work -KdLogPath (Join-Path $script:r20Work 'micpe-kd.log') -InitScriptPath (Join-Path $script:r20Work 'kd-init.txt') -Variant 'baseline'
        ($serial -join ' ') | Should -Not -Match '-bonc'
        ($serial -join ' ') | Should -Not -Match '(^| )-d( |$)'
    }

    It 'Start-CleanKdSession opts into break-on-connect for kdnet only' {
        # The real session is the kdnet KD pass; the serial probe
        # and the control pass must not gain the flags.
        $script:r20Verify | Should -Match 'Get-CleanKdArgList -KdPort \$KdPort -WorkDir \$WorkDir -KdLogPath \$KdLogPath -InitScriptPath \$InitScriptPath -Variant \$Variant -Transport \$Transport -KdNetKey \$KdNetKey -BreakOnConnect:\(\$Transport -eq ''kdnet''\)'
    }

    It 'mock breaks in at connect with -bonc: markers appear, no stdin .break needed' {
        $init = Join-Path $script:r20Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r20Work 'micpe-kd-bonc.log'
        $proc = Start-R20MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.Connected | Should -BeTrue
            $result.InitScriptRan | Should -BeTrue
            $result.BuIssued | Should -BeTrue
            $result.Done | Should -BeTrue
            # The flags did the break-in: no forced .break was sent.
            $result.BreakSent | Should -BeFalse
            $content = Get-Content -LiteralPath $log -Raw
            $content | Should -Match 'MOCK: break-in via -bonc'
            $content | Should -Match '(?m)^\s*\*\*\* KD-INIT START \*\*\*\s*$'
            $content | Should -Match '(?m)^\s*\*\*\* KD-INIT BU ISSUED \*\*\*\s*$'
            $content | Should -Not -Match 'kd> \.break'
        }
        finally { Stop-R20MockKd -Proc $proc }
    }

    It 'mock stores the MiniNT probe path with single backslashes: kd unescapes the doubled path (round 36)' {
        # Round 36: real kd.exe parses the double-quoted command
        # string of `bu <addr> "<commands>"` with C-style escapes
        # (Learn, bp, bu, bm: "You can use standard C-control
        # characters (such as \n and \")"). A single backslash
        # before a letter is dropped -- live evidence r35 kd.log
        # line 71 `bl` echo shows the stored NtTerminateProcess
        # command with all six single backslashes of the `!reg
        # querykey \REGISTRY\...` path gone
        # (REGISTRYMACHINESYSTEMControlSet001ControlMiniNT), so the
        # probe queried a malformed key and the branch stayed
        # undetermined. The source now doubles each backslash, so
        # kd's `\\` -> `\` leaves single backslashes in the stored
        # command and `!reg querykey` parses the real path. MockKd
        # applies the same unescape and logs the stored command;
        # this test fails on the round 35 single-backslash source
        # (stored path has no backslashes at all) and passes once
        # doubled.
        $init = Join-Path $script:r20Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r20Work 'micpe-kd-minint.log'
        $proc = Start-R20MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $stored = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu nt!NtTerminateProcess ' })
            $stored.Count | Should -Be 1
            # The stored command keeps the MiniNT path with single
            # backslashes -- the form `!reg querykey` needs.
            $stored[0].Contains('\REGISTRY\MACHINE\SYSTEM\ControlSet001\Control\MiniNT') | Should -BeTrue
            # ... and no backslash-stripped malformed path survives.
            $stored[0].Contains('REGISTRYMACHINESYSTEM') | Should -BeFalse
        }
        finally { Stop-R20MockKd -Proc $proc }
    }

    It 'mock bl display doubles the stored MiniNT path backslashes: bl shows twelve, execution uses six (round 37)' {
        # Round 37 adjudication (r37-diag/mechanism-note.md §4): kd
        # unescapes the `bu` command string once when storing it, and
        # `bl` displays the stored command with backslashes doubled.
        # r36 kd.log line 71 shows 12 backslashes in the displayed
        # command while the probe executed with 6 (single) -- so
        # "bl shows a single backslash" is unachievable and the
        # acceptance is now "the execution-time path is a single
        # backslash". MockKd logs both forms: MOCK-BP-STORED is the
        # stored command, MOCK-BL-DISPLAY is the `bl` echo. This test
        # fails on the round 36 mock (no MOCK-BL-DISPLAY line) and
        # passes once the display line exists.
        $init = Join-Path $script:r20Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r20Work 'micpe-kd-minint-bl.log'
        $proc = Start-R20MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $stored = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu nt!NtTerminateProcess ' })
            $stored.Count | Should -Be 1
            $display = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BL-DISPLAY: bu nt!NtTerminateProcess ' })
            $display.Count | Should -Be 1
            # The stored command keeps the MiniNT path with single
            # backslashes -- the form `!reg querykey` needs.
            $stored[0].Contains('\REGISTRY\MACHINE\SYSTEM\ControlSet001\Control\MiniNT') | Should -BeTrue
            # The `bl` echo doubles every backslash of the stored
            # command -- the 12-backslash form in r36 kd.log line 71.
            $display[0].Contains('\\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT') | Should -BeTrue
            # ... and the display form is exactly the stored form with
            # each backslash doubled.
            $display[0].Replace('MOCK-BL-DISPLAY: ', 'MOCK-BP-STORED: ') | Should -Be $stored[0].Replace('\', '\\')
        }
        finally { Stop-R20MockKd -Proc $proc }
    }

    It 'mock breaks in at first module load with -d: markers appear, no stdin .break needed' {
        $init = Join-Path $script:r20Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r20Work 'micpe-kd-d.log'
        $proc = Start-R20MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-d')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.Connected | Should -BeTrue
            $result.InitScriptRan | Should -BeTrue
            $result.BuIssued | Should -BeTrue
            $result.Done | Should -BeTrue
            $result.BreakSent | Should -BeFalse
            $content = Get-Content -LiteralPath $log -Raw
            $content | Should -Match 'MOCK: break-in via -d'
            $content | Should -Match '(?m)^\s*\*\*\* KD-INIT START \*\*\*\s*$'
            $content | Should -Match '(?m)^\s*\*\*\* KD-INIT BU ISSUED \*\*\*\s*$'
            $content | Should -Not -Match 'kd> \.break'
        }
        finally { Stop-R20MockKd -Proc $proc }
    }

    It 'stops break attempts once the target has shut down' {
        # Round 19 waste: attempts 3 and 4 ran against a guest that
        # had already powered off at 00:32:19. The log already says
        # so before the helper starts polling here, so no .break
        # and no replay may be sent at all.
        $init = Join-Path $script:r20Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r20Work 'micpe-kd-gone.log'
        @'
Connected to Windows 10 22621 x64 target at (Sun Nov 29 00:30:44.979 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
System Uptime: 0 days 0:00:02.637
We are running at normal mode.
Shutdown occurred at (Sun Nov 29 00:32:19.596 2026 (UTC + 0:00))...unloading all symbol tables.
'@ | Set-Content -LiteralPath $log -NoNewline
        $proc = Start-R20MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-noconnect')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 6 -PollIntervalSec 1 -InitTimeoutSec 3
            $result.Connected | Should -BeTrue
            $result.BreakSent | Should -BeFalse
            $result.Replayed | Should -BeFalse
            $result.Done | Should -BeFalse
            $result.Reason | Should -Match 'shut down'
            $content = Get-Content -LiteralPath $log -Raw
            $content | Should -Not -Match 'kd> \.break'
            $content | Should -Not -Match 'kd> bu nt!'
        }
        finally { Stop-R20MockKd -Proc $proc }
    }

    It 'black-screen verdict names the firmware screen when only TianoCore rendered' {
        # Round 19: shot-01 was TianoCore (black 99%), shot-02..08
        # pure black -- the old text "every screenshot is a black
        # screen" mislabels the round (r18 lesson). A shot with any
        # non-black pixel rendered something (the firmware screen);
        # only all-100%-black is "every screenshot is a black screen".
        # Round 43: the firmware branch now also says "brief
        # spinner" (shot-02's dot cannot be told from the firmware
        # screen), but it still names TianoCore, so this test's
        # assertions stand.
        $firmware = @(
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 0.99 }
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 }
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 }
        )
        $err = Get-CleanBlackScreenGateError -Classifications $firmware -KdCaptured $false
        $err | Should -Match 'firmware'
        $err | Should -Match 'TianoCore'
        $err | Should -Not -Match 'every screenshot is a black screen'
        $err | Should -Match 'never reached LogonUI'
        $allBlack = @(
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 }
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 }
        )
        Get-CleanBlackScreenGateError -Classifications $allBlack -KdCaptured $false | Should -Match 'every screenshot is a black screen'
    }
}

Describe 'Round 42 seed (rerun 21) KD shutdown caller identification' {
    BeforeAll {
        # Same dot-source pattern as the round 19/20 blocks above:
        # -ParseOnly loads the function definitions without running
        # the verify; the OVMF code file is a 3,653,632-byte stub
        # (the size the verifier expects).
        $script:r21Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r21-$(Get-Random)"
        $script:r21Share = Join-Path $script:r21Dir 'share'
        New-Item -ItemType Directory -Path $script:r21Share -Force | Out-Null
        $script:r21Iso = Join-Path $script:r21Dir 'test.iso'
        New-Item -ItemType File -Path $script:r21Iso -Force | Out-Null
        $script:r21Work = Join-Path $script:r21Dir 'work'
        New-Item -ItemType Directory -Path $script:r21Work -Force | Out-Null
        $script:r21Code = Join-Path $script:r21Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r21Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r21Iso -OvmfPath $script:r21Code -WorkDir $script:r21Work
        $script:r21Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r21KdInit = Join-Path $script:r21Work 'kd-init.txt'
        $script:r21MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r21Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R21MockKd {
            # Same launcher as the round 19/20 blocks: MockKd.ps1
            # with the argv Start-CleanKdSession builds, stdin
            # redirected; ExtraArgs appends mock-only flags such
            # as -bonc and -shutdownhit (the mock appends a fake
            # NTSHUTDOWNSYSTEM HIT block once the init script ran).
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r21Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r21MockProcs.Add($proc)
            return $proc
        }

        function Stop-R21MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }

        # Synthetic kdnet transcript modeled on the REAL round 20
        # micpe-kd.log (main-dialogue-verified, kd.log lines
        # 66-141): -d -bonc broke in at connect, the init script
        # ran, the NtShutdownSystem breakpoint hit at 02:42:28
        # (kernel up ~143 s), !thread names winlogon.exe as the
        # owning process and !peb lists winlogon.exe at
        # 00007ff6`dc100000 (the 0x00007ff6`dc133905 frame) and
        # ntdll.dll (the 0x00007fff`a5ef2654 frame). No LogonUI,
        # no explorer. Note the G ISSUED marker is absent here --
        # exactly like the real log -- yet the target resumed and
        # the shutdown breakpoint fired, which is why the parser
        # reason must not claim `g` never issued.
        $script:r21KdLogShutdown = @'
Connected to Windows 10 22621 x64 target at (Sat Nov 29 02:40:05.635 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
     0 e Disable Clear  fffff802`58228f20     0001 (0001) nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; ? @rcx; ? @rdx; ? @r8; ? @r9; ? poi(@rsp+0x20); du poi(@r8+8); du poi(@r9+8); g"
     1 e Disable Clear  fffff802`583f4c90     0001 (0001) nt!NtShutdownSystem ".echo *** NTSHUTDOWNSYSTEM HIT ***; k; r; !thread; !peb; !process 0 0; g"
     2 e Disable Clear  fffff802`582f943c     0001 (0001) nt!HalpPowerWriteResetCommand ".echo *** HALPPOWERWRITERESETCOMMAND HIT ***; k; r; g"

*** KD-INIT BU ISSUED ***
KiInitializeMTRR: MTRR_MSR_DEFAULT is not consistent between processors.
We are running at normal mode.
refs.sys loaded.
refs.sys loaded.
KDTARGET: Refreshing KD connection
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffffa908`8723f9d8 fffff802`5823dce5     nt!NtShutdownSystem
01 ffffa908`8723f9e0 00007fff`a5ef2654     nt!KiSystemServiceCopyEnd+0x25
02 00000098`aef7f618 00007ff6`dc133905     0x00007fff`a5ef2654
03 00000098`aef7f620 00000000`00000000     0x00007ff6`dc133905
rax=fffff802583f4c90 rbx=ffff8009b86e4080 rcx=0000000000000001
rdx=0000000000000000 rsi=00000098aef7f728 rdi=0000000000000000
rip=fffff802583f4c90 rsp=ffffa9088723f9d8 rbp=ffffa9088723fa60
 r8=00000098aef7f518  r9=0000000000000000 r10=fffff802583f4c90
r11=0000000000527e20 r12=0000000000000000 r13=00007ff6dc172208
r14=0000000000000001 r15=0000000000000001
iopl=0         nv up ei pl zr na po nc
cs=0010  ss=0018  ds=002b  es=002b  fs=0053  gs=002b             efl=00040246
nt!NtShutdownSystem:
fffff802`583f4c90 4883ec28        sub     rsp,28h
THREAD ffff8009b851a080  Cid 02d8.02dc  Teb: 00000098aef7f000 Win32Thread: 0000000000000000 RUNNING on processor 0
Not impersonating
DeviceMap                 ffff8009b851a080
Owning Process            ffff8009b851a080       Image:         winlogon.exe
Attached Process          N/A            Image:         N/A
Wait Start TickCount      182835891      Ticks: 0
Context Switch Count      5989           IdealProcessor: 3
Win32 Start Address 0x00007ff6dc1338d0
Stack Init ffff95818476add0 Current ffff958184769d30
Base ffff95818476b000 Limit ffff958184765000 Call 0000000000000000
PEB at 00000098aea38000
    InheritedAddressSpace:    No
    ReadImageFileExecOptions: No
    BeingDebugged:            No
    ImageBaseAddress:         00007ff6dc100000
    Ldr                       00007ffda341c4c0
    Ldr.Initialized:          Yes
    Ldr.InMemoryOrderModuleList:         00000231c3282f50 . 00000231c32af480
                    Base TimeStamp                     Module
            7ff6dc100000 61fc30c0 Feb 04 03:45:04 2022 C:\Windows\System32\winlogon.exe
            7ffda32b0000 8a1bb6f3 Jun 05 07:08:35 2043 C:\Windows\SYSTEM32\ntdll.dll
**** NT ACTIVE PROCESS DUMP ****
PROCESS ffff8009b851a080
    SessionId: 1  Cid: 02d8    Peb: 98aea38000  ParentCid: 0274
    DirBase: 111499000  ObjectTable: ffffe50216caf9c0  HandleCount: 130.
    Image: winlogon.exe
Shutdown occurred at (Sat Nov 29 02:42:28.412 2026 (UTC + 0:00))...unloading all symbol tables.
'@

        # Same shape, but !thread printed nothing (extension
        # error) -- the caller must stay unnamed, not guessed,
        # while the shutdown is still captured.
        $script:r21KdLogNoThread = @'
Connected to Windows 10 22621 x64 target at (Sat Nov 29 02:40:05.635 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
     0 e Disable Clear  fffff802`58228f20     0001 (0001) nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; ? @rcx; ? @rdx; ? @r8; ? @r9; ? poi(@rsp+0x20); du poi(@r8+8); du poi(@r9+8); g"
     1 e Disable Clear  fffff802`583f4c90     0001 (0001) nt!NtShutdownSystem ".echo *** NTSHUTDOWNSYSTEM HIT ***; k; r; !thread; !peb; !process 0 0; g"
     2 e Disable Clear  fffff802`582f943c     0001 (0001) nt!HalpPowerWriteResetCommand ".echo *** HALPPOWERWRITERESETCOMMAND HIT ***; k; r; g"

*** KD-INIT BU ISSUED ***
KiInitializeMTRR: MTRR_MSR_DEFAULT is not consistent between processors.
We are running at normal mode.
refs.sys loaded.
refs.sys loaded.
KDTARGET: Refreshing KD connection
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffffa908`8723f9d8 fffff802`5823dce5     nt!NtShutdownSystem
01 ffffa908`8723f9e0 00007fff`a5ef2654     nt!KiSystemServiceCopyEnd+0x25
02 00000098`aef7f618 00007ff6`dc133905     0x00007fff`a5ef2654
03 00000098`aef7f620 00000000`00000000     0x00007ff6`dc133905
rax=fffff802583f4c90 rbx=ffff8009b86e4080 rcx=0000000000000001
rdx=0000000000000000 rsi=00000098aef7f728 rdi=0000000000000000
rip=fffff802583f4c90 rsp=ffffa9088723f9d8 rbp=ffffa9088723fa60
 r8=00000098aef7f518  r9=0000000000000000 r10=fffff802583f4c90
r11=0000000000527e20 r12=0000000000000000 r13=00007ff6dc172208
r14=0000000000000001 r15=0000000000000001
iopl=0         nv up ei pl zr na po nc
cs=0010  ss=0018  ds=002b  es=002b  fs=0053  gs=002b             efl=00040246
nt!NtShutdownSystem:
fffff802`583f4c90 4883ec28        sub     rsp,28h
THREAD ffff8009b851a080  Cid 02d8.02dc  Teb: 00000098aef7f000 Win32Thread: 0000000000000000 RUNNING on processor 0
Unable to read thread data
PEB at 00000098aea38000
    InheritedAddressSpace:    No
    ReadImageFileExecOptions: No
    BeingDebugged:            No
    ImageBaseAddress:         00007ff6dc100000
    Ldr                       00007ffda341c4c0
    Ldr.Initialized:          Yes
    Ldr.InMemoryOrderModuleList:         00000231c3282f50 . 00000231c32af480
                    Base TimeStamp                     Module
            7ff6dc100000 61fc30c0 Feb 04 03:45:04 2022 C:\Windows\System32\winlogon.exe
            7ffda32b0000 8a1bb6f3 Jun 05 07:08:35 2043 C:\Windows\SYSTEM32\ntdll.dll
**** NT ACTIVE PROCESS DUMP ****
PROCESS ffff8009b851a080
    SessionId: 1  Cid: 02d8    Peb: 98aea38000  ParentCid: 0274
    DirBase: 111499000  ObjectTable: ffffe50216caf9c0  HandleCount: 130.
    Image: winlogon.exe
Shutdown occurred at (Sat Nov 29 02:42:28.412 2026 (UTC + 0:00))...unloading all symbol tables.
'@
    }

    AfterAll {
        foreach ($p in $script:r21MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r21Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes the init script with !thread and !peb in the NtShutdownSystem breakpoint (round 21)' {
        Write-CleanKdInitScript -InitScriptPath $script:r21KdInit
        $lines = Get-Content -LiteralPath $script:r21KdInit
        # Round 31: the `sxe ld:wininit` trap, the panic breakpoint
        # and the bare `ld wininit` are deleted (nine rounds
        # deferred, zero产出); the script is 11 lines (round 44: return breakpoint deleted; NtLoadKey entry at index 6; round 40: NtLoadKey at index 6).
        $lines.Count | Should -Be 11
        $lines[0] | Should -Match '^\s*\.echo \*\*\* KD-INIT START \*\*\*\s*$'
        $lines[2] | Should -Match 'bu nt!NtShutdownSystem'
        $lines[2] | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        # !thread names the owning process (the caller), !peb
        # lists the modules (which module the user-mode return
        # address belongs to); both run before !process, and the
        # trailing `g` lets the shutdown proceed. Round 27: the
        # `.trap` read at the end is gone -- the round 26 log
        # falsified it (trap frame zeroes the registers, `du`
        # mis-parses, rdi already 0).
        $lines[2] | Should -Match '\bk\b; r; \.reload /user; k; !thread; !peb; !process 0 0; g"$'
        $lines[2] | Should -Not -Match '\.trap'
        $lines[2] | Should -Not -Match '\.if'
        $lines[9] | Should -Match '^\s*g\s*$'
        $lines[10] | Should -Match 'KD-INIT G ISSUED'
    }

    It 'parses the shutdown caller process from the !thread Owning Process line (round 21)' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r21KdLogShutdown -Transport 'kdnet'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'winlogon.exe'
        $parsed.InitStarted | Should -BeTrue
        $parsed.InitBuIssued | Should -BeTrue
        $parsed.InitGIssued | Should -BeFalse
    }

    It 'leaves ShutdownCallerProcess empty when !thread printed nothing (round 21)' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r21KdLogNoThread -Transport 'kdnet'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -BeNullOrEmpty
        # The !peb module list is still in the log as evidence for
        # the human checker, but the parser does not guess the
        # process from it -- only !thread names it.
    }

    It 'does not false-positive the caller on the bu command echo (round 21)' {
        $log = @'
kd> bu nt!NtShutdownSystem ".echo *** NTSHUTDOWNSYSTEM HIT ***; k; r; !thread; !peb; !process 0 0; g"
kd> bu nt!HalpPowerWriteResetCommand ".echo *** HALPPOWERWRITERESETCOMMAND HIT ***; k; r; g"
'@
        $parsed = ConvertFrom-CleanKdLog -Content $log -Transport 'kdnet'
        $parsed.ShutdownRequested | Should -BeFalse
        $parsed.ShutdownCallerProcess | Should -BeNullOrEmpty
    }

    It 'names the shutdown caller in the screen-gate verdict when the parser found one (round 21)' {
        # Execution-level coverage of the verdict throw itself needs
        # a QEMU run; assert the wiring in the source instead: the
        # shutdown throw appends the caller when the parser field
        # is set.
        $script:r21Verify | Should -Match 'shutdown caller: \{0\}'
        $script:r21Verify | Should -Match 'ShutdownCallerProcess'
    }

    It 'mock shutdown hit: the parser names the caller end to end (round 21)' {
        # Same -d -bonc shape as the round 20 mock test, plus
        # -shutdownhit: the mock appends a fake NTSHUTDOWNSYSTEM
        # HIT block (modeled on the real round 20 kd.log) once the
        # init script ran, and the parser must name winlogon.exe.
        $log = Join-Path $script:r21Work 'micpe-kd-shutdownhit.log'
        Write-CleanKdInitScript -InitScriptPath $script:r21KdInit | Out-Null
        $proc = Start-R21MockKd -KdLogPath $log -InitPath $script:r21KdInit -ExtraArgs @('-bonc', '-shutdownhit')
        $state = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $script:r21KdInit -State @{} -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
        $state['Done'] | Should -BeTrue
        $state['InitScriptRan'] | Should -BeTrue
        $state['BuIssued'] | Should -BeTrue
        $content = Get-Content -LiteralPath $log -Raw
        $content | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $content | Should -Match 'Owning Process'
        $content | Should -Match 'ImageBaseAddress'
        $parsed = ConvertFrom-CleanKdLog -Content $content -Transport 'kdnet'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'winlogon.exe'
        # The mock, like the real round 20 log, never prints
        # G ISSUED -- yet the target resumed and the breakpoint
        # fired, so the reason must say g was issued.
        $parsed.InitGIssued | Should -BeFalse
        $parsed.Reason | Should -Match 'g was issued'
    }

    It 'g-issued reason: BU ISSUED without G ISSUED no longer claims g never issued (round 21)' {
        # Case 1: START + BU ISSUED, no hit -- the script reached
        # `g`, the G ISSUED marker simply never printed.
        $drop = @'
Connected to Windows 10 22621 x64 target at (Sat Nov 29 02:40:05.635 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
     0 e Disable Clear  fffff802`58228f20     0001 (0001) nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; ? @rcx; ? @rdx; ? @r8; ? @r9; ? poi(@rsp+0x20); du poi(@r8+8); du poi(@r9+8); g"
     1 e Disable Clear  fffff802`583f4c90     0001 (0001) nt!NtShutdownSystem ".echo *** NTSHUTDOWNSYSTEM HIT ***; k; r; !thread; !peb; !process 0 0; g"
     2 e Disable Clear  fffff802`582f943c     0001 (0001) nt!HalpPowerWriteResetCommand ".echo *** HALPPOWERWRITERESETCOMMAND HIT ***; k; r; g"

*** KD-INIT BU ISSUED ***
'@
        $parsedDrop = ConvertFrom-CleanKdLog -Content $drop -Transport 'kdnet'
        $parsedDrop.Reason | Should -Match 'reached g'
        $parsedDrop.Reason | Should -Not -Match 'g was never issued'

        # Case 2: the round 20 shape -- BU ISSUED, no G ISSUED,
        # but the shutdown breakpoint fired, so `g` did go through.
        $parsedHit = ConvertFrom-CleanKdLog -Content $script:r21KdLogShutdown -Transport 'kdnet'
        $parsedHit.Reason | Should -Match 'g was issued'

        # Case 3: START only, no BU ISSUED -- the old wording
        # still applies: the script died before reaching `g`.
        $startOnly = @'
Connected to Windows 10 22621 x64 target at (Sat Nov 29 02:40:05.635 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
'@
        $parsedStart = ConvertFrom-CleanKdLog -Content $startOnly -Transport 'kdnet'
        $parsedStart.Reason | Should -Match 'g was never issued'
    }

    It 'black-screen verdict names the brief spinner when a later shot rendered (round 21)' {
        # Round 20: shot-01/02 were TianoCore, shot-03 carried the
        # Windows spinner (a white arc / dot) before going black.
        # Get-CleanBlackScreenGateError takes the classifications in
        # shot order (shot-01..08, sorted by name).
        $spinner = @(
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 0.85 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 0.85 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 0.99 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 }
        )
        Get-CleanBlackScreenGateError -Classifications $spinner -KdCaptured $false | Should -Match 'firmware screen, then a brief spinner, then black'
        Get-CleanBlackScreenGateError -Classifications $spinner -KdCaptured $false | Should -Not -Match 'only the firmware'

        # Only shot-01/02 non-black (round 43: the spinner now
        # appears in shot-02, and the 40x40 BlackFraction sampler
        # cannot tell a spinner dot from the firmware screen, so
        # this branch takes the spinner wording too -- the round
        # 20 firmware wording mislabelled r41 KD and r42 control).
        $firmwareOnly = @(
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 0.85 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 0.85 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 }
        )
        Get-CleanBlackScreenGateError -Classifications $firmwareOnly -KdCaptured $false | Should -Match 'firmware screen, then a brief spinner, then black'
        Get-CleanBlackScreenGateError -Classifications $firmwareOnly -KdCaptured $false | Should -Not -Match 'only the firmware'

        # All black: unchanged.
        $allBlack = @(
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 },
            [pscustomobject]@{ Classification = 'Boot'; BlackFraction = 1.0 }
        )
        Get-CleanBlackScreenGateError -Classifications $allBlack -KdCaptured $false | Should -Match 'every screenshot is a black screen'
    }
}

Describe 'Round 42 seed (rerun 22) KD panic shutdown trigger' {
    BeforeAll {
        # Same dot-source pattern as the round 19/20/21 blocks.
        $script:r22Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r22-$(Get-Random)"
        $script:r22Share = Join-Path $script:r22Dir 'share'
        New-Item -ItemType Directory -Path $script:r22Share -Force | Out-Null
        $script:r22Iso = Join-Path $script:r22Dir 'test.iso'
        New-Item -ItemType File -Path $script:r22Iso -Force | Out-Null
        $script:r22Work = Join-Path $script:r22Dir 'work'
        New-Item -ItemType Directory -Path $script:r22Work -Force | Out-Null
        $script:r22Code = Join-Path $script:r22Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r22Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r22Iso -OvmfPath $script:r22Code -WorkDir $script:r22Work
        $script:r22Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r22KdInit = Join-Path $script:r22Work 'kd-init.txt'
        $script:r22MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r22Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R22MockKd {
            # Same launcher as the round 19/20/21 blocks: MockKd.ps1
            # with the argv Start-CleanKdSession builds, stdin
            # redirected; ExtraArgs appends mock-only flags such
            # as -bonc and -shutdownhit (the mock appends a fake
            # NTSHUTDOWNSYSTEM HIT block once the init script ran).
            # (Round 31: -panichit is deleted with the panic
            # breakpoint.)
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r22Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r22MockProcs.Add($proc)
            return $proc
        }

        function Stop-R22MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }


    }

    AfterAll {
        foreach ($p in $script:r22MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r22Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes the init script with the LSA error-history reads (round 22; round 31 removes the wininit panic breakpoint)' {
        Write-CleanKdInitScript -InitScriptPath $script:r22KdInit
        $lines = Get-Content -LiteralPath $script:r22KdInit
        # Round 31: the wininit panic breakpoint, the `sxe
        # ld:wininit` trap and the bare `ld wininit` are all
        # deleted (nine rounds deferred, zero产出), and the
        # PspExitProcess LASTERROR read is deleted too (five
        # rounds of `Memory access error`, zero产出), so
        # NtTerminateProcess moves up to index 5 and gains the
        # LSA error-history reads. The script is 11 lines (round 44: return breakpoint deleted; NtLoadKey entry at index 6; round 40: NtLoadKey at index 6).
        $lines.Count | Should -Be 11
        $lines[0] | Should -Be '.echo *** KD-INIT START ***'
        $lines[1] | Should -Match 'bu nt!KeBugCheckEx'
        $lines[2] | Should -Match 'bu nt!NtShutdownSystem'
        $lines[3] | Should -Match 'bu nt!HalpPowerWriteResetCommand'
        # Round 27: the exit command runs `.reload /user; k`
        # after the first `k`, so the user-mode frames resolve
        # live to the process-internal caller.
        $lines[4] | Should -Be 'bu nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; g"'
        $lines[5] | Should -Be 'bu nt!NtTerminateProcess ".echo *** NTTERMINATE HIT ***; !thread; ? @rcx; ? @rdx; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; .reload /user; .echo *** LSAERR ***; .catch { ? dwo(lsasrv+0x177c48) }; .catch { ? poi(lsasrv+0x177c40) }; .echo *** LSAERR 0 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x0) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x8) }; .echo *** LSAERR 1 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x10) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x18) }; .echo *** LSAERR 2 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x20) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x28) }; .echo *** LSAERR 3 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x30) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x38) }; .echo *** LSAERR 4 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x40) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x48) }; .echo *** LSAERR LAST ***; .catch { ? poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10)) }; .catch { du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8)) }; .echo *** MININT-NS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT}; .echo *** MININT-POSNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\CrashControl}; .echo *** MININT-SELECTNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\Select}; .echo *** MININT-HIVELIST ***; .catch { !reg hivelist }; g"'
        $lines[7] | Should -Be 'bl'
        $lines[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $lines[9] | Should -Be 'g'
        $lines[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
    }


    It 'probe: not connected yet is not a FAILED break-in (round 22)' {
        # Round 21: the first two break-in calls expired their
        # budgets BEFORE kd connected (kernel still booting), and
        # the probe printed FAILED twice -- while kd.log proved by
        # 04:57:30 the script had run and the breakpoints had
        # fired. A budget that expires before any connect is "not
        # yet", not a failure of the mechanism.
        $log = Join-Path $script:r22Work 'micpe-kd-noconnect.log'
        $proc = Start-R22MockKd -KdLogPath $log -InitPath $script:r22KdInit -ExtraArgs @('-noconnect')
        try {
            $state = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $script:r22KdInit -State @{} -BudgetSec 6 -PollIntervalSec 1 -InitTimeoutSec 30
            $state['Done'] | Should -BeFalse
            $state['Reason'] | Should -Match 'not connected yet'
            $state['Reason'] | Should -Not -Match 'init script markers not seen within budget'
        }
        finally { Stop-R22MockKd -Proc $proc }
    }

    It 'probe: connected but no markers is still FAILED (round 22)' {
        # The counter-case to the fix above: kd connected, .break
        # was sent, but the init script never ran within budget
        # (the mock -noc-on-break never runs -c on .break, and the
        # replay deadline is past the budget) -- that IS a failure
        # of the mechanism and must still report FAILED.
        $log = Join-Path $script:r22Work 'micpe-kd-nomarkers.log'
        $proc = Start-R22MockKd -KdLogPath $log -InitPath $script:r22KdInit -ExtraArgs @('-noc-on-break')
        try {
            $state = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $script:r22KdInit -State @{} -BudgetSec 8 -PollIntervalSec 1 -InitTimeoutSec 30
            $state['Done'] | Should -BeFalse
            $state['Reason'] | Should -Match 'init script markers not seen within budget'
        }
        finally { Stop-R22MockKd -Proc $proc }
    }

    It 'detects a cached wininit PDB in a GUID subfolder and reports an empty cache as cold (round 22)' {
        # Same shape as the round 32 kernel-PDB test: symchk
        # stores the PDB under a GUID-named subfolder.
        $cache = Join-Path $script:r22Work 'kd-symbols-wininit-test'
        Test-CleanWininitSymbolCache -CacheDir $cache | Should -BeFalse
        New-Item -ItemType Directory -Path $cache -Force | Out-Null
        Test-CleanWininitSymbolCache -CacheDir $cache | Should -BeFalse
        $guidDir = Join-Path $cache 'wininit.pdb\3F925932B174FFA8C402D012C0574C8C1'
        New-Item -ItemType Directory -Path $guidDir -Force | Out-Null
        New-Item -ItemType File -Path (Join-Path $guidDir 'wininit.pdb') -Force | Out-Null
        Test-CleanWininitSymbolCache -CacheDir $cache | Should -BeTrue
        (Get-CleanCachedWininitPdb -CacheDir $cache).Name | Should -Be 'wininit.pdb'
        Get-CleanCachedWininitPdb -CacheDir (Join-Path $script:r22Work 'no-such-cache') | Should -BeNullOrEmpty
    }

    It 'pre-stages wininit.pdb with fake wimlib and symchk and writes the summary (round 22)' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'the fake wimlib/symchk are Python scripts with shebangs; they only execute directly on Linux'
        }
        $fakeWim = Join-Path $script:r22Work 'fake-boot-wininit.wim'
        New-Item -ItemType File -Path $fakeWim -Force | Out-Null
        $bin = Join-Path $script:r22Work 'fake-bin-wininit'
        New-Item -ItemType Directory -Path $bin -Force | Out-Null
        # Fake wimlib-imagex: `extract <wim> 1 \Windows\System32\wininit.exe --dest-dir=<dir>`
        # drops a dummy wininit.exe in the dest dir.
        $fakeWimlib = Join-Path $bin 'wimlib-imagex'
        Set-Content -LiteralPath $fakeWimlib -Value @(
            '#!/usr/bin/env python3'
            'import sys, os'
            'dest = [a for a in sys.argv if a.startswith("--dest-dir=")][0][len("--dest-dir="):]'
            'os.makedirs(dest, exist_ok=True)'
            'open(os.path.join(dest, "wininit.exe"), "wb").write(b"FAKE-WININIT")'
        ) -Encoding ascii
        chmod +x $fakeWimlib
        # Fake symchk: `/v <wininit.exe> /s SRV*<cache>*https://msdl...`
        # plants wininit.pdb in the cache the way the real symchk does
        # (a GUID-named subfolder under wininit.pdb).
        $fakeSymchk = Join-Path $bin 'symchk'
        Set-Content -LiteralPath $fakeSymchk -Value @(
            '#!/usr/bin/env python3'
            'import sys, os'
            'sym = sys.argv[sys.argv.index("/s") + 1]'
            'cache = sym.split("*")[1]'
            'd = os.path.join(cache, "wininit.pdb", "3F925932B174FFA8C402D012C0574C8C1")'
            'os.makedirs(d, exist_ok=True)'
            'open(os.path.join(d, "wininit.pdb"), "wb").write(b"FAKE-PDB")'
        ) -Encoding ascii
        chmod +x $fakeSymchk
        $work = Join-Path $script:r22Work 'prestage-wininit-work'
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $result = Invoke-CleanWininitSymbolPrestage -BootWimPath $fakeWim -WorkDir $work -SymchkPath $fakeSymchk -WimlibPath $fakeWimlib -TimeoutSec 30
        $result.Success | Should -BeTrue
        $result.PdbPath | Should -Match 'wininit\.pdb'
        Test-Path -LiteralPath $result.SummaryPath | Should -BeTrue
        $summary = Get-Content -LiteralPath $result.SummaryPath -Raw
        $summary | Should -Match 'outcome: cached'
        $summary | Should -Match 'wininit pdb: .*wininit\.pdb'
        # Second call: already cached, no download needed.
        $again = Invoke-CleanWininitSymbolPrestage -BootWimPath $fakeWim -WorkDir $work -SymchkPath $fakeSymchk -WimlibPath $fakeWimlib -TimeoutSec 30
        $again.Success | Should -BeTrue
        $again.Reason | Should -Match 'already in the local cache'
    }

    It 'reports a failed wininit symchk as not cached without throwing (round 22)' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'the fake wimlib/symchk are Python scripts with shebangs; they only execute directly on Linux'
        }
        $fakeWim = Join-Path $script:r22Work 'fake-boot-wininit2.wim'
        New-Item -ItemType File -Path $fakeWim -Force | Out-Null
        $bin = Join-Path $script:r22Work 'fake-bin-wininit2'
        New-Item -ItemType Directory -Path $bin -Force | Out-Null
        $fakeWimlib = Join-Path $bin 'wimlib-imagex'
        Set-Content -LiteralPath $fakeWimlib -Value @(
            '#!/usr/bin/env python3'
            'import sys, os'
            'dest = [a for a in sys.argv if a.startswith("--dest-dir=")][0][len("--dest-dir="):]'
            'os.makedirs(dest, exist_ok=True)'
            'open(os.path.join(dest, "wininit.exe"), "wb").write(b"FAKE-WININIT")'
        ) -Encoding ascii
        chmod +x $fakeWimlib
        # Fake symchk that fails: exit 1, no PDB planted.
        $fakeSymchk = Join-Path $bin 'symchk'
        Set-Content -LiteralPath $fakeSymchk -Value @('#!/usr/bin/env python3', 'import sys', 'sys.exit(1)') -Encoding ascii
        chmod +x $fakeSymchk
        $work = Join-Path $script:r22Work 'prestage-wininit-work-fail'
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $out = @{}
        { $out.Result = Invoke-CleanWininitSymbolPrestage -BootWimPath $fakeWim -WorkDir $work -SymchkPath $fakeSymchk -WimlibPath $fakeWimlib -TimeoutSec 30 } | Should -Not -Throw
        $result = $out.Result
        $result.Success | Should -BeFalse
        $result.Reason | Should -Match 'symchk exited 1'
        Test-Path -LiteralPath $result.SummaryPath | Should -BeTrue
        (Get-Content -LiteralPath $result.SummaryPath -Raw) | Should -Match 'outcome: not cached'
    }
}

Describe 'Round 42 seed (rerun 23) KD wininit load trap' {
    BeforeAll {
        # Same dot-source pattern as the round 19/20/21/22 blocks.
        $script:r23Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r23-$(Get-Random)"
        $script:r23Share = Join-Path $script:r23Dir 'share'
        New-Item -ItemType Directory -Path $script:r23Share -Force | Out-Null
        $script:r23Iso = Join-Path $script:r23Dir 'test.iso'
        New-Item -ItemType File -Path $script:r23Iso -Force | Out-Null
        $script:r23Work = Join-Path $script:r23Dir 'work'
        New-Item -ItemType Directory -Path $script:r23Work -Force | Out-Null
        $script:r23Code = Join-Path $script:r23Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r23Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r23Iso -OvmfPath $script:r23Code -WorkDir $script:r23Work
        $script:r23Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r23KdInit = Join-Path $script:r23Work 'kd-init.txt'
        $script:r23MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r23Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R23MockKd {
            # Same launcher as the round 19/20/21/22 blocks:
            # MockKd.ps1 with the argv Start-CleanKdSession builds,
            # stdin redirected; ExtraArgs appends mock-only flags
            # such as -bonc and -shutdownhit (the mock appends a
            # fake NTSHUTDOWNSYSTEM HIT block once the init
            # script ran). (Round 31: -wininitload and -panichit
            # are deleted with the load trap and the panic
            # breakpoint.)
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r23Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r23MockProcs.Add($proc)
            return $proc
        }

        function Stop-R23MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }


    }

    AfterAll {
        foreach ($p in $script:r23MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r23Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes the init script with the LSA error-history reads (round 23; round 31 removes the wininit load trap)' {
        Write-CleanKdInitScript -InitScriptPath $script:r23KdInit
        $lines = Get-Content -LiteralPath $script:r23KdInit
        $lines.Count | Should -Be 11
        $lines[0] | Should -Be '.echo *** KD-INIT START ***'
        $lines[1] | Should -Match 'bu nt!KeBugCheckEx'
        $lines[2] | Should -Match 'bu nt!NtShutdownSystem'
        $lines[3] | Should -Match 'bu nt!HalpPowerWriteResetCommand'
        # Round 24: the process-exit breakpoint sits between the
        # kernel breakpoints and the wininit load trap (see the
        # round 24 block for the mechanism). Round 27: the exit
        # command runs `.reload /user; k` after the first `k`, so
        # the user-mode frames resolve live.
        # Round 31: its LASTERROR read is deleted (five rounds
        # of `Memory access error`, zero产出), and the wininit
        # panic breakpoint, the `sxe ld:wininit` trap and the bare
        # `ld wininit` are all deleted (nine rounds deferred,
        # zero产出), so NtTerminateProcess moves up to index 5
        # and gains the LSA error-history reads.
        $lines[4] | Should -Be 'bu nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; g"'
        $lines[5] | Should -Be 'bu nt!NtTerminateProcess ".echo *** NTTERMINATE HIT ***; !thread; ? @rcx; ? @rdx; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; .reload /user; .echo *** LSAERR ***; .catch { ? dwo(lsasrv+0x177c48) }; .catch { ? poi(lsasrv+0x177c40) }; .echo *** LSAERR 0 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x0) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x8) }; .echo *** LSAERR 1 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x10) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x18) }; .echo *** LSAERR 2 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x20) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x28) }; .echo *** LSAERR 3 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x30) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x38) }; .echo *** LSAERR 4 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x40) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x48) }; .echo *** LSAERR LAST ***; .catch { ? poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10)) }; .catch { du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8)) }; .echo *** MININT-NS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT}; .echo *** MININT-POSNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\CrashControl}; .echo *** MININT-SELECTNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\Select}; .echo *** MININT-HIVELIST ***; .catch { !reg hivelist }; g"'
        $lines[7] | Should -Be 'bl'
        $lines[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $lines[9] | Should -Be 'g'
        $lines[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
    }

}

Describe 'Round 42 seed (rerun 24) KD process-exit breakpoint' {
    BeforeAll {
        # Same dot-source pattern as the round 19/20/21/22/23 blocks.
        $script:r24Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r24-$(Get-Random)"
        $script:r24Share = Join-Path $script:r24Dir 'share'
        New-Item -ItemType Directory -Path $script:r24Share -Force | Out-Null
        $script:r24Iso = Join-Path $script:r24Dir 'test.iso'
        New-Item -ItemType File -Path $script:r24Iso -Force | Out-Null
        $script:r24Work = Join-Path $script:r24Dir 'work'
        New-Item -ItemType Directory -Path $script:r24Work -Force | Out-Null
        $script:r24Code = Join-Path $script:r24Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r24Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r24Iso -OvmfPath $script:r24Code -WorkDir $script:r24Work
        $script:r24Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r24KdInit = Join-Path $script:r24Work 'kd-init.txt'
        $script:r24MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r24Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R24MockKd {
            # Same launcher as the round 19/20/21/22/23 blocks:
            # MockKd.ps1 with the argv Start-CleanKdSession builds,
            # stdin redirected; ExtraArgs appends mock-only flags
            # such as -bonc, -processexit, -ntterminate and
            # -shutdownhit (the mock appends a fake PROCESS
            # EXIT block, then a fake NTSHUTDOWNSYSTEM HIT block
            # with a `.reload /user` second stack, then a trailing
            # PROCESS EXIT block, once the init script ran).
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r24Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r24MockProcs.Add($proc)
            return $proc
        }

        function Stop-R24MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }

        # Synthetic kdnet transcript modeled on the REAL round 23
        # micpe-kd.log (main-dialogue-verified): csrss.exe exits
        # first (the PspExitProcess breakpoint fires, `!process
        # @rdx 0` names it -- round 25: rdx is the EPROCESS, rcx
        # is only a BOOLEAN flag), then wininit's death worker
        # reaches NtShutdownSystem; the shutdown command reloads
        # user symbols (`.reload /user`) and the second `k`
        # resolves the user-mode frames to
        # wininit!InitiatePanicSystemShutdown+0x245. wininit.exe
        # itself exits only AFTER the shutdown break -- that
        # trailing exit must NOT become the dead process. The
        # parser must read the exit order, the dead process and
        # the resolved caller off this log.
        $script:r24KdLogExitBeforeShutdown = @'
Connected to Windows 10 22621 x64 target at (Sun Nov 29 09:50:23.244 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
     0 e Disable Clear  fffff801`26628f20     0001 (0001) nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; ? @rcx; ? @rdx; ? @r8; ? @r9; ? poi(@rsp+0x20); du poi(@r8+8); du poi(@r9+8); g"
     1 e Disable Clear  fffff801`267f4c90     0001 (0001) nt!NtShutdownSystem ".echo *** NTSHUTDOWNSYSTEM HIT ***; k; r; .reload /user; k; !thread; !peb; !process 0 0; g"
     2 e Disable Clear  fffff801`266f943c     0001 (0001) nt!HalpPowerWriteResetCommand ".echo *** HALPPOWERWRITERESETCOMMAND HIT ***; k; r; g"
     3 e Disable Clear  fffff801`26c9c594     0001 (0001) nt!PspExitProcess ".echo *** PROCESS EXIT ***; !process @rdx 0; g"
     4 e Disable Clear u                      0001 (0001) (wininit!InitiatePanicSystemShutdown ) ".echo *** PANICSYSTEMSHUTDOWN HIT ***; k; r; du poi(@rcx+8); du poi(@rdx+8); !thread; !process 0 0; g"
*** KD-INIT BU ISSUED ***
KiInitializeMTRR: MTRR_MSR_DEFAULT is not consistent between processors.
We are running at normal mode.
refs.sys loaded.
refs.sys loaded.
*** PROCESS EXIT ***
PROCESS ffffb486bf579140
    SessionId: 0  Cid: 022c    Peb: 9012028000  ParentCid: 0224
    DirBase: 10f617000  ObjectTable: ffffc88ccd8ae080  HandleCount: 157.
    Image: csrss.exe
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 fffff986`f0a379d8 fffff801`2663dce5     nt!NtShutdownSystem
01 fffff986`f0a379e0 00007ffd`f7a12654     nt!KiSystemServiceCopyEnd+0x25
02 00000062`366ff208 00007ff6`89bc3905     0x00007ffd`f7a12654
03 00000062`366ff210 00000000`00000000     0x00007ff6`89bc3905
rax=fffff801267f4c90 rbx=ffffb486bf726080 rcx=0000000000000001
rdx=0000000000000000 rsi=00000062366ff318 rdi=0000000000000000
rip=fffff801267f4c90 rsp=fffff986f0a379d8 rbp=fffff986f0a37a60
 r8=00000062366ff108  r9=0000000000000000 r10=fffff801267f4c90
r11=0000000000527e20 r12=0000000000000000 r13=00007ff689c02208
r14=0000000000000001 r15=0000000000000001
iopl=0         nv up ei pl zr na po nc
cs=0010  ss=0018  ds=002b  es=002b  fs=0053  gs=002b             efl=00040246
kd> .reload /user
 # Child-SP          RetAddr               Call Site
00 fffff986`f0a379d8 fffff801`2663dce5     nt!NtShutdownSystem
01 fffff986`f0a379e0 00007ffd`f7a12654     nt!KiSystemServiceCopyEnd+0x25
02 00000062`366ff208 00007ff6`89bc3905     wininit!InitiatePanicSystemShutdown+0x245
03 00000062`366ff210 00000000`00000000     wininit!SystemProcessDeathWorker+0x1a0
THREAD ffffb486bf726080  Cid 0278.034c  Teb: 000000623618b000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffffb486bf6d8080       Image:         wininit.exe
**** NT ACTIVE PROCESS DUMP ****
PROCESS ffffb486bf6d8080
    Image: wininit.exe
*** PROCESS EXIT ***
PROCESS ffffb486bf6d8080
    SessionId: 0  Cid: 0278    Peb: 6236178000  ParentCid: 0224
    DirBase: 111ab7000  ObjectTable: ffffc88ccd8af340  HandleCount: 102.
    Image: wininit.exe
Shutdown occurred at (Sun Nov 29 09:52:48.240 2026 (UTC + 0:00))...unloading all symbol tables.
'@

        # Same shape, but no process ever exited: the exit fields
        # stay empty while the shutdown (with the resolved second
        # stack) is still captured.
        $script:r24KdLogNoExit = @'
Connected to Windows 10 22621 x64 target at (Sun Nov 29 09:50:23.244 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
refs.sys loaded.
refs.sys loaded.
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 fffff986`f0a379d8 fffff801`2663dce5     nt!NtShutdownSystem
01 fffff986`f0a379e0 00007ffd`f7a12654     nt!KiSystemServiceCopyEnd+0x25
02 00000062`366ff208 00007ff6`89bc3905     0x00007ffd`f7a12654
03 00000062`366ff210 00000000`00000000     0x00007ff6`89bc3905
kd> .reload /user
 # Child-SP          RetAddr               Call Site
00 fffff986`f0a379d8 fffff801`2663dce5     nt!NtShutdownSystem
01 fffff986`f0a379e0 00007ffd`f7a12654     nt!KiSystemServiceCopyEnd+0x25
02 00000062`366ff208 00007ff6`89bc3905     wininit!InitiatePanicSystemShutdown+0x245
03 00000062`366ff210 00000000`00000000     wininit!SystemProcessDeathWorker+0x1a0
THREAD ffffb486bf726080  Cid 0278.034c  Teb: 000000623618b000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffffb486bf6d8080       Image:         wininit.exe
**** NT ACTIVE PROCESS DUMP ****
PROCESS ffffb486bf6d8080
    Image: wininit.exe
Shutdown occurred at (Sun Nov 29 09:52:48.240 2026 (UTC + 0:00))...unloading all symbol tables.
'@

        # Exits only, no shutdown: the dead process is the last
        # exit overall (there is no shutdown to bound it).
        $script:r24KdLogExitsOnly = @'
Connected to Windows 10 22621 x64 target at (Sun Nov 29 09:50:23.244 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
refs.sys loaded.
refs.sys loaded.
*** PROCESS EXIT ***
PROCESS ffffb486bf579140
    SessionId: 0  Cid: 022c    Peb: 9012028000  ParentCid: 0224
    DirBase: 10f617000  ObjectTable: ffffc88ccd8ae080  HandleCount: 157.
    Image: csrss.exe
*** PROCESS EXIT ***
PROCESS ffffb486bf422080
    SessionId: none  Cid: 01a8    Peb: c0eff64000  ParentCid: 0004
    DirBase: 103de9000  ObjectTable: ffffc88cccdf94c0  HandleCount: 54.
    Image: smss.exe
Shutdown occurred at (Sun Nov 29 09:52:48.240 2026 (UTC + 0:00))...unloading all symbol tables.
'@
    }

    AfterAll {
        foreach ($p in $script:r24MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r24Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes the init script with the process-exit breakpoint (round 24)' {
        Write-CleanKdInitScript -InitScriptPath $script:r24KdInit
        $lines = Get-Content -LiteralPath $script:r24KdInit
        $lines.Count | Should -Be 11
        $lines[0] | Should -Be '.echo *** KD-INIT START ***'
        $lines[1] | Should -Match 'bu nt!KeBugCheckEx'
        $lines[2] | Should -Match 'bu nt!NtShutdownSystem'
        $lines[2] | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        # Round 24: the shutdown command reloads the user-mode
        # symbols for the current (wininit) process, then runs `k`
        # a second time -- the user-mode frames resolve live to
        # wininit!InitiatePanicSystemShutdown+0x245 (Microsoft
        # Learn, .reload /user: needed while performing kernel
        # debugging, user-mode symbols are not loaded unless this
        # command is executed). A failed reload only prints an
        # error line and never swallows `g`. Round 27: the
        # `.trap` read at the end is gone -- the round 26 log
        # falsified it (trap frame zeroes the registers, `du`
        # mis-parses, rdi already 0).
        $lines[2] | Should -Match '\bk\b; r; \.reload /user; k; !thread; !peb; !process 0 0; g"$'
        $lines[2] | Should -Not -Match '\.trap'
        $lines[3] | Should -Match 'bu nt!HalpPowerWriteResetCommand'
        $lines[3] | Should -Match 'HALPPOWERWRITERESETCOMMAND HIT'
        # Round 24: the process-exit breakpoint -- a KERNEL
        # breakpoint, the same mechanism as the three working ones
        # (ntkrnlmp.pdb resolves PspExitProcess to RVA 0x69c594,
        # cross-checked against the live bu addresses of the other
        # three). Round 25: its SECOND argument (rdx) is the
        # exiting process's EPROCESS -- the first (rcx) is only a
        # BOOLEAN flag, read by the low byte (r25 mechanism note:
        # disassembly + TPI) -- so `!process @rdx 0` names the
        # dead process deterministically. `sxe epr` is deliberately
        # NOT used: Microsoft Learn says the process-exit event
        # applies only to user-mode debugging and does not occur
        # in kernel mode. Round 27: the exit command runs
        # `.reload /user; k` after the first `k`, so the
        # user-mode frames resolve live to the process-internal
        # caller (round 26 left them as bare addresses).
        # Round 31: its LASTERROR read is deleted (five rounds
        # of `Memory access error`, zero产出), and the wininit
        # panic breakpoint, the `sxe ld:wininit` trap and the bare
        # `ld wininit` are all deleted (nine rounds deferred,
        # zero产出), so NtTerminateProcess moves up to index 5
        # and gains the LSA error-history reads.
        $lines[4] | Should -Be 'bu nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; g"'
        $lines[5] | Should -Be 'bu nt!NtTerminateProcess ".echo *** NTTERMINATE HIT ***; !thread; ? @rcx; ? @rdx; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; .reload /user; .echo *** LSAERR ***; .catch { ? dwo(lsasrv+0x177c48) }; .catch { ? poi(lsasrv+0x177c40) }; .echo *** LSAERR 0 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x0) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x8) }; .echo *** LSAERR 1 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x10) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x18) }; .echo *** LSAERR 2 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x20) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x28) }; .echo *** LSAERR 3 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x30) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x38) }; .echo *** LSAERR 4 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x40) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x48) }; .echo *** LSAERR LAST ***; .catch { ? poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10)) }; .catch { du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8)) }; .echo *** MININT-NS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT}; .echo *** MININT-POSNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\CrashControl}; .echo *** MININT-SELECTNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\Select}; .echo *** MININT-HIVELIST ***; .catch { !reg hivelist }; g"'
        $lines[7] | Should -Be 'bl'
        $lines[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $lines[9] | Should -Be 'g'
        $lines[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
        # No `.if` anywhere: a breakpoint command that fails to parse
        # would swallow `g` and freeze the guest at the breakpoint.
        ($lines -join "`n") | Should -Not -Match '\.if'
    }

    It 'parses process-exit blocks into images in order (round 24)' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r24KdLogExitBeforeShutdown -Transport 'kdnet'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.ProcessExitImages.Count | Should -Be 2
        $parsed.ProcessExitImages[0] | Should -Be 'csrss.exe'
        $parsed.ProcessExitImages[1] | Should -Be 'wininit.exe'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
    }

    It 'names the last exit before the shutdown as the dead process (round 24)' {
        # The wininit.exe exit AFTER the shutdown break belongs to
        # the shutdown itself, not the trigger -- it must not
        # become the dead process.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r24KdLogExitBeforeShutdown -Transport 'kdnet'
        $parsed.DeadProcess | Should -Be 'csrss.exe'
    }

    It 'leaves the dead process empty when no process ever exited (round 24)' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r24KdLogNoExit -Transport 'kdnet'
        $parsed.ProcessExitHit | Should -BeFalse
        $parsed.ProcessExitImages.Count | Should -Be 0
        $parsed.DeadProcess | Should -BeNullOrEmpty
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'never takes the fallback dump first line as the dead process (round 25)' {
        # Regression for the round 24 verdict bug: the old
        # `!process @rcx 0` command printed TYPE mismatch on a
        # TRUE entry and a full `!process 0 0` dump on a FALSE
        # entry (rcx = 0), and the parser took the dump's first
        # `Image: System` line as the dead process -- while
        # System (PID 4) was still alive in the shutdown process
        # table. Shape modeled on the REAL round 24 micpe-kd.log
        # (lines 82-157, condensed): marker, TYPE mismatch,
        # marker, fallback dump headed by System, twice, then a
        # final marker + TYPE mismatch right before the shutdown
        # hit. No exit block of its own ever appears, so the
        # dead process stays unknown -- the shutdown itself is
        # still captured.
        $log = @'
Connected to Windows 10 22621 x64 target at (Sun Nov 29 11:45:06.244 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
refs.sys loaded.
refs.sys loaded.
*** PROCESS EXIT ***
TYPE mismatch for process object at fffff7ef4000b501
*** PROCESS EXIT ***
**** NT ACTIVE PROCESS DUMP ****
PROCESS ffff83072e6f3040
    SessionId: none  Cid: 0004    Peb: 00000000  ParentCid: 0000
    DirBase: 00242000  ObjectTable: ffffc8808c604cc0  HandleCount: 1743.
    Image: System

PROCESS ffff83072e797080
    SessionId: none  Cid: 0070    Peb: 00000000  ParentCid: 0004
    DirBase: 044bb000  ObjectTable: ffffc8808c60b600  HandleCount:   0.
    Image: Registry

PROCESS ffff830731cc7080
    SessionId: 1  Cid: 0270    Peb: d755459000  ParentCid: 01a0
    DirBase: 110ffa000  ObjectTable: ffffc880916fec80  HandleCount:  38.
    Image: smss.exe
*** PROCESS EXIT ***
TYPE mismatch for process object at fffff7ef4000b501
*** PROCESS EXIT ***
**** NT ACTIVE PROCESS DUMP ****
PROCESS ffff83072e6f3040
    SessionId: none  Cid: 0004    Peb: 00000000  ParentCid: 0000
    DirBase: 00242000  ObjectTable: ffffc8808c604cc0  HandleCount: 1831.
    Image: System

PROCESS ffff830731a23080
    SessionId: none  Cid: 01a0    Peb: 473d8a000  ParentCid: 0004
    DirBase: 109233000  ObjectTable: ffffc88090bb8d00  HandleCount:  56.
    Image: smss.exe
*** PROCESS EXIT ***
TYPE mismatch for process object at fffff7ef4000b501
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd90d`f002f9d8 fffff802`4283dce5     nt!NtShutdownSystem
01 ffffd90d`f002f9e0 00007ffe`b3552654     nt!KiSystemServiceCopyEnd+0x25
02 00000045`2da7f698 00007ff7`089a3905     0x00007ffe`b3552654
03 00000045`2da7f6a0 00000000`00000000     0x00007ff7`089a3905
THREAD ffff830731d8f080  Cid 0278.034c  Teb: 000000452d494000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffff830731cca080       Image:         wininit.exe
**** NT ACTIVE PROCESS DUMP ****
PROCESS ffff830731cca080
    Image: wininit.exe
Shutdown occurred at (Sun Nov 29 11:45:06.412 2026 (UTC + 0:00))...unloading all symbol tables.
'@
        $parsed = ConvertFrom-CleanKdLog -Content $log -Transport 'kdnet'
        $parsed.ProcessExitHit | Should -BeFalse
        $parsed.ProcessExitImages.Count | Should -Be 0
        $parsed.DeadProcess | Should -BeNullOrEmpty
        $parsed.ProcessExitImages | Should -Not -Contain 'System'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
    }

    It 'takes the last exit overall when there is no shutdown hit (round 24)' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r24KdLogExitsOnly -Transport 'kdnet'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.ProcessExitImages.Count | Should -Be 2
        $parsed.DeadProcess | Should -Be 'smss.exe'
        $parsed.ShutdownRequested | Should -BeFalse
    }

    It 'resolves the panic caller from the reloaded second stack (round 24)' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r24KdLogExitBeforeShutdown -Transport 'kdnet'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'does not resolve the panic caller from the bu definition or the panic banner (round 24)' {
        # The `bu` definition line and the `wininit!...:` break
        # banner both carry the function name without an offset --
        # neither is a resolved stack frame.
        $log = @'
*** KD-INIT START ***
     4 e Disable Clear u                      0001 (0001) (wininit!InitiatePanicSystemShutdown ) ".echo *** PANICSYSTEMSHUTDOWN HIT ***; k; r; du poi(@rcx+8); du poi(@rdx+8); !thread; !process 0 0; g"
*** KD-INIT BU ISSUED ***
*** PANICSYSTEMSHUTDOWN HIT ***
wininit!InitiatePanicSystemShutdown:
00007ff6`db1c36c0 48895c2410      mov     qword ptr [rsp+10h],rbx
'@
        $parsed = ConvertFrom-CleanKdLog -Content $log -Transport 'kdnet'
        $parsed.PanicCallerResolved | Should -BeFalse
    }

    It 'mock process exit then shutdown: the dead process and the resolved caller wire through (round 24)' {
        # -processexit fires first (csrss.exe exits), then the
        # shutdown breakpoint (wininit's death worker reaches
        # NtShutdownSystem, `.reload /user` resolves the second
        # stack), then wininit.exe itself exits during the
        # shutdown -- the parser must name csrss.exe (not
        # wininit.exe) as the dead process.
        $log = Join-Path $script:r24Work 'micpe-kd-processexit.log'
        Write-CleanKdInitScript -InitScriptPath $script:r24KdInit | Out-Null
        $proc = Start-R24MockKd -KdLogPath $log -InitPath $script:r24KdInit -ExtraArgs @('-bonc', '-processexit')
        $state = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $script:r24KdInit -State @{} -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
        $state['Done'] | Should -BeTrue
        $state['InitScriptRan'] | Should -BeTrue
        $state['BuIssued'] | Should -BeTrue
        $content = Get-Content -LiteralPath $log -Raw
        $content | Should -Match 'PROCESS EXIT'
        $content | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $parsed = ConvertFrom-CleanKdLog -Content $content -Transport 'kdnet'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'csrss.exe'
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'names the dead process in the screen-gate verdict wiring (round 24)' {
        # Execution-level coverage of the verdict throw itself
        # needs a QEMU run; assert the wiring in the source
        # instead: the shutdown throw names the dead process (the
        # last exit before the shutdown) when the parser found
        # one -- that is the round 24 trigger evidence.
        $script:r24Verify | Should -Match 'dead process'
        $script:r24Verify | Should -Match 'DeadProcess'
    }
}

Describe 'Round 42 seed (rerun 26) KD exit stack, exit killer and trap-frame panic read' {
    BeforeAll {
        # Same dot-source pattern as the round 19/20/21/22/23/24 blocks.
        $script:r26Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r26-$(Get-Random)"
        $script:r26Share = Join-Path $script:r26Dir 'share'
        New-Item -ItemType Directory -Path $script:r26Share -Force | Out-Null
        $script:r26Iso = Join-Path $script:r26Dir 'test.iso'
        New-Item -ItemType File -Path $script:r26Iso -Force | Out-Null
        $script:r26Work = Join-Path $script:r26Dir 'work'
        New-Item -ItemType Directory -Path $script:r26Work -Force | Out-Null
        $script:r26Code = Join-Path $script:r26Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r26Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r26Iso -OvmfPath $script:r26Code -WorkDir $script:r26Work
        $script:r26Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r26KdInit = Join-Path $script:r26Work 'kd-init.txt'
        $script:r26MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r26Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R26MockKd {
            # Same launcher as the round 19/20/21/22/23/24 blocks:
            # MockKd.ps1 with the argv Start-CleanKdSession builds,
            # stdin redirected; ExtraArgs appends mock-only flags
            # such as -bonc, -processexit, -ntterminate, -lsaerr
            # and -shutdownhit.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r26Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r26MockProcs.Add($proc)
            return $proc
        }

        function Stop-R26MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }

        # Synthetic kdnet transcript modeled on the REAL round 25
        # micpe-kd.log (main-dialogue-verified): lsass.exe exits
        # last before the shutdown (Cid 0324, ParentCid 0284
        # wininit), and the exit breakpoint's `k` + `!thread`
        # show wininit's death-worker thread terminating it
        # (NtTerminateProcess on the kernel stack, Owning Process
        # wininit.exe). The shutdown command then reads the panic
        # strings off the trap frame (`.trap @rsp+8`, then `du`
        # on the two PUNICODE_STRING Buffers in rdi/rsi):
        # lsass.exe and its full path. wininit.exe itself exits
        # only AFTER the shutdown break -- that trailing exit must
        # NOT become the dead process, and its killer (itself) must
        # not replace wininit as the dead process's killer.
        $script:r26KdLogExitTrap = @'
Connected to Windows 10 22621 x64 target at (Sun Nov 29 13:35:23.766 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
     0 e Disable Clear  fffff801`26628f20     0001 (0001) nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; ? @rcx; ? @rdx; ? @r8; ? @r9; ? poi(@rsp+0x20); du poi(@r8+8); du poi(@r9+8); g"
     1 e Disable Clear  fffff801`267f4c90     0001 (0001) nt!NtShutdownSystem ".echo *** NTSHUTDOWNSYSTEM HIT ***; k; r; .reload /user; k; !thread; !peb; !process 0 0; .trap @rsp+8; du poi(@rdi+8); du poi(@rsi+8); g"
     2 e Disable Clear  fffff801`266f943c     0001 (0001) nt!HalpPowerWriteResetCommand ".echo *** HALPPOWERWRITERESETCOMMAND HIT ***; k; r; g"
     3 e Disable Clear  fffff801`26c9c594     0001 (0001) nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; !thread; !process @rdx 0; g"
     4 e Disable Clear u                      0001 (0001) (wininit!InitiatePanicSystemShutdown ) ".echo *** PANICSYSTEMSHUTDOWN HIT ***; k; r; du poi(@rcx+8); du poi(@rdx+8); !thread; !process 0 0; g"
*** KD-INIT BU ISSUED ***
KiInitializeMTRR: MTRR_MSR_DEFAULT is not consistent between processors.
We are running at normal mode.
refs.sys loaded.
refs.sys loaded.
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffff8585`6460f9d8 fffff803`7d2f4c90     nt!PspExitProcess+0x1a2
01 ffff8585`6460fa00 fffff803`7d2f4d10     nt!NtTerminateProcess+0x45
02 ffff8585`6460fa28 00007ff6`89b81234     nt!KiSystemServiceCopyEnd+0x25
03 00000062`366ff208 00000000`00000000     ntdll!NtTerminateProcess+0x14
THREAD ffff8009b851a080  Cid 0284.0358  Teb: 000000623618b000 Win32Thread: 0000000000000000 RUNNING on processor 2
Not impersonating
DeviceMap                 ffff8009b851a080
Owning Process            ffff8009b851a080       Image:         wininit.exe
Attached Process          N/A            Image:         N/A
Wait Start TickCount      182835891      Ticks: 0
Context Switch Count      5989           IdealProcessor: 3
Win32 Start Address 0x00007ff6db1be4d0
Stack Init ffff95818476add0 Current ffff958184769d30
Base ffff95818476b000 Limit ffff958184765000 Call 0000000000000000
PROCESS ffffb486bf579140
    SessionId: 0  Cid: 0324    Peb: 9012028000  ParentCid: 0284
    DirBase: 10f617000  ObjectTable: ffffc88ccd8ae080  HandleCount: 157.
    Image: lsass.exe
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffff8585`6460f9d8 fffff803`7d2f4c90     nt!NtShutdownSystem
01 ffff8585`6460f9e0 00007ffd`f7a12654     nt!KiSystemServiceCopyEnd+0x25
02 00000062`366ff208 00007ff6`89bc3905     0x00007ffd`f7a12654
03 00000062`366ff210 00000000`00000000     0x00007ff6`89bc3905
rax=fffff8037d2f4c90 rbx=ffffb486bf726080 rcx=0000000000000001
rdx=0000000000000000 rsi=00000062366ff318 rdi=00000062366ff2f0
rip=fffff8037d2f4c90 rsp=ffff85856460f9d8 rbp=ffff85856460fa60
 r8=00000062366ff108  r9=0000000000000000 r10=fffff8037d2f4c90
r11=0000000000527e20 r12=0000000000000000 r13=00007ff689c02208
r14=0000000000000001 r15=0000000000000001
iopl=0         nv up ei pl zr na po nc
cs=0010  ss=0018  ds=002b  es=002b  fs=0053  gs=002b             efl=00040246
kd> .reload /user
 # Child-SP          RetAddr               Call Site
00 ffff8585`6460f9d8 fffff803`7d2f4c90     nt!NtShutdownSystem
01 ffff8585`6460f9e0 00007ffd`f7a12654     nt!KiSystemServiceCopyEnd+0x25
02 00000062`366ff208 00007ff6`89bc3905     wininit!InitiatePanicSystemShutdown+0x245
03 00000062`366ff210 00000000`00000000     wininit!SystemProcessDeathWorker+0x1a0
THREAD ffffb486bf726080  Cid 0284.0358  Teb: 000000623618b000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffffb486bf6d8080       Image:         wininit.exe
**** NT ACTIVE PROCESS DUMP ****
PROCESS ffffb486bf6d8080
    Image: wininit.exe
kd> .trap @rsp+8
ErrCode = 00000000
rax=00000062366ff318 rbx=0000000000000000 rcx=0000000000000001
rdx=0000000000000000 rsi=00000062366ff318 rdi=00000062366ff2f0
rip=00007ffd`f7a12654 rsp=00000062`366ff208 rbp=00000062`366ff240
 r8=0000000000000000  r9=0000000000000000 r10=0000000000000000
r11=0000000000000000 r12=0000000000000000 r13=0000000000000000
r14=0000000000000001 r15=0000000000000001
iopl=0         nv up ei pl zr na po nc
cs=0033  ss=002b  ds=002b  es=002b  fs=0053  gs=002b             efl=00000246
lsass.exe
C:\Windows\System32\lsass.exe
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffff8585`6460f9d8 fffff803`7d2f4c90     nt!PspExitProcess+0x1a2
01 ffff8585`6460fa00 fffff803`7d2f4d10     nt!NtTerminateProcess+0x45
02 ffff8585`6460fa28 00007ff6`89b81234     nt!KiSystemServiceCopyEnd+0x25
03 00000062`366ff208 00000000`00000000     ntdll!NtTerminateProcess+0x14
THREAD ffffb486bf726080  Cid 0284.0358  Teb: 000000623618b000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffffb486bf6d8080       Image:         wininit.exe
PROCESS ffffb486bf6d8080
    SessionId: 0  Cid: 0284    Peb: 6236178000  ParentCid: 0274
    DirBase: 111ab7000  ObjectTable: ffffc88ccd8af340  HandleCount: 102.
    Image: wininit.exe
Shutdown occurred at (Sun Nov 29 13:35:23.766 2026 (UTC + 0:00))...unloading all symbol tables.
'@

        # Same shape, but the `du` reads fail: the trap-frame rdi
        # is NULL (the panic function tolerates a NULL first
        # argument -- its disassembly tests rdi before reading
        # Buffer), so both `du` lines print memory-read errors.
        # The strings stay empty, never guessed, while the
        # shutdown itself is still captured.
        $script:r26KdLogTrapErrors = @'
Connected to Windows 10 22621 x64 target at (Sun Nov 29 13:35:23.766 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
refs.sys loaded.
refs.sys loaded.
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffff8585`6460f9d8 fffff803`7d2f4c90     nt!NtShutdownSystem
01 ffff8585`6460f9e0 00007ffd`f7a12654     nt!KiSystemServiceCopyEnd+0x25
02 00000062`366ff208 00007ff6`89bc3905     0x00007ffd`f7a12654
03 00000062`366ff210 00000000`00000000     0x00007ff6`89bc3905
kd> .reload /user
 # Child-SP          RetAddr               Call Site
00 ffff8585`6460f9d8 fffff803`7d2f4c90     nt!NtShutdownSystem
01 ffff8585`6460f9e0 00007ffd`f7a12654     nt!KiSystemServiceCopyEnd+0x25
02 00000062`366ff208 00007ff6`89bc3905     wininit!InitiatePanicSystemShutdown+0x245
03 00000062`366ff210 00000000`00000000     wininit!SystemProcessDeathWorker+0x1a0
THREAD ffffb486bf726080  Cid 0284.0358  Teb: 000000623618b000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffffb486bf6d8080       Image:         wininit.exe
**** NT ACTIVE PROCESS DUMP ****
PROCESS ffffb486bf6d8080
    Image: wininit.exe
kd> .trap @rsp+8
ErrCode = 00000000
rax=0000000000000000 rbx=0000000000000000 rcx=0000000000000001
rdx=0000000000000000 rsi=0000000000000000 rdi=0000000000000000
rip=00007ffd`f7a12654 rsp=00000062`366ff208 rbp=00000062`366ff240
 r8=0000000000000000  r9=0000000000000000 r10=0000000000000000
r11=0000000000000000 r12=0000000000000000 r13=0000000000000000
r14=0000000000000001 r15=0000000000000001
iopl=0         nv up ei pl zr na po nc
cs=0033  ss=002b  ds=002b  es=002b  fs=0053  gs=002b             efl=00000246
Memory read error at 00000000`00000008
Memory read error at 00000000`00000010
Shutdown occurred at (Sun Nov 29 13:35:23.766 2026 (UTC + 0:00))...unloading all symbol tables.
'@
    }

    AfterAll {
        foreach ($p in $script:r26MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r26Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes the init script with the exit stack, the exit killer and the trap-frame panic read (round 26)' {
        Write-CleanKdInitScript -InitScriptPath $script:r26KdInit
        $lines = Get-Content -LiteralPath $script:r26KdInit
        $lines.Count | Should -Be 11
        $lines[0] | Should -Be '.echo *** KD-INIT START ***'
        $lines[1] | Should -Match 'bu nt!KeBugCheckEx'
        # Round 26: the shutdown command read the panic strings
        # off the trap frame (see r26-diag/mechanism-note.md) --
        # `.trap @rsp+8` sets the register context to the trap
        # frame at rsp+8 (verified +8 in the round 24 and 25
        # logs), then `du` reads the two PUNICODE_STRING Buffers
        # from rdi/rsi (wininit.exe disassembly: rcx->rdi,
        # rdx->rsi at entry, never overwritten before the
        # NtShutdownSystem call). A failed `du` only prints an
        # error line and never swallows `g`.
        # Round 27: that `.trap` read is GONE -- the round 26 log
        # falsified it (the trap frame zeroes the registers and
        # the `du` lines mis-parse, r27-diag/mechanism-note.md),
        # so the shutdown command now ends at `!process 0 0; g`
        # and no `.trap` appears anywhere in the script.
        $lines[2] | Should -Match 'bu nt!NtShutdownSystem'
        $lines[2] | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $lines[2] | Should -Match '\bk\b; r; \.reload /user; k; !thread; !peb; !process 0 0; g"$'
        $lines[2] | Should -Not -Match '\.trap'
        $lines[3] | Should -Match 'bu nt!HalpPowerWriteResetCommand'
        $lines[3] | Should -Match 'HALPPOWERWRITERESETCOMMAND HIT'
        # Round 26: the exit breakpoint now also dumps the kernel
        # stack (who called PspExitProcess -- self-termination via
        # NtTerminateProcess, or a kill from another process) and
        # `!thread` (the owning process of the terminating
        # thread), before naming the exiting process with
        # `!process @rdx 0`.
        # Round 27: the exit command runs `.reload /user; k`
        # after the first `k`, so the user-mode frames resolve
        # live to the process-internal caller (round 26 left them
        # as bare addresses; the offline resolution in
        # r27-diag/mechanism-note.md named
        # ntdll!RtlExitUserProcess+0xb8 and
        # ntdll!NtTerminateProcess+0x14 for the lsass exit).
        # Round 31: its LASTERROR read is deleted (five rounds
        # of `Memory access error`, zero产出), and the wininit
        # panic breakpoint, the `sxe ld:wininit` trap and the bare
        # `ld wininit` are all deleted (nine rounds deferred,
        # zero产出), so NtTerminateProcess moves up to index 5
        # and gains the LSA error-history reads.
        $lines[4] | Should -Be 'bu nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; g"'
        $lines[5] | Should -Be 'bu nt!NtTerminateProcess ".echo *** NTTERMINATE HIT ***; !thread; ? @rcx; ? @rdx; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; .reload /user; .echo *** LSAERR ***; .catch { ? dwo(lsasrv+0x177c48) }; .catch { ? poi(lsasrv+0x177c40) }; .echo *** LSAERR 0 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x0) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x8) }; .echo *** LSAERR 1 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x10) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x18) }; .echo *** LSAERR 2 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x20) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x28) }; .echo *** LSAERR 3 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x30) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x38) }; .echo *** LSAERR 4 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x40) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x48) }; .echo *** LSAERR LAST ***; .catch { ? poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10)) }; .catch { du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8)) }; .echo *** MININT-NS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT}; .echo *** MININT-POSNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\CrashControl}; .echo *** MININT-SELECTNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\Select}; .echo *** MININT-HIVELIST ***; .catch { !reg hivelist }; g"'
        $lines[7] | Should -Be 'bl'
        $lines[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $lines[9] | Should -Be 'g'
        $lines[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
        # No `.if` anywhere: a breakpoint command that fails to parse
        # would swallow `g` and freeze the guest at the breakpoint.
        ($lines -join "`n") | Should -Not -Match '\.if'
    }

    It 'names who terminated the dead process and its exit stack (round 26)' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r26KdLogExitTrap -Transport 'kdnet'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.ProcessExitImages.Count | Should -Be 2
        $parsed.ProcessExitImages[0] | Should -Be 'lsass.exe'
        $parsed.ProcessExitImages[1] | Should -Be 'wininit.exe'
        # The killer is the Owning Process of the terminating
        # thread (!thread), not the exiting process: wininit's
        # death worker terminated lsass.
        $parsed.ProcessExitKillers.Count | Should -Be 2
        $parsed.ProcessExitKillers[0] | Should -Be 'wininit.exe'
        $parsed.ProcessExitKillers[1] | Should -Be 'wininit.exe'
        # The stack is the `k` Call Site column in stack order
        # (innermost first): NtTerminateProcess on the kernel
        # stack, then the user-mode ntdll frame.
        $parsed.ProcessExitStacks.Count | Should -Be 2
        $parsed.ProcessExitStacks[0] | Should -Match 'nt!PspExitProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'nt!NtTerminateProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'ntdll!NtTerminateProcess'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
    }

    It 'names the killer of the dead process, not of the trailing exit (round 26)' {
        # The wininit.exe exit AFTER the shutdown break belongs to
        # the shutdown itself, not the trigger -- its killer
        # (itself) must not replace wininit as lsass's killer.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r26KdLogExitTrap -Transport 'kdnet'
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'wininit.exe'
    }

    It 'reads the panic strings off the trap frame at the shutdown hit (round 26)' {
        # The panic breakpoint never fired (still deferred), but
        # the shutdown command read the same two strings off the
        # trap frame -- the dead process name and its full path.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r26KdLogExitTrap -Transport 'kdnet'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownStrings.Count | Should -Be 2
        $parsed.ShutdownStrings[0] | Should -Be 'lsass.exe'
        $parsed.ShutdownStrings[1] | Should -Be 'C:\Windows\System32\lsass.exe'
    }

    It 'leaves the trap-frame strings empty when the du reads fail (round 26)' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r26KdLogTrapErrors -Transport 'kdnet'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownStrings.Count | Should -Be 0
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'mock process exit then shutdown: killer, exit stack and empty shutdown strings wire through (round 27)' {
        # -processexit fires first (csrss.exe exits -- its own
        # thread terminates it, so the killer is itself), then the
        # shutdown breakpoint (wininit's death worker reaches
        # NtShutdownSystem, `.reload /user` resolves the second
        # stack), then wininit.exe itself exits during the
        # shutdown -- the parser must name csrss.exe (not
        # wininit.exe) as the dead process, with csrss.exe as its
        # killer. Round 27: the exit command's second `k` resolves
        # the user-mode frames (ntdll!RtlExitUserProcess,
        # KERNEL32!ExitProcess), and the shutdown command no
        # longer runs `.trap` (falsified in round 26), so the
        # shutdown strings stay empty -- never guessed.
        $log = Join-Path $script:r26Work 'micpe-kd-processexit.log'
        Write-CleanKdInitScript -InitScriptPath $script:r26KdInit | Out-Null
        $proc = Start-R26MockKd -KdLogPath $log -InitPath $script:r26KdInit -ExtraArgs @('-bonc', '-processexit')
        $state = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $script:r26KdInit -State @{} -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
        $state['Done'] | Should -BeTrue
        $state['InitScriptRan'] | Should -BeTrue
        $state['BuIssued'] | Should -BeTrue
        $content = Get-Content -LiteralPath $log -Raw
        $content | Should -Match 'PROCESS EXIT'
        $content | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $content | Should -Not -Match '\.trap @rsp'
        $parsed = ConvertFrom-CleanKdLog -Content $content -Transport 'kdnet'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'csrss.exe'
        $parsed.DeadProcessKiller | Should -Be 'csrss.exe'
        $parsed.ProcessExitKillers[0] | Should -Be 'csrss.exe'
        $parsed.ProcessExitStacks[0] | Should -Match 'nt!NtTerminateProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'ntdll!NtTerminateProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'ntdll!RtlExitUserProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'KERNEL32!ExitProcess'
        $parsed.ShutdownStrings.Count | Should -Be 0
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'names only the shutdown path that actually fired in the verdict (round 26)' {
        # Execution-level coverage of the verdict throw itself
        # needs a QEMU run; assert the wiring in the source
        # instead: the round 25 verdict wrote
        # HalpPowerWriteResetCommand even though that breakpoint
        # never hit. The throw now builds the label from
        # PowerWriteHit -- NtShutdownSystem alone when the
        # power-write breakpoint never fired.
        $script:r26Verify | Should -Match 'shutdownHow'
        $script:r26Verify | Should -Match 'PowerWriteHit'
        $script:r26Verify | Should -Match 'NtShutdownSystem/HalpPowerWriteResetCommand'
    }

    It 'names who terminated the dead process in the verdict wiring (round 26)' {
        $script:r26Verify | Should -Match 'DeadProcessKiller'
        $script:r26Verify | Should -Match 'terminated by'
        $script:r26Verify | Should -Match 'ShutdownStrings'
    }
}

Describe 'Round 42 seed (rerun 27) KD exit user-mode caller and lsass symbol pre-stage' {
    BeforeAll {
        # Same dot-source pattern as the round 19/20/21/22/23/24/26 blocks.
        $script:r27Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r27-$(Get-Random)"
        $script:r27Share = Join-Path $script:r27Dir 'share'
        New-Item -ItemType Directory -Path $script:r27Share -Force | Out-Null
        $script:r27Iso = Join-Path $script:r27Dir 'test.iso'
        New-Item -ItemType File -Path $script:r27Iso -Force | Out-Null
        $script:r27Work = Join-Path $script:r27Dir 'work'
        New-Item -ItemType Directory -Path $script:r27Work -Force | Out-Null
        $script:r27Code = Join-Path $script:r27Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r27Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r27Iso -OvmfPath $script:r27Code -WorkDir $script:r27Work
        $script:r27Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r27KdInit = Join-Path $script:r27Work 'kd-init.txt'
        $script:r27MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r27Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R27MockKd {
            # Same launcher as the round 19/20/21/22/23/24/26 blocks.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r27Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r27MockProcs.Add($proc)
            return $proc
        }

        function Stop-R27MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }

        # Synthetic kdnet transcript modeled on the REAL round 26
        # micpe-kd.log (main-dialogue-verified): lsass.exe exits
        # last before the shutdown (Cid 0324, ParentCid 0284
        # wininit), its own thread terminates it (the `k` stack
        # runs through NtTerminateProcess, `!thread` names
        # lsass.exe), and the exit command's second `k` after
        # `.reload /user` resolves the user-mode frames -- the
        # offline resolution in r27-diag/mechanism-note.md named
        # ntdll!RtlExitUserProcess+0xb8 and
        # ntdll!NtTerminateProcess+0x14, and the frame above them
        # is lsass!wmain (lsass.exe wmain is at RVA 0x20d0 per
        # lsass.pdb; the failure handlers at 0x14000501e /
        # 0x140005149 / 0x140005188 return the init status to
        # wmain, which exits via ExitProcess). The shutdown hit
        # follows with NO `.trap` block (round 27 removed it),
        # so the shutdown strings stay empty. wininit.exe itself
        # exits only AFTER the shutdown break -- that trailing
        # exit must NOT become the dead process.
        $script:r27KdLogLsassExit = @'
Connected to Windows 10 22621 x64 target at (Sun Nov 29 13:35:23.766 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
     0 e Disable Clear  fffff801`26628f20     0001 (0001) nt!KeBugCheckEx ".echo *** KEBUGCHECKEX HIT ***; r; ? @rcx; ? @rdx; ? @r8; ? @r9; ? poi(@rsp+0x20); du poi(@r8+8); du poi(@r9+8); g"
     1 e Disable Clear  fffff801`267f4c90     0001 (0001) nt!NtShutdownSystem ".echo *** NTSHUTDOWNSYSTEM HIT ***; k; r; .reload /user; k; !thread; !peb; !process 0 0; g"
     2 e Disable Clear  fffff801`266f943c     0001 (0001) nt!HalpPowerWriteResetCommand ".echo *** HALPPOWERWRITERESETCOMMAND HIT ***; k; r; g"
     3 e Disable Clear  fffff801`26c9c594     0001 (0001) nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; g"
     4 e Disable Clear u                      0001 (0001) (wininit!InitiatePanicSystemShutdown ) ".echo *** PANICSYSTEMSHUTDOWN HIT ***; k; r; du poi(@rcx+8); du poi(@rdx+8); !thread; !process 0 0; g"
*** KD-INIT BU ISSUED ***
KiInitializeMTRR: MTRR_MSR_DEFAULT is not consistent between processors.
We are running at normal mode.
refs.sys loaded.
refs.sys loaded.
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffff8585`6460f9d8 fffff803`7d2f4c90     nt!PspExitProcess+0x1a2
01 ffff8585`6460fa00 fffff803`7d2f4d10     nt!NtTerminateProcess+0x45
02 ffff8585`6460fa28 00007ffe`3f02f384     nt!KiSystemServiceCopyEnd+0x25
03 00000062`366ff208 00000000`00000000     ntdll!NtTerminateProcess+0x14
kd> .reload /user
Loading User Symbols
 # Child-SP          RetAddr               Call Site
00 ffff8585`6460f9d8 fffff803`7d2f4c90     nt!PspExitProcess+0x1a2
01 ffff8585`6460fa00 fffff803`7d2f4d10     nt!NtTerminateProcess+0x45
02 ffff8585`6460fa28 00007ffe`3f02f384     nt!KiSystemServiceCopyEnd+0x25
03 00000062`366ff208 00007ffe`3efe1378     ntdll!NtTerminateProcess+0x14
04 00000062`366ff210 00007ffe`3d8a1234     ntdll!RtlExitUserProcess+0xb8
05 00000062`366ff218 00007ff6`89b81234     KERNEL32!ExitProcess+0x9c
06 00000062`366ff220 00000000`00000000     lsass!wmain+0x1a0
THREAD ffff8009b851a080  Cid 0324.031c  Teb: 000000623618b000 Win32Thread: 0000000000000000 RUNNING on processor 2
Not impersonating
DeviceMap                 ffff8009b851a080
Owning Process            ffff8009b851a080       Image:         lsass.exe
Attached Process          N/A            Image:         N/A
Wait Start TickCount      182835891      Ticks: 0
Context Switch Count      5989           IdealProcessor: 3
Win32 Start Address 0x00007ff6db1be4d0
Stack Init ffff95818476add0 Current ffff958184769d30
Base ffff95818476b000 Limit ffff958184765000 Call 0000000000000000
PROCESS ffffb486bf579140
    SessionId: 0  Cid: 0324    Peb: 9012028000  ParentCid: 0284
    DirBase: 10f617000  ObjectTable: ffffc88ccd8ae080  HandleCount: 157.
    Image: lsass.exe
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffff8585`6460f9d8 fffff803`7d2f4c90     nt!NtShutdownSystem
01 ffff8585`6460f9e0 00007ffd`f7a12654     nt!KiSystemServiceCopyEnd+0x25
02 00000062`366ff208 00007ff6`89bc3905     0x00007ffd`f7a12654
03 00000062`366ff210 00000000`00000000     0x00007ff6`89bc3905
rax=fffff8037d2f4c90 rbx=ffffb486bf726080 rcx=0000000000000001
rdx=0000000000000000 rsi=00000062366ff318 rdi=00000062366ff2f0
rip=fffff8037d2f4c90 rsp=ffff85856460f9d8 rbp=ffff85856460fa60
 r8=00000062366ff108  r9=0000000000000000 r10=fffff8037d2f4c90
r11=0000000000527e20 r12=0000000000000000 r13=00007ff689c02208
r14=0000000000000001 r15=0000000000000001
iopl=0         nv up ei pl zr na po nc
cs=0010  ss=0018  ds=002b  es=002b  fs=0053  gs=002b             efl=00040246
kd> .reload /user
 # Child-SP          RetAddr               Call Site
00 ffff8585`6460f9d8 fffff803`7d2f4c90     nt!NtShutdownSystem
01 ffff8585`6460f9e0 00007ffd`f7a12654     nt!KiSystemServiceCopyEnd+0x25
02 00000062`366ff208 00007ff6`89bc3905     wininit!InitiatePanicSystemShutdown+0x245
03 00000062`366ff210 00000000`00000000     wininit!SystemProcessDeathWorker+0x1a0
THREAD ffffb486bf726080  Cid 0284.0358  Teb: 000000623618b000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffffb486bf6d8080       Image:         wininit.exe
**** NT ACTIVE PROCESS DUMP ****
PROCESS ffffb486bf6d8080
    Image: wininit.exe
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffff8585`6460f9d8 fffff803`7d2f4c90     nt!PspExitProcess+0x1a2
01 ffff8585`6460fa00 fffff803`7d2f4d10     nt!NtTerminateProcess+0x45
02 ffff8585`6460fa28 00007ff6`89b81234     nt!KiSystemServiceCopyEnd+0x25
03 00000062`366ff208 00000000`00000000     ntdll!NtTerminateProcess+0x14
THREAD ffffb486bf726080  Cid 0284.0358  Teb: 000000623618b000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffffb486bf6d8080       Image:         wininit.exe
PROCESS ffffb486bf6d8080
    SessionId: 0  Cid: 0284    Peb: 6236178000  ParentCid: 0274
    DirBase: 111ab7000  ObjectTable: ffffc88ccd8af340  HandleCount: 102.
    Image: wininit.exe
Shutdown occurred at (Sun Nov 29 13:35:23.766 2026 (UTC + 0:00))...unloading all symbol tables.
'@
    # Round 28 regression fixture: the real round 27 log shape.
    # Five PROCESS EXIT blocks, marker-to-Image distances
    # 47/43/47/61/52 lines, then the NTSHUTDOWNSYSTEM HIT.
    # Copied verbatim from round42-r27/micpe-kd.log lines 82-340
    # (exit blocks) + 342-378 (shutdown hit through !thread).
    $script:r27KdLogLongExitBlocks = @'
Connected to Windows 10 22621 x64 target at (Sun Nov 29 18:32:27.000 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
refs.sys loaded.
refs.sys loaded.
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`0969f858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`0969f860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`0969f960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`0969f9e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000e0`0b75f6f8 00007ff7`4c601b7c     0x00007ffb`c8f2f384
05 000000e0`0b75f700 00000000`00000098     0x00007ff7`4c601b7c
06 000000e0`0b75f708 00000000`000000f8     0x98
07 000000e0`0b75f710 00000000`00000000     0xf8
Loading User Symbols
..
 # Child-SP          RetAddr               Call Site
00 ffffd800`0969f858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`0969f860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`0969f960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`0969f9e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000e0`0b75f6f8 00007ff7`4c601b7c     ntdll!NtTerminateProcess+0x14
05 000000e0`0b75f700 00007ff7`4c601896     smss!NtProcessStartupW_AfterSecurityCookieInitialized+0x2dc
06 000000e0`0b75f780 00007ffb`c8eedfc5     smss!NtProcessStartupW+0x16
07 000000e0`0b75f7b0 00000000`00000000     ntdll!RtlUserThreadStart+0x35
THREAD ffff8706f6d49080  Cid 0224.0228  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
DeviceMap                 ffffa70729207210
Owning Process            ffff8706f6d9f080       Image:         smss.exe
Attached Process          N/A            Image:         N/A
Wait Start TickCount      3747           Ticks: 1 (0:00:00:00.015)
Context Switch Count      11             IdealProcessor: 1             
UserTime                  00:00:00.000
KernelTime                00:00:07.250
Win32 Start Address smss!NtProcessStartupW (0x00007ff74c601880)
Stack Init ffffd8000969fb70 Current ffffd8000969efd0
Base ffffd800096a0000 Limit ffffd80009699000 Call 0000000000000000
Priority 9  BasePriority 8  IoPriority 2  PagePriority 5
Child-SP          RetAddr               : Args to Child                                                           : Call Site
ffffd800`0969f858 fffff804`364a9695     : ffff8706`f6d49508 ffff8706`f6d49508 ffff8706`f6d9f080 00000000`00000000 : nt!PspExitProcess
ffffd800`0969f860 fffff804`3649d4e2     : 00000000`00000000 ffff8706`f6d9f001 ffff8706`f6d490f4 000000e0`0b803000 : nt!PspExitThread+0x5ed
ffffd800`0969f960 fffff804`3623dce5     : 000000e0`00000224 ffff8706`f6d49080 ffff8706`f6d9f080 ffff8706`f6d59080 : nt!NtTerminateProcess+0xf2
ffffd800`0969f9e0 00007ffb`c8f2f384     : 00007ff7`4c601b7c 00000000`00000098 00000000`000000f8 00000000`00000000 : nt!KiSystemServiceCopyEnd+0x25 (TrapFrame @ ffffd800`0969f9e0)
000000e0`0b75f6f8 00007ff7`4c601b7c     : 00000000`00000098 00000000`000000f8 00000000`00000000 00000000`00000000 : ntdll!NtTerminateProcess+0x14
000000e0`0b75f700 00007ff7`4c601896     : 00000000`00000003 00000000`00000000 0000027e`3cc04710 00000000`00000000 : smss!NtProcessStartupW_AfterSecurityCookieInitialized+0x2dc
000000e0`0b75f780 00007ffb`c8eedfc5     : 00000000`00000000 00000000`00000000 00000000`00000000 00000000`00000000 : smss!NtProcessStartupW+0x16
000000e0`0b75f7b0 00000000`00000000     : 00000000`00000000 00000000`00000000 00000000`00000000 00000000`00000000 : ntdll!RtlUserThreadStart+0x35

PROCESS ffff8706f6d9f080
    SessionId: 0  Cid: 0224    Peb: e00b802000  ParentCid: 01a8
    DirBase: 1167f8000  ObjectTable: ffffa70729e18340  HandleCount:  38.
    Image: smss.exe

*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`090fa758 fffff804`3649929b     nt!PspExitProcess
01 ffffd800`090fa760 fffff804`364e08de     nt!PspProcessDelete+0x14b
02 ffffd800`090fa800 fffff804`365bd614     nt!ObpRemoveObjectRoutine+0x7e
03 ffffd800`090fa860 fffff804`360188a5     nt!ObpProcessRemoveObjectQueue+0x204
04 ffffd800`090fa900 fffff804`3600f4a7     nt!ExpWorkerThread+0x155
05 ffffd800`090faaf0 fffff804`3622de84     nt!PspSystemThreadStartup+0x57
06 ffffd800`090fab40 00000000`00000000     nt!KiStartSystemThread+0x34
Loading User Symbols
PEB is paged out (Peb.Ldr = 000000e0`0b802018).  Type ".hh dbgerr001" for details
 # Child-SP          RetAddr               Call Site
00 ffffd800`090fa758 fffff804`3649929b     nt!PspExitProcess
01 ffffd800`090fa760 fffff804`364e08de     nt!PspProcessDelete+0x14b
02 ffffd800`090fa800 fffff804`365bd614     nt!ObpRemoveObjectRoutine+0x7e
03 ffffd800`090fa860 fffff804`360188a5     nt!ObpProcessRemoveObjectQueue+0x204
04 ffffd800`090fa900 fffff804`3600f4a7     nt!ExpWorkerThread+0x155
05 ffffd800`090faaf0 fffff804`3622de84     nt!PspSystemThreadStartup+0x57
06 ffffd800`090fab40 00000000`00000000     nt!KiStartSystemThread+0x34
THREAD ffff8706f492d040  Cid 0004.0060  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 1
Not impersonating
Owning Process            ffff8706f48f6040       Image:         System
Attached Process          ffff8706f6d9f080       Image:         smss.exe
Wait Start TickCount      3750           Ticks: 0
Context Switch Count      46             IdealProcessor: 0             
UserTime                  00:00:00.000
KernelTime                00:00:00.062
Win32 Start Address nt!ExpWorkerThread (0xfffff80436018750)
Stack Init ffffd800090fab70 Current ffffd800090fa4f0
Base ffffd800090fb000 Limit ffffd800090f4000 Call 0000000000000000
Priority 13  BasePriority 13  IoPriority 2  PagePriority 5
Child-SP          RetAddr               : Args to Child                                                           : Call Site
ffffd800`090fa758 fffff804`3649929b     : 00000012`a05f2000 00000000`00000000 ffff8706`f6d9f080 00000000`00000000 : nt!PspExitProcess
ffffd800`090fa760 fffff804`364e08de     : ffff8706`f6d9f080 ffff8706`f6d9f050 ffffd800`090faa00 ffffd800`090faa00 : nt!PspProcessDelete+0x14b
ffffd800`090fa800 fffff804`365bd614     : 00000000`00000000 ffff8706`f6d9f050 ffffd800`090faa00 ffff8706`f48a0c50 : nt!ObpRemoveObjectRoutine+0x7e
ffffd800`090fa860 fffff804`360188a5     : ffff8706`f492d040 ffffd800`090faa00 ffff8706`f48a0c50 fffff804`00000000 : nt!ObpProcessRemoveObjectQueue+0x204
ffffd800`090fa900 fffff804`3600f4a7     : ffff8706`f492d040 00000000`0000337d ffff8706`f492d040 fffff804`36018750 : nt!ExpWorkerThread+0x155
ffffd800`090faaf0 fffff804`3622de84     : ffffc800`2c5e9180 ffff8706`f492d040 fffff804`3600f450 756d6571`2f737463 : nt!PspSystemThreadStartup+0x57
ffffd800`090fab40 00000000`00000000     : ffffd800`090fb000 ffffd800`090f4000 00000000`00000000 00000000`00000000 : nt!KiStartSystemThread+0x34

PROCESS ffff8706f6d9f080
    SessionId: 0  Cid: 0224    Peb: e00b802000  ParentCid: 01a8
    DirBase: 1167f8000  ObjectTable: 00000000  HandleCount:   0.
    Image: smss.exe

*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`097f7858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`097f7860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`097f7960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`097f79e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000a4`b98bf808 00007ff7`4c601b7c     0x00007ffb`c8f2f384
05 000000a4`b98bf810 00000000`00000098     0x00007ff7`4c601b7c
06 000000a4`b98bf818 00000000`000000f8     0x98
07 000000a4`b98bf820 00000000`00000000     0xf8
Loading User Symbols
..
 # Child-SP          RetAddr               Call Site
00 ffffd800`097f7858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`097f7860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`097f7960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`097f79e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000a4`b98bf808 00007ff7`4c601b7c     ntdll!NtTerminateProcess+0x14
05 000000a4`b98bf810 00007ff7`4c601896     smss!NtProcessStartupW_AfterSecurityCookieInitialized+0x2dc
06 000000a4`b98bf890 00007ffb`c8eedfc5     smss!NtProcessStartupW+0x16
07 000000a4`b98bf8c0 00000000`00000000     ntdll!RtlUserThreadStart+0x35
THREAD ffff8706f6ed1080  Cid 0270.0274  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 2
Not impersonating
DeviceMap                 ffffa70729207210
Owning Process            ffff8706f6ec3080       Image:         smss.exe
Attached Process          N/A            Image:         N/A
Wait Start TickCount      3792           Ticks: 1 (0:00:00:00.015)
Context Switch Count      9              IdealProcessor: 1             
UserTime                  00:00:00.000
KernelTime                00:00:00.187
Win32 Start Address smss!NtProcessStartupW (0x00007ff74c601880)
Stack Init ffffd800097f7b70 Current ffffd800097f6fd0
Base ffffd800097f8000 Limit ffffd800097f1000 Call 0000000000000000
Priority 9  BasePriority 8  IoPriority 2  PagePriority 5
Child-SP          RetAddr               : Args to Child                                                           : Call Site
ffffd800`097f7858 fffff804`364a9695     : ffff8706`f6ed1508 ffff8706`f6ed1508 ffff8706`f6ec3080 00000000`00000000 : nt!PspExitProcess
ffffd800`097f7860 fffff804`3649d4e2     : 00000000`00000000 ffff8706`f6ec3001 ffff8706`f6ed10f4 000000a4`b9abb000 : nt!PspExitThread+0x5ed
ffffd800`097f7960 fffff804`3623dce5     : ffff8706`00000270 ffff8706`f6ed1080 ffff8706`f6ec3080 ffff8706`f6ed9440 : nt!NtTerminateProcess+0xf2
ffffd800`097f79e0 00007ffb`c8f2f384     : 00007ff7`4c601b7c 00000000`00000098 00000000`000000f8 00000000`00000000 : nt!KiSystemServiceCopyEnd+0x25 (TrapFrame @ ffffd800`097f79e0)
000000a4`b98bf808 00007ff7`4c601b7c     : 00000000`00000098 00000000`000000f8 00000000`00000000 00000000`00000000 : ntdll!NtTerminateProcess+0x14
000000a4`b98bf810 00007ff7`4c601896     : 00000000`00000003 00000000`00000000 0000026f`f1404710 00000000`00000000 : smss!NtProcessStartupW_AfterSecurityCookieInitialized+0x2dc
000000a4`b98bf890 00007ffb`c8eedfc5     : 00000000`00000000 00000000`00000000 00000000`00000000 00000000`00000000 : smss!NtProcessStartupW+0x16
000000a4`b98bf8c0 00000000`00000000     : 00000000`00000000 00000000`00000000 00000000`00000000 00000000`00000000 : ntdll!RtlUserThreadStart+0x35

PROCESS ffff8706f6ec3080
    SessionId: 1  Cid: 0270    Peb: a4b9aba000  ParentCid: 01a8
    DirBase: 10f8af000  ObjectTable: ffffa7072e2d1b00  HandleCount:  41.
    Image: smss.exe

*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`096e73f8 fffff804`3649929b     nt!PspExitProcess
01 ffffd800`096e7400 fffff804`364e08de     nt!PspProcessDelete+0x14b
02 ffffd800`096e74a0 fffff804`360cf473     nt!ObpRemoveObjectRoutine+0x7e
03 ffffd800`096e7500 fffff804`364dd1c8     nt!ObfDereferenceObjectWithTag+0xc3
04 ffffd800`096e7540 fffff804`364da8b9     nt!ObpCloseHandle+0x2d8
05 ffffd800`096e7660 fffff804`3623dce5     nt!NtClose+0x39
06 ffffd800`096e7690 fffff804`3622e7b0     nt!KiSystemServiceCopyEnd+0x25
07 ffffd800`096e7828 fffff9d0`8c480f36     nt!KiServiceLinkage
08 ffffd800`096e7830 fffff9d0`8c480dd7     win32kbase!_RegisterLogonProcess+0x126
09 ffffd800`096e78a0 fffff9d0`8d33f05e     win32kbase!NtUserRegisterLogonProcess+0x157
0a ffffd800`096e79b0 fffff804`3623dce5     win32k!NtUserRegisterLogonProcess+0x16
0b ffffd800`096e79e0 00007ffb`c6c9b1f4     nt!KiSystemServiceCopyEnd+0x25
0c 00000052`858ef488 00000000`00000000     0x00007ffb`c6c9b1f4
Loading User Symbols
PEB is paged out (Peb.Ldr = 000000a4`b9aba018).  Type ".hh dbgerr001" for details
 # Child-SP          RetAddr               Call Site
00 ffffd800`096e73f8 fffff804`3649929b     nt!PspExitProcess
01 ffffd800`096e7400 fffff804`364e08de     nt!PspProcessDelete+0x14b
02 ffffd800`096e74a0 fffff804`360cf473     nt!ObpRemoveObjectRoutine+0x7e
03 ffffd800`096e7500 fffff804`364dd1c8     nt!ObfDereferenceObjectWithTag+0xc3
04 ffffd800`096e7540 fffff804`364da8b9     nt!ObpCloseHandle+0x2d8
05 ffffd800`096e7660 fffff804`3623dce5     nt!NtClose+0x39
06 ffffd800`096e7690 fffff804`3622e7b0     nt!KiSystemServiceCopyEnd+0x25
07 ffffd800`096e7828 fffff9d0`8c480f36     nt!KiServiceLinkage
08 ffffd800`096e7830 fffff9d0`8c480dd7     win32kbase!_RegisterLogonProcess+0x126
09 ffffd800`096e78a0 fffff9d0`8d33f05e     win32kbase!NtUserRegisterLogonProcess+0x157
0a ffffd800`096e79b0 fffff804`3623dce5     win32k!NtUserRegisterLogonProcess+0x16
0b ffffd800`096e79e0 00007ffb`c6c9b1f4     nt!KiSystemServiceCopyEnd+0x25
0c 00000052`858ef488 00000000`00000000     0x00007ffb`c6c9b1f4
THREAD ffff8706f6f1a080  Cid 02d4.02d8  Teb: 0000005285a8a000 Win32Thread: ffff8706f6f25320 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f19080       Image:         winlogon.exe
Attached Process          ffff8706f6ec3080       Image:         smss.exe
Wait Start TickCount      3815           Ticks: 1 (0:00:00:00.015)
Context Switch Count      18             IdealProcessor: 1             
UserTime                  00:00:00.078
KernelTime                00:00:00.218
Win32 Start Address 0x00007ff7aed40bb0
Stack Init ffffd800096e7b70 Current ffffd800096e69f0
Base ffffd800096e8000 Limit ffffd800096e1000 Call 0000000000000000
Priority 15  BasePriority 15  IoPriority 2  PagePriority 5
Child-SP          RetAddr               : Args to Child                                                           : Call Site
ffffd800`096e73f8 fffff804`3649929b     : ffff8706`f48f6040 00000000`00000000 ffff8706`f6ec3080 00000000`00000000 : nt!PspExitProcess
ffffd800`096e7400 fffff804`364e08de     : ffff8706`f6ec3080 ffff8706`f6ec3050 ffffd800`096e75f9 fffff804`360d4dd9 : nt!PspProcessDelete+0x14b
ffffd800`096e74a0 fffff804`360cf473     : 00000000`00000000 00000000`00000000 ffffd800`096e75f9 ffff8706`f6ec3080 : nt!ObpRemoveObjectRoutine+0x7e
ffffd800`096e7500 fffff804`364dd1c8     : ffffffff`fffffffd 00000000`00000001 00000000`00000001 ffff8706`f48cc140 : nt!ObfDereferenceObjectWithTag+0xc3
ffffd800`096e7540 fffff804`364da8b9     : ffffa707`00000003 00000000`00000250 ffffffff`80001b84 fffff804`382a75d8 : nt!ObpCloseHandle+0x2d8
ffffd800`096e7660 fffff804`3623dce5     : ffff8706`f6f1a080 ffffd800`096e76b0 ffffa707`2aaead80 fffff804`382a7786 : nt!NtClose+0x39
ffffd800`096e7690 fffff804`3622e7b0     : fffff9d0`8c480f36 00000000`00000000 00000000`0000c350 00000000`000186a0 : nt!KiSystemServiceCopyEnd+0x25 (TrapFrame @ ffffd800`096e7690)
ffffd800`096e7828 fffff9d0`8c480f36     : 00000000`00000000 00000000`0000c350 00000000`000186a0 00000000`00030d40 : nt!KiServiceLinkage
ffffd800`096e7830 fffff9d0`8c480dd7     : 00000000`00000000 ffffd800`096e7949 0000019c`5210457c 00000000`00000000 : win32kbase!_RegisterLogonProcess+0x126
ffffd800`096e78a0 fffff9d0`8d33f05e     : ffff8706`f6f1a080 00007ff7`aedb9178 0000019c`52104710 0000019c`521046f8 : win32kbase!NtUserRegisterLogonProcess+0x157
ffffd800`096e79b0 fffff804`3623dce5     : ffff8706`f6f1a080 0bb0fca4`072f0000 00000000`00000001 ffff8706`00000000 : win32k!NtUserRegisterLogonProcess+0x16
ffffd800`096e79e0 00007ffb`c6c9b1f4     : 00000000`00000000 00000000`00000000 00000000`00000000 00000000`00000000 : nt!KiSystemServiceCopyEnd+0x25 (TrapFrame @ ffffd800`096e79e0)
00000052`858ef488 00000000`00000000     : 00000000`00000000 00000000`00000000 00000000`00000000 00000000`00000000 : 0x00007ffb`c6c9b1f4

PROCESS ffff8706f6ec3080
    SessionId: 1  Cid: 0270    Peb: a4b9aba000  ParentCid: 01a8
    DirBase: 10f8af000  ObjectTable: 00000000  HandleCount:   0.
    Image: smss.exe

*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`09832858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`09832860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`09832960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`098329e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000c7`811ff7f8 00007ffb`c8ee1378     0x00007ffb`c8f2f384
05 000000c7`811ff800 00000000`c0000001     0x00007ffb`c8ee1378
06 000000c7`811ff808 00000000`00000000     0xc0000001
Loading User Symbols
...............
 # Child-SP          RetAddr               Call Site
00 ffffd800`09832858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`09832860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`09832960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`098329e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000c7`811ff7f8 00007ffb`c8ee1378     ntdll!NtTerminateProcess+0x14
05 000000c7`811ff800 00007ffb`c82a82bb     ntdll!RtlExitUserProcess+0xb8
06 000000c7`811ff830 00007ff6`1ff15182     KERNEL32!ExitProcessImplementation+0xb
07 000000c7`811ff860 00007ff6`1ff14924     lsass!wmain+0x30b2
08 000000c7`811ff890 00007ffb`c82a26bd     lsass!_wmainCRTStartup+0x74
09 000000c7`811ff8c0 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
0a 000000c7`811ff8f0 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
DeviceMap                 ffffa70729207210
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Attached Process          N/A            Image:         N/A
Wait Start TickCount      3943           Ticks: 2 (0:00:00:00.031)
Context Switch Count      15             IdealProcessor: 1             
UserTime                  00:00:00.078
KernelTime                00:00:00.343
Win32 Start Address lsass!wmainCRTStartup (0x00007ff61ff14940)
Stack Init ffffd80009832b70 Current ffffd80009831fd0
Base ffffd80009833000 Limit ffffd8000982c000 Call 0000000000000000
Priority 9  BasePriority 9  IoPriority 2  PagePriority 5
Child-SP          RetAddr               : Args to Child                                                           : Call Site
ffffd800`09832858 fffff804`364a9695     : ffff8706`f6f4c508 ffff8706`f6f4c508 ffff8706`f6f8c080 00000000`00000000 : nt!PspExitProcess
ffffd800`09832860 fffff804`3649d4e2     : 00000000`c0000001 ffff8706`f6f8c001 ffff8706`f6f4c0f4 000000c7`812e7000 : nt!PspExitThread+0x5ed
ffffd800`09832960 fffff804`3623dce5     : ffff8706`00000318 ffff8706`f6f4c080 ffff8706`f6f8c080 ffff8706`c0000034 : nt!NtTerminateProcess+0xf2
ffffd800`098329e0 00007ffb`c8f2f384     : 00007ffb`c8ee1378 00000000`c0000001 00000000`00000000 00000000`00000000 : nt!KiSystemServiceCopyEnd+0x25 (TrapFrame @ ffffd800`098329e0)
000000c7`811ff7f8 00007ffb`c8ee1378     : 00000000`c0000001 00000000`00000000 00000000`00000000 00000000`00000000 : ntdll!NtTerminateProcess+0x14
000000c7`811ff800 00007ffb`c82a82bb     : 0000021c`3ca06fe0 000000c7`811ff860 00007b0f`232e9cbc 00000000`00000000 : ntdll!RtlExitUserProcess+0xb8
000000c7`811ff830 00007ff6`1ff15182     : 00000000`0000001f 00000000`00000007 00000000`000000bc 00000000`00000000 : KERNEL32!ExitProcessImplementation+0xb
000000c7`811ff860 00007ff6`1ff14924     : 00000000`00000001 00000000`00000009 00000000`00000000 00000000`00000000 : lsass!wmain+0x30b2
000000c7`811ff890 00007ffb`c82a26bd     : 00000000`00000000 000000c7`811ff8d0 00000000`00000000 00000000`00000000 : lsass!_wmainCRTStartup+0x74
000000c7`811ff8c0 00007ffb`c8eedfb8     : 00000000`00000000 00000000`00000000 00000000`00000000 00000000`00000000 : KERNEL32!BaseThreadInitThunk+0x1d
000000c7`811ff8f0 00000000`00000000     : 00000000`00000000 00000000`00000000 00000000`00000000 00000000`00000000 : ntdll!RtlUserThreadStart+0x28

PROCESS ffff8706f6f8c080
    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278
    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.
    Image: lsass.exe

*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`096779d8 fffff804`3623dce5     nt!NtShutdownSystem
01 ffffd800`096779e0 00007ffb`c8f32654     nt!KiSystemServiceCopyEnd+0x25
02 000000bc`6e17f1c8 00007ff6`09d43905     ntdll!NtShutdownSystem+0x14
03 000000bc`6e17f1d0 00000000`00000000     0x00007ff6`09d43905
rax=fffff804363f4c90 rbx=ffff8706f6f4c080 rcx=0000000000000001
rdx=0000000000000000 rsi=000000bc6e17f2d8 rdi=0000000000000000
rip=fffff804363f4c90 rsp=ffffd800096779d8 rbp=ffffd80009677a60
 r8=000000bc6e17f0c8  r9=0000000000000000 r10=fffff804363f4c90
r11=0000000000527e20 r12=0000000000000000 r13=00007ff609d82208
r14=0000000000000001 r15=0000000000000001
iopl=0         nv up ei pl zr na po nc
cs=0010  ss=0018  ds=002b  es=002b  fs=0053  gs=002b             efl=00040246
nt!NtShutdownSystem:
fffff804`363f4c90 4883ec28        sub     rsp,28h
Loading User Symbols
.................
 # Child-SP          RetAddr               Call Site
00 ffffd800`096779d8 fffff804`3623dce5     nt!NtShutdownSystem
01 ffffd800`096779e0 00007ffb`c8f32654     nt!KiSystemServiceCopyEnd+0x25
02 000000bc`6e17f1c8 00007ff6`09d43905     ntdll!NtShutdownSystem+0x14
03 000000bc`6e17f1d0 00007ff6`09d3e7fe     wininit!InitiatePanicSystemShutdown+0x245
04 000000bc`6e17f290 00007ffb`c82a26bd     wininit!SystemProcessDeathWorker+0x32e
05 000000bc`6e17f960 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
06 000000bc`6e17f990 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 000000bc6dd7f000 Win32Thread: 0000000000000000 RUNNING on processor 2
Not impersonating
DeviceMap                 ffffa70729207210
Owning Process            ffff8706f6ed3080       Image:         wininit.exe
Attached Process          N/A            Image:         N/A
Wait Start TickCount      4015           Ticks: 3840 (0:00:01:00.000)
Context Switch Count      5              IdealProcessor: 2             
UserTime                  00:00:00.000
KernelTime                00:00:00.031
Win32 Start Address wininit!SystemProcessDeathWorker (0x00007ff609d3e4d0)
Stack Init ffffd80009677b70 Current ffffd800096775b0
Shutdown occurred at (Sun Nov 29 18:32:27.000 2026 (UTC + 0:00))...unloading all symbol tables.
'@
    }

    AfterAll {
        foreach ($p in $script:r27MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r27Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes the init script with the exit user-mode reload and no trap read (round 27; round 31 removes the panic breakpoint and the exit read)' {
        Write-CleanKdInitScript -InitScriptPath $script:r27KdInit
        $lines = Get-Content -LiteralPath $script:r27KdInit
        $lines.Count | Should -Be 11
        $lines[0] | Should -Be '.echo *** KD-INIT START ***'
        $lines[1] | Should -Match 'bu nt!KeBugCheckEx'
        # Round 27: no `.trap` anywhere -- the round 26 log
        # falsified the trap-frame read (registers zeroed, `du`
        # mis-parsed, rdi already 0). The shutdown command ends
        # at `!process 0 0; g` and the panic strings stay
        # uncollected from this hit.
        $lines[2] | Should -Match 'bu nt!NtShutdownSystem'
        $lines[2] | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $lines[2] | Should -Match '\bk\b; r; \.reload /user; k; !thread; !peb; !process 0 0; g"$'
        $lines[2] | Should -Not -Match '\.trap'
        $lines[3] | Should -Match 'bu nt!HalpPowerWriteResetCommand'
        $lines[3] | Should -Match 'HALPPOWERWRITERESETCOMMAND HIT'
        # Round 27: the exit command runs `.reload /user; k`
        # after the first `k` -- the same mechanism round 24
        # proved at the shutdown hit -- so the user-mode frames
        # resolve live to the lsass-internal caller instead of
        # stopping at bare addresses (round 26). Round 31: its
        # LASTERROR read is deleted (five rounds of `Memory
        # access error`, zero产出).
        $lines[4] | Should -Be 'bu nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; g"'
        # Round 31: the wininit panic breakpoint, the `sxe
        # ld:wininit` trap and the bare `ld wininit` are all
        # deleted (nine rounds deferred, zero产出), so the
        # NtTerminateProcess breakpoint moves up to index 5 and
        # gains the LSA error-history reads.
        $lines[5] | Should -Be 'bu nt!NtTerminateProcess ".echo *** NTTERMINATE HIT ***; !thread; ? @rcx; ? @rdx; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; .reload /user; .echo *** LSAERR ***; .catch { ? dwo(lsasrv+0x177c48) }; .catch { ? poi(lsasrv+0x177c40) }; .echo *** LSAERR 0 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x0) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x8) }; .echo *** LSAERR 1 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x10) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x18) }; .echo *** LSAERR 2 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x20) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x28) }; .echo *** LSAERR 3 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x30) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x38) }; .echo *** LSAERR 4 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x40) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x48) }; .echo *** LSAERR LAST ***; .catch { ? poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10)) }; .catch { du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8)) }; .echo *** MININT-NS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT}; .echo *** MININT-POSNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\CrashControl}; .echo *** MININT-SELECTNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\Select}; .echo *** MININT-HIVELIST ***; .catch { !reg hivelist }; g"'
        $lines[7] | Should -Be 'bl'
        $lines[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $lines[9] | Should -Be 'g'
        $lines[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
        ($lines -join "`n") | Should -Not -Match '\.trap'
        # No `.if` anywhere: a breakpoint command that fails to parse
        # would swallow `g` and freeze the guest at the breakpoint.
        ($lines -join "`n") | Should -Not -Match '\.if'
    }

    It 'names the lsass-internal caller of the exit from the second k (round 27)' {
        # The acceptance case: the exit block's second `k` (after
        # `.reload /user`) resolves the user-mode frames, so the
        # stack names lsass!wmain -- the function that exits with
        # the init status via ExitProcess -- above
        # ntdll!RtlExitUserProcess+0xb8 and
        # KERNEL32!ExitProcess. The killer is lsass itself
        # (self-termination, not a kill from wininit).
        $parsed = ConvertFrom-CleanKdLog -Content $script:r27KdLogLsassExit -Transport 'kdnet'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.ProcessExitImages.Count | Should -Be 2
        $parsed.ProcessExitImages[0] | Should -Be 'lsass.exe'
        $parsed.ProcessExitImages[1] | Should -Be 'wininit.exe'
        $parsed.ProcessExitKillers.Count | Should -Be 2
        $parsed.ProcessExitKillers[0] | Should -Be 'lsass.exe'
        $parsed.ProcessExitKillers[1] | Should -Be 'wininit.exe'
        $parsed.ProcessExitStacks.Count | Should -Be 2
        $parsed.ProcessExitStacks[0] | Should -Match 'nt!PspExitProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'nt!NtTerminateProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'ntdll!NtTerminateProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'ntdll!RtlExitUserProcess\+0xb8'
        $parsed.ProcessExitStacks[0] | Should -Match 'KERNEL32!ExitProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'lsass!wmain'
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'lsass.exe'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'leaves the shutdown strings empty when the command runs no trap read (round 27)' {
        # No `.trap` block anywhere in this log (the round 27
        # command never issues it), so the ShutdownStrings scan
        # has nothing to anchor on -- the strings stay empty,
        # never guessed, while the shutdown itself is still
        # captured.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r27KdLogLsassExit -Transport 'kdnet'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownStrings.Count | Should -Be 0
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'mock process exit then shutdown: exit user-mode frames wire through (round 27)' {
        # Same -processexit shape as round 26, now with the round
        # 27 command: each exit block runs the second `k` after
        # `.reload /user`, and the shutdown block has no `.trap`
        # read. The parser must name csrss.exe (not wininit.exe)
        # as the dead process, with csrss.exe as its killer, the
        # resolved user-mode exit frames, and empty shutdown
        # strings.
        $log = Join-Path $script:r27Work 'micpe-kd-processexit.log'
        Write-CleanKdInitScript -InitScriptPath $script:r27KdInit | Out-Null
        $proc = Start-R27MockKd -KdLogPath $log -InitPath $script:r27KdInit -ExtraArgs @('-bonc', '-processexit')
        $state = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $script:r27KdInit -State @{} -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
        $state['Done'] | Should -BeTrue
        $state['InitScriptRan'] | Should -BeTrue
        $state['BuIssued'] | Should -BeTrue
        $content = Get-Content -LiteralPath $log -Raw
        $content | Should -Match 'PROCESS EXIT'
        $content | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $content | Should -Not -Match '\.trap @rsp'
        $parsed = ConvertFrom-CleanKdLog -Content $content -Transport 'kdnet'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'csrss.exe'
        $parsed.DeadProcessKiller | Should -Be 'csrss.exe'
        $parsed.ProcessExitKillers[0] | Should -Be 'csrss.exe'
        $parsed.ProcessExitStacks[0] | Should -Match 'nt!NtTerminateProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'ntdll!NtTerminateProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'ntdll!RtlExitUserProcess'
        $parsed.ProcessExitStacks[0] | Should -Match 'KERNEL32!ExitProcess'
        $parsed.ShutdownStrings.Count | Should -Be 0
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'wires the lsass symbol pre-stage into the session like wininit (round 27)' {
        # Source-level wiring (execution needs a Windows host with
        # symchk + wimlib): the lsass pre-stage functions exist
        # with the same shape as the round 22 wininit pre-stage,
        # the session calls it right after the wininit pre-stage
        # into the same cache, and the summary file gets a round
        # 27 lsass section.
        $script:r27Verify | Should -Match 'Invoke-CleanLsassSymbolPrestage'
        $script:r27Verify | Should -Match 'Get-CleanCachedLsassPdb'
        $script:r27Verify | Should -Match 'Test-CleanLsassSymbolCache'
        $script:r27Verify | Should -Match 'Expand-CleanLsassFromWim'
        $script:r27Verify | Should -Match 'lsass\.exe'
        $script:r27Verify | Should -Match 'lsassPrestageResult'
        $script:r27Verify | Should -Match 'kd-symbol-prestage-lsass'
        $script:r27Verify | Should -Match 'lsass symbol pre-stage \(round 27\)'
    }

    It 'names lsass as the dead process when exit blocks run past 50 lines (round 28)' {
        # Regression for the round 27 verdict bug: the CI verdict
        # said smss.exe while the log order proves the last exit
        # before the shutdown was lsass.exe Cid 0318. The round 27
        # exit command runs a second `k` after `.reload /user`,
        # which stretches each exit block: the lsass block is 52
        # lines from marker to Image, one smss cleanup block is
        # 61 -- both past the old 50-line scan window, so the
        # parser dropped them and fell back to the last smss
        # block it did see. The window is now 100 lines.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r27KdLogLongExitBlocks -Transport 'kdnet'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.ProcessExitImages.Count | Should -Be 5
        $parsed.ProcessExitImages[0] | Should -Be 'smss.exe'
        $parsed.ProcessExitImages[1] | Should -Be 'smss.exe'
        $parsed.ProcessExitImages[2] | Should -Be 'smss.exe'
        $parsed.ProcessExitImages[3] | Should -Be 'smss.exe'
        $parsed.ProcessExitImages[4] | Should -Be 'lsass.exe'
        $parsed.ProcessExitKillers[0] | Should -Be 'smss.exe'
        $parsed.ProcessExitKillers[1] | Should -Be 'System'
        $parsed.ProcessExitKillers[2] | Should -Be 'smss.exe'
        $parsed.ProcessExitKillers[3] | Should -Be 'winlogon.exe'
        $parsed.ProcessExitKillers[4] | Should -Be 'lsass.exe'
        # The second `k` (after .reload /user) resolves the
        # user-mode frames: lsass!wmain+0x30b2 is what called
        # ExitProcess(0xC0000001).
        $parsed.ProcessExitStacks[4] | Should -Match 'lsass!wmain\+0x30b2'
        $parsed.ProcessExitStacks[4] | Should -Match 'ntdll!RtlExitUserProcess'
        $parsed.ProcessExitStacks[4] | Should -Match 'KERNEL32!ExitProcessImplementation'
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'lsass.exe'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }
}

Describe 'Round 42 seed (rerun 29) KD last-error read at NtTerminateProcess' {
    BeforeAll {
        # Same dot-source pattern as the round 27 block.
        $script:r29Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r29-$(Get-Random)"
        $script:r29Share = Join-Path $script:r29Dir 'share'
        New-Item -ItemType Directory -Path $script:r29Share -Force | Out-Null
        $script:r29Iso = Join-Path $script:r29Dir 'test.iso'
        New-Item -ItemType File -Path $script:r29Iso -Force | Out-Null
        $script:r29Work = Join-Path $script:r29Dir 'work'
        New-Item -ItemType Directory -Path $script:r29Work -Force | Out-Null
        $script:r29Code = Join-Path $script:r29Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r29Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r29Iso -OvmfPath $script:r29Code -WorkDir $script:r29Work
        $script:r29Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r29KdInit = Join-Path $script:r29Work 'kd-init.txt'
        $script:r29MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r29Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R29MockKd {
            # Same launcher as the round 27 block.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r29Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r29MockProcs.Add($proc)
            return $proc
        }

        function Stop-R29MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }

        # Synthetic kdnet transcript modeled on the REAL round 27
        # micpe-kd.log shape (main-dialogue-verified): the
        # NtTerminateProcess hit fires BEFORE the PspExitProcess
        # hit (RtlExitUserProcess -> NtTerminateProcess ->
        # PspExitThread -> PspExitProcess), so its thread is
        # still alive and its Teb is a real address
        # (000000c7812e7000), while the exit block's !thread
        # shows Teb 0 -- the r27/r28 logs show Teb 0 for all six
        # exiting threads (round 31: the exit command no longer
        # reads LastErrorValue at all). The LastErrorValue here
        # (0xC0000225 = STATUS_NOT_FOUND) is a SYNTHETIC example
        # value chosen for the parser test -- it is NOT a measured
        # lsass failure, and must never be quoted as one.
        $script:r29KdLogNtTerminate = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225

*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`09832858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`09832860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`09832960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`098329e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000c7`811ff7f8 00007ffb`c8ee1378     ntdll!NtTerminateProcess+0x14
05 000000c7`811ff800 00007ffb`c82a82bb     ntdll!RtlExitUserProcess+0xb8
06 000000c7`811ff830 00007ff6`1ff15182     KERNEL32!ExitProcessImplementation+0xb
07 000000c7`811ff860 00007ff6`1ff14924     lsass!wmain+0x30b2
08 000000c7`811ff890 00007ffb`c82a26bd     lsass!_wmainCRTStartup+0x74
09 000000c7`811ff8c0 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
0a 000000c7`811ff8f0 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
PROCESS ffff8706f6f8c080
    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278
    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.
    Image: lsass.exe

*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`096779d8 fffff804`3623dce5     nt!NtShutdownSystem
01 ffffd800`096779e0 00007ffb`c8f32654     nt!KiSystemServiceCopyEnd+0x25
02 000000bc`6e17f1c8 00007ff6`09d43905     ntdll!NtShutdownSystem+0x14
03 000000bc`6e17f1d0 00007ff6`09d3e7fe     wininit!InitiatePanicSystemShutdown+0x245
04 000000bc`6e17f290 00007ffb`c82a26bd     wininit!SystemProcessDeathWorker+0x32e
05 000000bc`6e17f960 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
06 000000bc`6e17f990 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 000000bc6dd7f000 Win32Thread: 0000000000000000 RUNNING on processor 2
Not impersonating
Owning Process            ffff8706f6ed3080       Image:         wininit.exe
'@

        # Same shape as the fixture above, but with NO
        # NTTERMINATE block at all: no LastError read exists
        # (round 31: the exit command no longer reads it), so
        # LastErrorValue stays empty -- never guessed.
        $script:r29KdLogLastErrorFail = @'
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`09832858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`09832860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`09832960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`098329e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000c7`811ff7f8 00007ffb`c8ee1378     ntdll!NtTerminateProcess+0x14
05 000000c7`811ff800 00007ffb`c82a82bb     ntdll!RtlExitUserProcess+0xb8
06 000000c7`811ff830 00007ff6`1ff15182     KERNEL32!ExitProcessImplementation+0xb
07 000000c7`811ff860 00007ff6`1ff14924     lsass!wmain+0x30b2
08 000000c7`811ff890 00007ffb`c82a26bd     lsass!_wmainCRTStartup+0x74
09 000000c7`811ff8c0 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
0a 000000c7`811ff8f0 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
PROCESS ffff8706f6f8c080
    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278
    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.
    Image: lsass.exe

*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`096779d8 fffff804`3623dce5     nt!NtShutdownSystem
01 ffffd800`096779e0 00007ffb`c8f32654     nt!KiSystemServiceCopyEnd+0x25
02 000000bc`6e17f1c8 00007ff6`09d43905     ntdll!NtShutdownSystem+0x14
03 000000bc`6e17f1d0 00007ff6`09d3e7fe     wininit!InitiatePanicSystemShutdown+0x245
04 000000bc`6e17f290 00007ffb`c82a26bd     wininit!SystemProcessDeathWorker+0x32e
05 000000bc`6e17f960 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
06 000000bc`6e17f990 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 000000bc6dd7f000 Win32Thread: 0000000000000000 RUNNING on processor 2
Not impersonating
Owning Process            ffff8706f6ed3080       Image:         wininit.exe
'@

    }

    AfterAll {
        foreach ($p in $script:r29MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r29Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes the init script with the last-error read and the NtTerminateProcess breakpoint (round 29; round 31 removes the panic breakpoint and the exit read)' {
        Write-CleanKdInitScript -InitScriptPath $script:r29KdInit
        $lines = Get-Content -LiteralPath $script:r29KdInit
        $lines.Count | Should -Be 11
        $lines[0] | Should -Be '.echo *** KD-INIT START ***'
        $lines[1] | Should -Match 'bu nt!KeBugCheckEx'
        $lines[2] | Should -Match 'bu nt!NtShutdownSystem'
        $lines[2] | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $lines[3] | Should -Match 'bu nt!HalpPowerWriteResetCommand'
        $lines[3] | Should -Match 'HALPPOWERWRITERESETCOMMAND HIT'
        # Round 31: the exit command's LASTERROR read is deleted
        # (five rounds of `Memory access error`, zero产出 -- the
        # exiting thread's Teb is already 0). The exit breakpoint
        # itself stays.
        $lines[4] | Should -Be 'bu nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; g"'
        # Round 31: the wininit panic breakpoint, the `sxe
        # ld:wininit` trap and the bare `ld wininit` are all
        # deleted (nine rounds deferred, zero产出), so the
        # NtTerminateProcess breakpoint moves up to index 5 and
        # gains the LSA error-history reads. NtTerminateProcess
        # is a kernel export, so `bu` binds like the other kernel
        # breakpoints; at its entry the thread is still alive and
        # the TEB is valid, so this is the earliest point the
        # LastErrorValue can be read.
        $lines[5] | Should -Be 'bu nt!NtTerminateProcess ".echo *** NTTERMINATE HIT ***; !thread; ? @rcx; ? @rdx; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; .reload /user; .echo *** LSAERR ***; .catch { ? dwo(lsasrv+0x177c48) }; .catch { ? poi(lsasrv+0x177c40) }; .echo *** LSAERR 0 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x0) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x8) }; .echo *** LSAERR 1 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x10) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x18) }; .echo *** LSAERR 2 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x20) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x28) }; .echo *** LSAERR 3 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x30) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x38) }; .echo *** LSAERR 4 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x40) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x48) }; .echo *** LSAERR LAST ***; .catch { ? poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10)) }; .catch { du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8)) }; .echo *** MININT-NS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT}; .echo *** MININT-POSNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\CrashControl}; .echo *** MININT-SELECTNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\Select}; .echo *** MININT-HIVELIST ***; .catch { !reg hivelist }; g"'
        $lines[7] | Should -Be 'bl'
        $lines[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $lines[9] | Should -Be 'g'
        $lines[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
        ($lines -join "`n") | Should -Not -Match '\.trap'
        # No `.if` anywhere: a breakpoint command that fails to parse
        # would swallow `g` and freeze the guest at the breakpoint.
        ($lines -join "`n") | Should -Not -Match '\.if'
    }

    It 'reads the last error, handle and exit code from the NtTerminateProcess hit (round 29)' {
        # The acceptance case: the NtTerminateProcess hit reads
        # the thread's LastErrorValue while it is still alive
        # (Teb real), the handle (-1 = self-termination) and the
        # exit code (0xC0000001 = the lsass self-kill). (Round 31:
        # the exit command no longer reads LastErrorValue at
        # all.) The 0xC0000225 value is the
        # fixture's synthetic example, not a measured lsass
        # failure -- the test proves the wiring, not the value.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r29KdLogNtTerminate -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'lsass.exe'
        $parsed.NtTerminateBlocks[0].Handle | Should -Be -1
        $parsed.NtTerminateBlocks[0].ExitCode | Should -Be 3221225473
        $parsed.NtTerminateBlocks[0].LastErrorValue | Should -Be 3221226021
        $parsed.LastErrorValue | Should -Be 3221226021
        $parsed.LastErrorSource | Should -Be 'ntterminate'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'lsass.exe'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'leaves LastErrorValue empty when there is no NTTERMINATE block (round 29)' {
        # No NTTERMINATE block in this log: no LastError read
        # exists at all, so the value stays empty -- never
        # guessed -- and the dead process is still named.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r29KdLogLastErrorFail -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeFalse
        $parsed.LastErrorValue | Should -BeNullOrEmpty
        $parsed.LastErrorSource | Should -BeNullOrEmpty
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'lsass.exe'
        $parsed.ShutdownRequested | Should -BeTrue
    }

    It 'mock ntterminate then exit then shutdown wires through (round 29)' {
        # The mock emits the NTTERMINATE block first (the
        # NtTerminateProcess hit precedes the PspExitProcess
        # hit), then the exit sequence, then the shutdown hit.
        # (Round 31: the exit sequence no longer carries a
        # LASTERROR read.) Round 30: the csrss block's synthetic
        # value is recorded on the block but NOT taken as the
        # result -- only lsass + exit 0xC0000001 counts -- while
        # csrss.exe is still named as the dead process.
        $log = Join-Path $script:r29Work 'micpe-kd-ntterminate.log'
        Write-CleanKdInitScript -InitScriptPath $script:r29KdInit | Out-Null
        $proc = Start-R29MockKd -KdLogPath $log -InitPath $script:r29KdInit -ExtraArgs @('-bonc', '-ntterminate', '-processexit')
        $state = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $script:r29KdInit -State @{} -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
        $state['Done'] | Should -BeTrue
        $state['InitScriptRan'] | Should -BeTrue
        $state['BuIssued'] | Should -BeTrue
        $content = Get-Content -LiteralPath $log -Raw
        $content | Should -Match 'NTTERMINATE HIT'
        $content | Should -Match 'PROCESS EXIT'
        $content | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $parsed = ConvertFrom-CleanKdLog -Content $content -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'csrss.exe'
        $parsed.NtTerminateBlocks[0].Handle | Should -Be -1
        $parsed.NtTerminateBlocks[0].ExitCode | Should -Be 3221225473
        $parsed.NtTerminateBlocks[0].LastErrorValue | Should -Be 3221226021
        # Round 30: the csrss block's synthetic value is recorded
        # on the block but no longer taken -- only lsass + exit
        # 0xC0000001 counts as the result.
        $parsed.LastErrorValue | Should -BeNullOrEmpty
        $parsed.LastErrorSource | Should -BeNullOrEmpty
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'csrss.exe'
        $parsed.DeadProcessKiller | Should -Be 'csrss.exe'
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'verdict names the last error only when a non-zero value was read (round 29)' {
        # Source-level wiring (the verdict itself is thrown
        # inside Invoke-QemuVerify on the CI host): the verdict
        # appends the last-error suffix only when the parser
        # actually read a non-zero value -- a 0 (LastError never
        # set) or an empty read stays out of the verdict.
        $script:r29Verify | Should -Match 'last error at exit'
        $script:r29Verify | Should -Match 'LastErrorValue'
        $script:r29Verify | Should -Match 'LastErrorSource'
    }
}

Describe 'Round 42 seed (rerun 30) KD .catch-guarded last-error read' {
    BeforeAll {
        # Same dot-source pattern as the round 29 block.
        $script:r30Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r30-$(Get-Random)"
        $script:r30Share = Join-Path $script:r30Dir 'share'
        New-Item -ItemType Directory -Path $script:r30Share -Force | Out-Null
        $script:r30Iso = Join-Path $script:r30Dir 'test.iso'
        New-Item -ItemType File -Path $script:r30Iso -Force | Out-Null
        $script:r30Work = Join-Path $script:r30Dir 'work'
        New-Item -ItemType Directory -Path $script:r30Work -Force | Out-Null
        $script:r30Code = Join-Path $script:r30Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r30Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r30Iso -OvmfPath $script:r30Code -WorkDir $script:r30Work
        $script:r30Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r30KdInit = Join-Path $script:r30Work 'kd-init.txt'
        $script:r30MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r30Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R30MockKd {
            # Same launcher as the round 29 block.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r30Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r30MockProcs.Add($proc)
            return $proc
        }

        function Stop-R30MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }

        # Shared tails (proven round 29 shapes, minus the
        # PspExitProcess LASTERROR read the round 31 command no
        # longer performs): a PROCESS EXIT block for lsass
        # (second `k` after `.reload /user` resolves
        # lsass!wmain+0x30b2, so the killer is lsass) or smss,
        # then the shutdown hit naming wininit.exe as the caller.
        $script:r30ShutdownTail = @'
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`096779d8 fffff804`3623dce5     nt!NtShutdownSystem
01 ffffd800`096779e0 00007ffb`c8f32654     nt!KiSystemServiceCopyEnd+0x25
02 000000bc`6e17f1c8 00007ff6`09d43905     ntdll!NtShutdownSystem+0x14
03 000000bc`6e17f1d0 00007ff6`09d3e7fe     wininit!InitiatePanicSystemShutdown+0x245
04 000000bc`6e17f290 00007ffb`c82a26bd     wininit!SystemProcessDeathWorker+0x32e
05 000000bc`6e17f960 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
06 000000bc`6e17f990 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 000000bc6dd7f000 Win32Thread: 0000000000000000 RUNNING on processor 2
Not impersonating
Owning Process            ffff8706f6ed3080       Image:         wininit.exe
'@
        $script:r30ExitTailLsass = @'
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`09832858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`09832860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`09832960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`098329e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000c7`811ff7f8 00007ffb`c8ee1378     ntdll!NtTerminateProcess+0x14
05 000000c7`811ff800 00007ffb`c82a82bb     ntdll!RtlExitUserProcess+0xb8
06 000000c7`811ff830 00007ff6`1ff15182     KERNEL32!ExitProcessImplementation+0xb
07 000000c7`811ff860 00007ff6`1ff14924     lsass!wmain+0x30b2
08 000000c7`811ff890 00007ffb`c82a26bd     lsass!_wmainCRTStartup+0x74
09 000000c7`811ff8c0 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
0a 000000c7`811ff8f0 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
PROCESS ffff8706f6f8c080
    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278
    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.
    Image: lsass.exe

'@
        $script:r30ExitTailSmss = @'
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`0969f858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`0969f860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`0969f960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`0969f9e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000e0`0b75f6f8 00007ff7`4c601b7c     ntdll!NtTerminateProcess+0x14
05 000000e0`0b75f700 00007ff7`4c601896     smss!NtProcessStartupW_AfterSecurityCookieInitialized+0x2dc
06 000000e0`0b75f780 00007ffb`c8eedfc5     smss!NtProcessStartupW+0x16
07 000000e0`0b75f7b0 00000000`00000000     ntdll!RtlUserThreadStart+0x35
THREAD ffff8706f6d49080  Cid 0224.0228  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6d9f080       Image:         smss.exe
PROCESS ffff8706f6d9f080
    SessionId: 0  Cid: 0224    Peb: e00b802000  ParentCid: 01a8
    DirBase: 1167f8000  ObjectTable: ffffa70729e18340  HandleCount:  38.
    Image: smss.exe

'@
        # Round 29 freeze shape, re-modeled for the round 30
        # command: the NtTerminateProcess hit is a kernel-thread
        # caller (Teb 0 -- the only realistic residual failure
        # for `poi(poi(@$thread+0xf0)+0x68)`), so the read fails
        # with `Memory access error` inside `.catch` and the
        # session MUST continue: the lsass exit and the shutdown
        # hit follow in the same log. Only two Evaluate lines
        # exist, so the round 29 parser (>= 3) would drop the
        # block entirely and report no hit at all.
        $script:r30KdLogNtTerminateBadRead = @'
*** NTTERMINATE HIT ***
THREAD ffffa689b546e540  Cid 0004.00a0  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 2
Not impersonating
Owning Process            ffffa689b54f3080       Image:         System
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Memory access error

'@ + $script:r30ExitTailLsass + $script:r30ShutdownTail
        # Only a non-lsass block carries a value: the parser
        # records it on the block (evidence) but must NOT take
        # it as the result -- a stale smss value is not lsass's
        # failure status.
        $script:r30KdLogSmssOnlyValue = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6d49080  Cid 0224.0228  Teb: 0000008cf07ac000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6d9f080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 3221226021 = 00000000`c0000225

'@ + $script:r30ExitTailSmss + $script:r30ShutdownTail
        # lsass hit, but the exit code is 0, not 0xC0000001:
        # not the self-kill, so the value must not be taken.
        $script:r30KdLogLsassWrongExit = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 3221226021 = 00000000`c0000225

'@ + $script:r30ExitTailLsass + $script:r30ShutdownTail
        # Positive guard: lsass, exit 0xC0000001, value present
        # -- the only shape the parser may take.
        $script:r30KdLogLsassValue = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225

'@ + $script:r30ExitTailLsass + $script:r30ShutdownTail
    }

    AfterAll {
        foreach ($p in $script:r30MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r30Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes the init script with the .catch-guarded last-error reads (round 30; round 31 removes the panic breakpoint and the exit read)' {
        Write-CleanKdInitScript -InitScriptPath $script:r30KdInit
        $lines = Get-Content -LiteralPath $script:r30KdInit
        $lines.Count | Should -Be 11
        $lines[0] | Should -Be '.echo *** KD-INIT START ***'
        # Round 31: the exit command's LASTERROR read is deleted
        # (five rounds of `Memory access error`, zero产出 -- the
        # exiting thread's Teb is already 0, and the value it
        # would have read is the same overwritten TEB value the
        # round 30 mechanism note disqualified). The exit
        # breakpoint itself stays.
        $lines[4] | Should -Be 'bu nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; g"'
        # Round 31: the wininit panic breakpoint, the `sxe
        # ld:wininit` trap and the bare `ld wininit` are all
        # deleted (nine rounds deferred, zero产出), so the
        # NtTerminateProcess breakpoint moves up to index 5 and
        # gains the LSA error-history reads.
        $lines[5] | Should -Be 'bu nt!NtTerminateProcess ".echo *** NTTERMINATE HIT ***; !thread; ? @rcx; ? @rdx; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; .reload /user; .echo *** LSAERR ***; .catch { ? dwo(lsasrv+0x177c48) }; .catch { ? poi(lsasrv+0x177c40) }; .echo *** LSAERR 0 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x0) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x8) }; .echo *** LSAERR 1 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x10) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x18) }; .echo *** LSAERR 2 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x20) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x28) }; .echo *** LSAERR 3 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x30) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x38) }; .echo *** LSAERR 4 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x40) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x48) }; .echo *** LSAERR LAST ***; .catch { ? poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10)) }; .catch { du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8)) }; .echo *** MININT-NS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT}; .echo *** MININT-POSNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\CrashControl}; .echo *** MININT-SELECTNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\Select}; .echo *** MININT-HIVELIST ***; .catch { !reg hivelist }; g"'
        $lines[7] | Should -Be 'bl'
        $lines[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $lines[9] | Should -Be 'g'
        $lines[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
        ($lines -join "`n") | Should -Not -Match '\.trap'
        # No `.if` anywhere: a breakpoint command that fails to
        # parse would swallow `g` and freeze the guest at the
        # breakpoint. `.catch` is the documented remedy for
        # exactly that failure (Learn, `.catch`: an error inside
        # the block is displayed and execution resumes with the
        # first command after the closing brace), so it is used
        # deliberately here -- `.if` stays banned.
        ($lines -join "`n") | Should -Not -Match '\.if'
        ($lines -join "`n") | Should -Match '\.catch \{ \? poi\(poi\(@\$thread\+0xf0\)\+0x68\) \}'
    }

    It 'records the NTTERMINATE block when the read fails but the session continues (round 30)' {
        # The round 29 parser required 3 Evaluate lines, so a
        # block whose read failed (2 lines) was dropped entirely
        # and NtTerminateHit stayed false even though the
        # breakpoint HAD fired. The block must be recorded with
        # a null value, and the later exit + shutdown evidence
        # must still parse: the `.catch` wrapper means a failed
        # read no longer freezes the guest.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r30KdLogNtTerminateBadRead -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'System'
        $parsed.NtTerminateBlocks[0].Handle | Should -Be -1
        $parsed.NtTerminateBlocks[0].ExitCode | Should -Be 0
        $parsed.NtTerminateBlocks[0].ExitCode32 | Should -Be 0
        $parsed.NtTerminateBlocks[0].LastErrorValue | Should -BeNullOrEmpty
        $parsed.LastErrorValue | Should -BeNullOrEmpty
        $parsed.LastErrorSource | Should -BeNullOrEmpty
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'lsass.exe'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
    }

    It 'does not take a non-lsass block value (round 30)' {
        # Round 29 proved the breakpoint fires for EVERY
        # NtTerminateProcess call (first hit: smss exit 0). A
        # value read off a non-lsass process is recorded on the
        # block as evidence but must never become the result:
        # only lsass's failure status answers this round.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r30KdLogSmssOnlyValue -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'smss.exe'
        $parsed.NtTerminateBlocks[0].ExitCode | Should -Be 0
        $parsed.NtTerminateBlocks[0].LastErrorValue | Should -Be 3221226021
        $parsed.LastErrorValue | Should -BeNullOrEmpty
        $parsed.LastErrorSource | Should -BeNullOrEmpty
        $parsed.DeadProcess | Should -Be 'smss.exe'
    }

    It 'does not take an lsass block with the wrong exit code (round 30)' {
        # lsass, but exit code 0 -- not the 0xC0000001
        # self-kill. The value is recorded on the block; the
        # result stays empty.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r30KdLogLsassWrongExit -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'lsass.exe'
        $parsed.NtTerminateBlocks[0].ExitCode | Should -Be 0
        $parsed.NtTerminateBlocks[0].ExitCode32 | Should -Be 0
        $parsed.NtTerminateBlocks[0].LastErrorValue | Should -Be 3221226021
        $parsed.LastErrorValue | Should -BeNullOrEmpty
        $parsed.LastErrorSource | Should -BeNullOrEmpty
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'still takes the lsass 0xC0000001 value (round 30 guard)' {
        # Positive guard: lsass + exit 0xC0000001 + value present
        # is the only shape the parser may take. (The round 29
        # fixture proves the same shape; this guard keeps the
        # round 30 filter honest in both directions.)
        $parsed = ConvertFrom-CleanKdLog -Content $script:r30KdLogLsassValue -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'lsass.exe'
        $parsed.NtTerminateBlocks[0].Handle | Should -Be -1
        $parsed.NtTerminateBlocks[0].ExitCode | Should -Be 3221225473
        $parsed.NtTerminateBlocks[0].ExitCode32 | Should -Be 3221225473
        $parsed.NtTerminateBlocks[0].LastErrorValue | Should -Be 3221226021
        $parsed.LastErrorValue | Should -Be 3221226021
        $parsed.LastErrorSource | Should -Be 'ntterminate'
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'mock ntterminatebadread then exit then shutdown wires through (round 30)' {
        # The mock emits the failed-read NTTERMINATE block
        # (kernel-thread caller, Teb 0, `Memory access error`
        # inside `.catch`), then the exit sequence, then the
        # shutdown hit. The session continues past the failed
        # read -- that is the whole point of this round: no more
        # frozen guest. (Round 31: the exit sequence no longer
        # carries a LASTERROR read.)
        $log = Join-Path $script:r30Work 'micpe-kd-ntterminatebadread.log'
        Write-CleanKdInitScript -InitScriptPath $script:r30KdInit | Out-Null
        $proc = Start-R30MockKd -KdLogPath $log -InitPath $script:r30KdInit -ExtraArgs @('-bonc', '-ntterminatebadread', '-processexit')
        $state = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $script:r30KdInit -State @{} -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
        $state['Done'] | Should -BeTrue
        $state['InitScriptRan'] | Should -BeTrue
        $state['BuIssued'] | Should -BeTrue
        $content = Get-Content -LiteralPath $log -Raw
        $content | Should -Match 'NTTERMINATE HIT'
        $content | Should -Match 'PROCESS EXIT'
        $content | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $parsed = ConvertFrom-CleanKdLog -Content $content -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'System'
        $parsed.NtTerminateBlocks[0].Handle | Should -Be -1
        $parsed.NtTerminateBlocks[0].ExitCode | Should -Be 0
        $parsed.NtTerminateBlocks[0].LastErrorValue | Should -BeNullOrEmpty
        $parsed.LastErrorValue | Should -BeNullOrEmpty
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'csrss.exe'
        $parsed.DeadProcessKiller | Should -Be 'csrss.exe'
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }
}

Describe 'Round 42 seed (rerun 31) KD LSA error-history read' {
    BeforeAll {
        # Same dot-source pattern as the round 30 block.
        $script:r31Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r31-$(Get-Random)"
        $script:r31Share = Join-Path $script:r31Dir 'share'
        New-Item -ItemType Directory -Path $script:r31Share -Force | Out-Null
        $script:r31Iso = Join-Path $script:r31Dir 'test.iso'
        New-Item -ItemType File -Path $script:r31Iso -Force | Out-Null
        $script:r31Work = Join-Path $script:r31Dir 'work'
        New-Item -ItemType Directory -Path $script:r31Work -Force | Out-Null
        $script:r31Code = Join-Path $script:r31Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r31Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r31Iso -OvmfPath $script:r31Code -WorkDir $script:r31Work
        $script:r31Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r31KdInit = Join-Path $script:r31Work 'kd-init.txt'
        $script:r31MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r31Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R31MockKd {
            # Same launcher as the round 30 block.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r31Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r31MockProcs.Add($proc)
            return $proc
        }

        function Stop-R31MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }

        # Shared tails (round 30 shapes, minus the PspExitProcess
        # LASTERROR read the round 31 command no longer performs):
        # a PROCESS EXIT block for lsass (second `k` after
        # `.reload /user` resolves lsass!wmain+0x30b2, so the
        # killer is lsass), then the shutdown hit naming
        # wininit.exe as the caller.
        $script:r31ShutdownTail = @'
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`096779d8 fffff804`3623dce5     nt!NtShutdownSystem
01 ffffd800`096779e0 00007ffb`c8f32654     nt!KiSystemServiceCopyEnd+0x25
02 000000bc`6e17f1c8 00007ff6`09d43905     ntdll!NtShutdownSystem+0x14
03 000000bc`6e17f1d0 00007ff6`09d3e7fe     wininit!InitiatePanicSystemShutdown+0x245
04 000000bc`6e17f290 00007ffb`c82a26bd     wininit!SystemProcessDeathWorker+0x32e
05 000000bc`6e17f960 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
06 000000bc`6e17f990 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 000000bc6dd7f000 Win32Thread: 0000000000000000 RUNNING on processor 2
Not impersonating
Owning Process            ffff8706f6ed3080       Image:         wininit.exe
'@
        $script:r31ExitTailLsass = @'
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`09832858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`09832860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`09832960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`098329e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000c7`811ff7f8 00007ffb`c8ee1378     ntdll!NtTerminateProcess+0x14
05 000000c7`811ff800 00007ffb`c82a82bb     ntdll!RtlExitUserProcess+0xb8
06 000000c7`811ff830 00007ff6`1ff15182     KERNEL32!ExitProcessImplementation+0xb
07 000000c7`811ff860 00007ff6`1ff14924     lsass!wmain+0x30b2
08 000000c7`811ff890 00007ffb`c82a26bd     lsass!_wmainCRTStartup+0x74
09 000000c7`811ff8c0 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
0a 000000c7`811ff8f0 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
PROCESS ffff8706f6f8c080
    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278
    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.
    Image: lsass.exe

'@
        # The acceptance case: lsass hits NtTerminateProcess with
        # exit 0xC0000001, and the new LSAERR reads find one entry
        # in the lsasrv error history -- status 0xC0000225 with
        # the message 'LoadParameters failed'. Both the status
        # (0xC0000225 = STATUS_NOT_FOUND) and the message are
        # SYNTHETIC example values chosen for the parser test --
        # they are NOT a measured lsass failure, and must never
        # be quoted as one. The array pointer (0x231c3282f50) is
        # likewise synthetic; its decimal (2412750843728) must
        # match its hex, or the test proves nothing.
        $script:r31KdLogLsaErr = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Evaluate expression: 1 = 00000000`00000001
Evaluate expression: 2412750843728 = 00000231`c3282f50
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f58  "LoadParameters failed"

'@ + $script:r31ExitTailLsass + $script:r31ShutdownTail
        # Count 0: the history is empty, so the status and message
        # reads ran anyway (the command has no branch) and
        # returned garbage -- status 0xDEADBEEF and a quoted
        # garbage string, both synthetic. The parser must ignore
        # them both: a count of 0 means the failure is NOT in
        # LsapInitLsa, and a garbage status must never become
        # the verdict.
        $script:r31KdLogLsaErrZero = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 2412750843728 = 00000231`c3282f50
Evaluate expression: 3735928559 = 00000000`deadbeef
00000000`deadbeef  "GARBAGE-NOT-AN-ERROR"

'@ + $script:r31ExitTailLsass + $script:r31ShutdownTail
        # All four reads fail (lsasrv.dll is not loaded in this
        # process, so the `lsasrv+...` expressions do not resolve
        # and each `.catch` prints an error line): no Evaluate
        # line exists, so nothing is recorded -- never guessed.
        $script:r31KdLogLsaErrFailed = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Couldn't resolve error at 'dwo(lsasrv+0x177c48)'
Couldn't resolve error at 'poi(lsasrv+0x177c40)'
Couldn't resolve error at 'poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10))'
Couldn't resolve error at 'du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8))'

'@ + $script:r31ExitTailLsass + $script:r31ShutdownTail
        # Partial read: count and array and status all came back,
        # but the `du` failed (the message pointer was unreadable)
        # -- the status is still evidence, the message stays
        # empty, and the block still counts as recorded.
        $script:r31KdLogLsaErrPartial = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Evaluate expression: 1 = 00000000`00000001
Evaluate expression: 2412750843728 = 00000231`c3282f50
Evaluate expression: 3221226021 = 00000000`c0000225
Memory access error

'@ + $script:r31ExitTailLsass + $script:r31ShutdownTail
        # Two hits: smss first (its LSAERR reads fail -- lsasrv
        # is not loaded in smss, so no Evaluate line), then lsass
        # with a recorded history. The last RECORDED block wins;
        # the failed block must not clear it.
        $script:r31KdLogLsaErrMulti = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6d49080  Cid 0224.0228  Teb: 0000008cf07ac000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6d9f080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 0 = 00000000`00000000
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Couldn't resolve error at 'dwo(lsasrv+0x177c48)'
Couldn't resolve error at 'poi(lsasrv+0x177c40)'
Couldn't resolve error at 'poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10))'
Couldn't resolve error at 'du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8))'

*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Evaluate expression: 1 = 00000000`00000001
Evaluate expression: 2412750843728 = 00000231`c3282f50
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f58  "LoadParameters failed"

'@ + $script:r31ExitTailLsass + $script:r31ShutdownTail
    }

    AfterAll {
        foreach ($p in $script:r31MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r31Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes the init script with the LSA error-history reads (round 31)' {
        Write-CleanKdInitScript -InitScriptPath $script:r31KdInit
        $lines = Get-Content -LiteralPath $script:r31KdInit
        $lines.Count | Should -Be 11
        $lines[0] | Should -Be '.echo *** KD-INIT START ***'
        # Round 31: the PspExitProcess command drops its LASTERROR
        # read -- five rounds, five `Memory access error`s (the
        # exiting thread's Teb is already 0), zero产出. The
        # breakpoint itself stays: the exit stack is the dead
        # process evidence.
        $lines[4] | Should -Be 'bu nt!PspExitProcess ".echo *** PROCESS EXIT ***; k; .reload /user; k; !thread; !process @rdx 0; g"'
        # Round 31: the NtTerminateProcess breakpoint is now
        # breakpoint 4 (the wininit `bu` is deleted, so the old
        # "4 号断点" is gone with it). After the LastError read it
        # reloads user symbols and reads the lsasrv error history
        # (LsapSetErrorInfo, r31-diag/mechanism-note.md §6): the
        # count, the array pointer, the last entry's status, and
        # its message. Each read is `.catch`-guarded, so a failed
        # read prints an error line and never swallows `g`.
        # The offset arithmetic is fully parenthesised: the MASM
        # expression evaluator has NO operator precedence (it
        # evaluates strictly left to right), so
        # `A + (B - 1) * 0x10` would compute `(A + B - 1) * 0x10`
        # -- a garbage address. `A + ((B - 1) * 0x10)` is the
        # array + (count-1)*16 actually intended.
        $lines[5] | Should -Be 'bu nt!NtTerminateProcess ".echo *** NTTERMINATE HIT ***; !thread; ? @rcx; ? @rdx; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; .reload /user; .echo *** LSAERR ***; .catch { ? dwo(lsasrv+0x177c48) }; .catch { ? poi(lsasrv+0x177c40) }; .echo *** LSAERR 0 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x0) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x8) }; .echo *** LSAERR 1 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x10) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x18) }; .echo *** LSAERR 2 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x20) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x28) }; .echo *** LSAERR 3 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x30) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x38) }; .echo *** LSAERR 4 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x40) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x48) }; .echo *** LSAERR LAST ***; .catch { ? poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10)) }; .catch { du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8)) }; .echo *** MININT-NS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT}; .echo *** MININT-POSNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\CrashControl}; .echo *** MININT-SELECTNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\Select}; .echo *** MININT-HIVELIST ***; .catch { !reg hivelist }; g"'
        $lines[7] | Should -Be 'bl'
        $lines[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $lines[9] | Should -Be 'g'
        $lines[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
        # Round 31: the wininit panic breakpoint, the `sxe
        # ld:wininit` trap and the bare `ld wininit` are all
        # deleted -- nine rounds deferred, zero产出, and the
        # user-mode load event never reaches a kernel debugger
        # (r31-diag/mechanism-note.md §7). Nothing in the script
        # may name wininit anymore.
        ($lines -join "`n") | Should -Not -Match 'wininit'
        ($lines -join "`n") | Should -Not -Match 'sxe'
        ($lines -join "`n") | Should -Not -Match 'PANICSYSTEMSHUTDOWN'
        ($lines -join "`n") | Should -Not -Match 'LASTERROR'
        ($lines -join "`n") | Should -Not -Match '\.trap'
        ($lines -join "`n") | Should -Not -Match '\.if'
        ($lines -join "`n") | Should -Match '\.catch \{ \? dwo\(lsasrv\+0x177c48\) \}'
        ($lines -join "`n") | Should -Match '\.catch \{ \? poi\(lsasrv\+0x177c40\) \}'
    }

    It 'reads the LSA error history from the NtTerminateProcess hit (round 31)' {
        # The acceptance case: the LSAERR block names the failing
        # sub-call inside LsapInitLsa (status + message recorded
        # at failure time by LsapSetErrorInfo -- not an exit-path
        # overwrite, r31-diag/mechanism-note.md §6.1), while the
        # NTTERMINATE block still yields its 3 Evaluate lines
        # and the LastErrorValue result is unchanged.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r31KdLogLsaErr -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 1
        $parsed.LsaErrorArray | Should -Be 2412750843728
        $parsed.LsaErrorStatus | Should -Be 3221226021
        $parsed.LsaErrorMessage | Should -Be 'LoadParameters failed'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'lsass.exe'
        $parsed.NtTerminateBlocks[0].Handle | Should -Be -1
        $parsed.NtTerminateBlocks[0].ExitCode | Should -Be 3221225473
        $parsed.NtTerminateBlocks[0].LastErrorValue | Should -Be 3221226021
        $parsed.LastErrorValue | Should -Be 3221226021
        $parsed.LastErrorSource | Should -Be 'ntterminate'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'lsass.exe'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'ignores the garbage status and message when the history count is 0 (round 31)' {
        # Count 0 means the history is empty -- the failure is
        # NOT in LsapInitLsa. The status/message reads still ran
        # (the command has no branch) and returned garbage; both
        # must be ignored, or a garbage status would become the
        # verdict. The count itself IS recorded, so the check
        # record can tell "empty" from "unreadable".
        $parsed = ConvertFrom-CleanKdLog -Content $script:r31KdLogLsaErrZero -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 0
        $parsed.LsaErrorArray | Should -Be 2412750843728
        $parsed.LsaErrorStatus | Should -BeNullOrEmpty
        $parsed.LsaErrorMessage | Should -BeNullOrEmpty
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'leaves the LSA fields empty when the history reads fail (round 31)' {
        # No Evaluate line in the LSAERR block (every read errored
        # inside `.catch`): nothing is recorded, never guessed.
        # The NTTERMINATE block itself still parses -- a failed
        # LSAERR read must not drop the hit.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r31KdLogLsaErrFailed -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeFalse
        $parsed.LsaErrorCount | Should -BeNullOrEmpty
        $parsed.LsaErrorArray | Should -BeNullOrEmpty
        $parsed.LsaErrorStatus | Should -BeNullOrEmpty
        $parsed.LsaErrorMessage | Should -BeNullOrEmpty
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.LastErrorValue | Should -Be 3221226021
        $parsed.LastErrorSource | Should -Be 'ntterminate'
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'keeps the status when the message read fails (round 31)' {
        # A partial LSAERR block: count, array and status all
        # read, but the `du` errored -- the status is still
        # evidence, the message stays empty, and the block still
        # counts as recorded.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r31KdLogLsaErrPartial -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 1
        $parsed.LsaErrorArray | Should -Be 2412750843728
        $parsed.LsaErrorStatus | Should -Be 3221226021
        $parsed.LsaErrorMessage | Should -BeNullOrEmpty
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'takes the last recorded LSA history when several hits precede the exit (round 31)' {
        # smss hits first with failed LSAERR reads (no Evaluate
        # line -- lsasrv is not loaded there), then lsass with a
        # recorded history. The failed block must not clear the
        # recorded one, and the last recorded block wins.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r31KdLogLsaErrMulti -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 2
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'smss.exe'
        $parsed.NtTerminateBlocks[1].Process | Should -Be 'lsass.exe'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 1
        $parsed.LsaErrorArray | Should -Be 2412750843728
        $parsed.LsaErrorStatus | Should -Be 3221226021
        $parsed.LsaErrorMessage | Should -Be 'LoadParameters failed'
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'no longer reports the panic or load fields (round 31)' {
        # The panic breakpoint and the wininit load trap are
        # deleted, so their parser fields are deleted with them:
        # a log carrying the OLD markers must not resurrect them.
        # The shutdown itself is still captured, and the resolved
        # panic caller (from the shutdown block's second `k`,
        # which stays) still is.
        $log = @'
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
*** WININIT LOADED ***
     4 e Disable Clear 00007ff6`db1c36c0     0001 (0001)  0:****  wininit!InitiatePanicSystemShutdown
*** PANICSYSTEMSHUTDOWN HIT ***
wininit!InitiatePanicSystemShutdown+0x245

'@ + $script:r31ShutdownTail
        $parsed = ConvertFrom-CleanKdLog -Content $log -Transport 'kdnet'
        $parsed.PSObject.Properties.Name | Should -Not -Contain 'PanicShutdownHit'
        $parsed.PSObject.Properties.Name | Should -Not -Contain 'PanicShutdownCaller'
        $parsed.PSObject.Properties.Name | Should -Not -Contain 'PanicShutdownStrings'
        $parsed.PSObject.Properties.Name | Should -Not -Contain 'WininitLoaded'
        $parsed.PSObject.Properties.Name | Should -Not -Contain 'WininitBreakpointBound'
        $parsed.PSObject.Properties.Name | Should -Contain 'LsaErrorRecorded'
        $parsed.LsaErrorRecorded | Should -BeFalse
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'mock lsaerr then exit then shutdown wires through (round 31)' {
        # The mock emits the NTTERMINATE block with the LSAERR
        # block after it (count 1, synthetic status + message),
        # then the exit sequence, then the shutdown hit. The
        # session continues past the reads -- that is the whole
        # point of the `.catch` guards. (The mock's NTTERMINATE
        # block is csrss.exe, as in round 29/30; the LSAERR block
        # after it is lsass-shaped synthetic parser coverage.)
        $log = Join-Path $script:r31Work 'micpe-kd-lsaerr.log'
        Write-CleanKdInitScript -InitScriptPath $script:r31KdInit | Out-Null
        $proc = Start-R31MockKd -KdLogPath $log -InitPath $script:r31KdInit -ExtraArgs @('-bonc', '-ntterminate', '-lsaerr', '-processexit')
        $state = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $script:r31KdInit -State @{} -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
        $state['Done'] | Should -BeTrue
        $state['InitScriptRan'] | Should -BeTrue
        $state['BuIssued'] | Should -BeTrue
        $content = Get-Content -LiteralPath $log -Raw
        $content | Should -Match 'NTTERMINATE HIT'
        $content | Should -Match 'LSAERR'
        $content | Should -Match 'LoadParameters failed'
        $content | Should -Match 'PROCESS EXIT'
        $content | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $parsed = ConvertFrom-CleanKdLog -Content $content -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'csrss.exe'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 1
        $parsed.LsaErrorArray | Should -Be 2412750843728
        $parsed.LsaErrorStatus | Should -Be 3221226021
        $parsed.LsaErrorMessage | Should -Be 'LoadParameters failed'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'csrss.exe'
        $parsed.DeadProcessKiller | Should -Be 'csrss.exe'
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'mock lsaerrzero then exit then shutdown wires through (round 31)' {
        # The count-0 shape end to end: the history is empty, so
        # the garbage status/message in the log must be ignored
        # and the session must still reach the shutdown hit.
        $log = Join-Path $script:r31Work 'micpe-kd-lsaerrzero.log'
        Write-CleanKdInitScript -InitScriptPath $script:r31KdInit | Out-Null
        $proc = Start-R31MockKd -KdLogPath $log -InitPath $script:r31KdInit -ExtraArgs @('-bonc', '-lsaerrzero', '-processexit')
        $state = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $script:r31KdInit -State @{} -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
        $state['Done'] | Should -BeTrue
        $state['InitScriptRan'] | Should -BeTrue
        $state['BuIssued'] | Should -BeTrue
        $content = Get-Content -LiteralPath $log -Raw
        $content | Should -Match 'NTTERMINATE HIT'
        $content | Should -Match 'LSAERR'
        $content | Should -Match 'GARBAGE-NOT-AN-ERROR'
        $content | Should -Match 'PROCESS EXIT'
        $content | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $parsed = ConvertFrom-CleanKdLog -Content $content -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 0
        $parsed.LsaErrorStatus | Should -BeNullOrEmpty
        $parsed.LsaErrorMessage | Should -BeNullOrEmpty
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'csrss.exe'
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
    }

    It 'verdict names the LSA init error when the history was recorded (round 31)' {
        # Source-level wiring (the verdict itself is thrown
        # inside Invoke-QemuVerify on the CI host): the shutdown
        # throw appends the LSA init error (status + message) when
        # the parser recorded a non-empty history, names the
        # empty history when the count was 0, and no longer
        # references the deleted panic-trigger branch (gated on
        # PanicShutdownHit) or the wininit load event branch.
        # The `panic shutdown trigger` LABEL stays -- it is the
        # ShutdownStrings fallback for old round 26 logs, not
        # the deleted branch.
        $script:r31Verify | Should -Match 'lsa init error'
        $script:r31Verify | Should -Match 'LsaErrorStatus'
        $script:r31Verify | Should -Match 'lsa init error history empty'
        $script:r31Verify | Should -Not -Match 'PanicShutdownHit'
        $script:r31Verify | Should -Not -Match 'PanicShutdownStrings'
        $script:r31Verify | Should -Not -Match 'wininit load event fired'
    }
}

Describe 'Round 42 seed (rerun 32) KD LSA error-history full read' {
    BeforeAll {
        # Same dot-source pattern as the round 31 block.
        $script:r32Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r32-$(Get-Random)"
        $script:r32Share = Join-Path $script:r32Dir 'share'
        New-Item -ItemType Directory -Path $script:r32Share -Force | Out-Null
        $script:r32Iso = Join-Path $script:r32Dir 'test.iso'
        New-Item -ItemType File -Path $script:r32Iso -Force | Out-Null
        $script:r32Work = Join-Path $script:r32Dir 'work'
        New-Item -ItemType Directory -Path $script:r32Work -Force | Out-Null
        $script:r32Code = Join-Path $script:r32Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r32Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r32Iso -OvmfPath $script:r32Code -WorkDir $script:r32Work
        $script:r32Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r32KdInit = Join-Path $script:r32Work 'kd-init.txt'
        $script:r32MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r32Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R32MockKd {
            # Same launcher as the round 31 block.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r32Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r32MockProcs.Add($proc)
            return $proc
        }

        # Shared tails (round 31 shapes): a PROCESS EXIT block for
        # lsass (second `k` after `.reload /user` resolves
        # lsass!wmain+0x30b2, so the killer is lsass), then the
        # shutdown hit naming wininit.exe as the caller.
        $script:r32ShutdownTail = @'
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`096779d8 fffff804`3623dce5     nt!NtShutdownSystem
01 ffffd800`096779e0 00007ffb`c8f32654     nt!KiSystemServiceCopyEnd+0x25
02 000000bc`6e17f1c8 00007ff6`09d43905     ntdll!NtShutdownSystem+0x14
03 000000bc`6e17f1d0 00007ff6`09d3e7fe     wininit!InitiatePanicSystemShutdown+0x245
04 000000bc`6e17f290 00007ffb`c82a26bd     wininit!SystemProcessDeathWorker+0x32e
05 000000bc`6e17f960 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
06 000000bc`6e17f990 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 000000bc6dd7f000 Win32Thread: 0000000000000000 RUNNING on processor 2
Not impersonating
Owning Process            ffff8706f6ed3080       Image:         wininit.exe
'@
        $script:r32ExitTailLsass = @'
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`09832858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`09832860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
02 ffffd800`09832960 fffff804`3623dce5     nt!NtTerminateProcess+0xf2
03 ffffd800`098329e0 00007ffb`c8f2f384     nt!KiSystemServiceCopyEnd+0x25
04 000000c7`811ff7f8 00007ffb`c8ee1378     ntdll!NtTerminateProcess+0x14
05 000000c7`811ff800 00007ffb`c82a82bb     ntdll!RtlExitUserProcess+0xb8
06 000000c7`811ff830 00007ff6`1ff15182     KERNEL32!ExitProcessImplementation+0xb
07 000000c7`811ff860 00007ff6`1ff14924     lsass!wmain+0x30b2
08 000000c7`811ff890 00007ffb`c82a26bd     lsass!_wmainCRTStartup+0x74
09 000000c7`811ff8c0 00007ffb`c8eedfb8     KERNEL32!BaseThreadInitThunk+0x1d
0a 000000c7`811ff8f0 00000000`00000000     ntdll!RtlUserThreadStart+0x28
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
PROCESS ffff8706f6f8c080
    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278
    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.
    Image: lsass.exe

'@
        # The acceptance case: lsass hits NtTerminateProcess with
        # exit 0xC0000001, and the full LSAERR reads find three
        # entries in the lsasrv error history -- [0]
        # 'LoadParameters failed', [1] 'LsapDbInitializeServer(1)
        # failed', LAST 'LsapInitLsa failed' (the wrapper record
        # 0x827b4 writes after LsapInitLsa fails --
        # r32-diag/mechanism-note.md §1). All statuses and the
        # array pointer are SYNTHETIC example values chosen for
        # the parser test -- they are NOT a measured lsass
        # failure, and must never be quoted as one. The shape
        # (count 3, last = 'LsapInitLsa failed') mirrors the real
        # round 31 log; the per-entry statuses are test data.
        $script:r32KdLogFull = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Evaluate expression: 3 = 00000000`00000003
Evaluate expression: 2412750843728 = 00000231`c3282f50
*** LSAERR 0 ***
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f58  "LoadParameters failed"
*** LSAERR 1 ***
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f68  "LsapDbInitializeServer(1) failed"
*** LSAERR 2 ***
Evaluate expression: 3221225473 = 00000000`c0000001
00000231`c3282f78  "LsapInitLsa failed"
*** LSAERR LAST ***
Evaluate expression: 3221225473 = 00000000`c0000001
00000231`c3282f78  "LsapInitLsa failed"

'@ + $script:r32ExitTailLsass + $script:r32ShutdownTail
        # Count 2: only entries 0 and 1 are real; the fixed
        # reads for 2..4 ran anyway (the command has no branch)
        # and returned garbage the parser must drop -- a garbage
        # status must never become the verdict. LAST is entry 1
        # here (count-1), so it carries entry 1's values.
        $script:r32KdLogCount2 = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Evaluate expression: 2 = 00000000`00000002
Evaluate expression: 2412750843728 = 00000231`c3282f50
*** LSAERR 0 ***
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f58  "LoadParameters failed"
*** LSAERR 1 ***
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f68  "LsapDbInitializeServer(1) failed"
*** LSAERR 2 ***
Evaluate expression: 3735928559 = 00000000`deadbeef
00000000`deadbeef  "GARBAGE-ENTRY-2"
*** LSAERR 3 ***
Evaluate expression: 3735928559 = 00000000`deadbeef
00000000`deadbeef  "GARBAGE-ENTRY-3"
*** LSAERR 4 ***
Evaluate expression: 3735928559 = 00000000`deadbeef
00000000`deadbeef  "GARBAGE-ENTRY-4"
*** LSAERR LAST ***
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f68  "LsapDbInitializeServer(1) failed"

'@ + $script:r32ExitTailLsass + $script:r32ShutdownTail
        # Count 0: the history is empty -- every entry read ran
        # anyway and returned garbage, all of which must be
        # ignored. The count itself IS recorded, so the check
        # record can tell "empty" from "unreadable".
        $script:r32KdLogZeroFull = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 2412750843728 = 00000231`c3282f50
*** LSAERR 0 ***
Evaluate expression: 3735928559 = 00000000`deadbeef
00000000`deadbeef  "GARBAGE-ENTRY-0"
*** LSAERR 1 ***
Evaluate expression: 3735928559 = 00000000`deadbeef
00000000`deadbeef  "GARBAGE-ENTRY-1"
*** LSAERR 2 ***
Evaluate expression: 3735928559 = 00000000`deadbeef
00000000`deadbeef  "GARBAGE-ENTRY-2"
*** LSAERR 3 ***
Evaluate expression: 3735928559 = 00000000`deadbeef
00000000`deadbeef  "GARBAGE-ENTRY-3"
*** LSAERR 4 ***
Evaluate expression: 3735928559 = 00000000`deadbeef
00000000`deadbeef  "GARBAGE-ENTRY-4"
*** LSAERR LAST ***
Evaluate expression: 3735928559 = 00000000`deadbeef
00000000`deadbeef  "GARBAGE-NOT-AN-ERROR"

'@ + $script:r32ExitTailLsass + $script:r32ShutdownTail
        # No shutdown hit at all (round 31's truncation shape):
        # lsass exited, the LSA history was read, but the KD log
        # ends before wininit's NtShutdownSystem call. The dead
        # process and the LSA error are still evidence -- the
        # verdict must not drop them for want of a shutdown hit.
        $script:r32KdLogNoShutdown = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Evaluate expression: 3 = 00000000`00000003
Evaluate expression: 2412750843728 = 00000231`c3282f50
*** LSAERR 0 ***
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f58  "LoadParameters failed"
*** LSAERR 1 ***
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f68  "LsapDbInitializeServer(1) failed"
*** LSAERR 2 ***
Evaluate expression: 3221225473 = 00000000`c0000001
00000231`c3282f78  "LsapInitLsa failed"
*** LSAERR LAST ***
Evaluate expression: 3221225473 = 00000000`c0000001
00000231`c3282f78  "LsapInitLsa failed"

'@ + $script:r32ExitTailLsass
        # All LSAERR reads fail (lsasrv.dll is not loaded in this
        # process): no Evaluate line exists anywhere, so nothing
        # is recorded -- never guessed.
        $script:r32KdLogFailedFull = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Couldn't resolve error at 'dwo(lsasrv+0x177c48)'
Couldn't resolve error at 'poi(lsasrv+0x177c40)'
*** LSAERR 0 ***
Couldn't resolve error at 'poi(poi(lsasrv+0x177c40) + 0x0)'
Couldn't resolve error at 'du poi(poi(lsasrv+0x177c40) + 0x8)'
*** LSAERR 1 ***
Couldn't resolve error at 'poi(poi(lsasrv+0x177c40) + 0x10)'
Couldn't resolve error at 'du poi(poi(lsasrv+0x177c40) + 0x18)'
*** LSAERR 2 ***
Couldn't resolve error at 'poi(poi(lsasrv+0x177c40) + 0x20)'
Couldn't resolve error at 'du poi(poi(lsasrv+0x177c40) + 0x28)'
*** LSAERR 3 ***
Couldn't resolve error at 'poi(poi(lsasrv+0x177c40) + 0x30)'
Couldn't resolve error at 'du poi(poi(lsasrv+0x177c40) + 0x38)'
*** LSAERR 4 ***
Couldn't resolve error at 'poi(poi(lsasrv+0x177c40) + 0x40)'
Couldn't resolve error at 'du poi(poi(lsasrv+0x177c40) + 0x48)'
*** LSAERR LAST ***
Couldn't resolve error at 'poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10))'
Couldn't resolve error at 'du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8))'

'@ + $script:r32ExitTailLsass + $script:r32ShutdownTail
        # Partial read: entry 0's status came back but its `du`
        # failed (message pointer unreadable) -- the status is
        # still evidence, the message stays empty.
        $script:r32KdLogPartialFull = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Evaluate expression: 3 = 00000000`00000003
Evaluate expression: 2412750843728 = 00000231`c3282f50
*** LSAERR 0 ***
Evaluate expression: 3221226021 = 00000000`c0000225
Memory access error
*** LSAERR 1 ***
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f68  "LsapDbInitializeServer(1) failed"
*** LSAERR 2 ***
Evaluate expression: 3221225473 = 00000000`c0000001
00000231`c3282f78  "LsapInitLsa failed"
*** LSAERR LAST ***
Evaluate expression: 3221225473 = 00000000`c0000001
00000231`c3282f78  "LsapInitLsa failed"

'@ + $script:r32ExitTailLsass + $script:r32ShutdownTail
        # LAST block failed: the last entry's reads errored
        # inside `.catch`, but the fixed block for index count-1
        # read the same slot -- it must promote to the last
        # entry instead of leaving the status empty.
        $script:r32KdLogLastFailed = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Evaluate expression: 3 = 00000000`00000003
Evaluate expression: 2412750843728 = 00000231`c3282f50
*** LSAERR 0 ***
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f58  "LoadParameters failed"
*** LSAERR 1 ***
Evaluate expression: 3221226021 = 00000000`c0000225
00000231`c3282f68  "LsapDbInitializeServer(1) failed"
*** LSAERR 2 ***
Evaluate expression: 3221225473 = 00000000`c0000001
00000231`c3282f78  "LsapInitLsa failed"
*** LSAERR 3 ***
Evaluate expression: 0 = 00000000`00000000
Memory access error
*** LSAERR 4 ***
Evaluate expression: 0 = 00000000`00000000
Memory access error
*** LSAERR LAST ***
Couldn't resolve error at 'poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10))'
Couldn't resolve error at 'du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8))'

'@ + $script:r32ExitTailLsass + $script:r32ShutdownTail

        # Round 33: a `du` message longer than 32 characters is
        # printed on two lines (WinDbg wraps at 32 UTF-16 chars,
        # 0x40 bytes apart) -- this is the VERBATIM shape of the
        # r32 live log: entry 0's status is the measured
        # 0xC0070002 (3221684226) and its message is split as
        # "LsapCheckIfMachineIsSecureByDefa" + "ult failed".
        # Entry 1 is exactly 32 chars, so `du` prints it plus an
        # empty continuation line (""), which must not corrupt
        # the message. The parser must join the continuation
        # lines into one message.
        $script:r33KdLogDuSplit = @'
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Not impersonating
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 3221226021 = 00000000`c0000225
kd> .reload /user
Loading User Symbols
*** LSAERR ***
Evaluate expression: 3 = 00000000`00000003
Evaluate expression: 2412750843728 = 00000231`c3282f50
*** LSAERR 0 ***
Evaluate expression: 3221684226 = 00000000`c0070002
00000265`96211d30  "LsapCheckIfMachineIsSecureByDefa"
00000265`96211d70  "ult failed"
*** LSAERR 1 ***
Evaluate expression: 3221225473 = 00000000`c0000001
00000231`c3282f68  "LsapDbInitializeServer(1) failed"
00000231`c3282fa8  ""
*** LSAERR 2 ***
Evaluate expression: 3221225473 = 00000000`c0000001
00000231`c3282f78  "LsapInitLsa failed"
*** LSAERR LAST ***
Evaluate expression: 3221225473 = 00000000`c0000001
00000231`c3282f78  "LsapInitLsa failed"

'@ + $script:r32ExitTailLsass + $script:r32ShutdownTail
    }

    AfterAll {
        foreach ($p in $script:r32MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r32Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes the init script with the full LSA error-history read (round 32)' {
        Write-CleanKdInitScript -InitScriptPath $script:r32KdInit
        $lines = Get-Content -LiteralPath $script:r32KdInit
        $lines.Count | Should -Be 11
        $lines[0] | Should -Be '.echo *** KD-INIT START ***'
        # Round 32: the NtTerminateProcess breakpoint reads the
        # WHOLE lsasrv error history, not just the last entry
        # (r31 read only the last one and got the wrapper
        # 'LsapInitLsa failed' with no sub-call named --
        # r32-diag/mechanism-note.md §1). The debugger command
        # language has no loop, so the five fixed entries
        # (indices 0..4) are spelled out with literal hex offsets
        # (the index is a constant, so no MASM precedence question
        # arises); the last entry keeps the parenthesised count
        # arithmetic from round 31. Each read is `.catch`-guarded,
        # so a failed read prints an error line and never swallows
        # `g`. Five fixed + last covers count <= 6 fully; a longer
        # history loses its middle entries (documented limit).
        $lines[5] | Should -Be 'bu nt!NtTerminateProcess ".echo *** NTTERMINATE HIT ***; !thread; ? @rcx; ? @rdx; .catch { ? poi(poi(@$thread+0xf0)+0x68) }; .reload /user; .echo *** LSAERR ***; .catch { ? dwo(lsasrv+0x177c48) }; .catch { ? poi(lsasrv+0x177c40) }; .echo *** LSAERR 0 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x0) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x8) }; .echo *** LSAERR 1 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x10) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x18) }; .echo *** LSAERR 2 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x20) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x28) }; .echo *** LSAERR 3 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x30) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x38) }; .echo *** LSAERR 4 ***; .catch { ? poi(poi(lsasrv+0x177c40) + 0x40) }; .catch { du poi(poi(lsasrv+0x177c40) + 0x48) }; .echo *** LSAERR LAST ***; .catch { ? poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10)) }; .catch { du poi(poi(lsasrv+0x177c40) + ((dwo(lsasrv+0x177c48) - 1) * 0x10 + 8)) }; .echo *** MININT-NS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\MiniNT}; .echo *** MININT-POSNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\ControlSet001\\Control\\CrashControl}; .echo *** MININT-SELECTNS ***; .catch { !reg querykey \\REGISTRY\\MACHINE\\SYSTEM\\Select}; .echo *** MININT-HIVELIST ***; .catch { !reg hivelist }; g"'
        $lines[7] | Should -Be 'bl'
        $lines[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $lines[9] | Should -Be 'g'
        $lines[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
        # Every read is `.catch`-guarded: 1 LastError + count +
        # array + 5 entries x 2 + last x 2 = 15 `.catch`es, plus
        # 6 for the round 40 `!reg` probes (MININT-NS +
        # MININT-POSNS + MININT-SELECTNS +
        # MININT-HIVELIST) = 19.
        ([regex]::Matches($lines[5], '\.catch').Count) | Should -Be 19
        ($lines -join "`n") | Should -Match '\.catch \{ \? dwo\(lsasrv\+0x177c48\) \}'
        ($lines -join "`n") | Should -Match '\.catch \{ \? poi\(lsasrv\+0x177c40\) \}'
        ($lines -join "`n") | Should -Match 'LSAERR 0'
        ($lines -join "`n") | Should -Match 'LSAERR 4'
        ($lines -join "`n") | Should -Match 'LSAERR LAST'
        ($lines -join "`n") | Should -Not -Match 'wininit'
        ($lines -join "`n") | Should -Not -Match 'sxe'
        ($lines -join "`n") | Should -Not -Match '\.if'
        ($lines -join "`n") | Should -Not -Match 'LASTERROR'
    }

    It 'reads all history entries from the NtTerminateProcess hit (round 32)' {
        # The acceptance case: the full history names the failing
        # sub-call chain -- [0] 'LoadParameters failed', [1]
        # 'LsapDbInitializeServer(1) failed', LAST 'LsapInitLsa
        # failed' -- while the NTTERMINATE block still yields its
        # 3 Evaluate lines and the LastErrorValue result is
        # unchanged. The last entry is both the fixed entry [2]
        # and the LAST block (the command reads it twice); both
        # must agree.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r32KdLogFull -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 3
        $parsed.LsaErrorArray | Should -Be 2412750843728
        $parsed.LsaErrorStatus | Should -Be 3221225473
        $parsed.LsaErrorMessage | Should -Be 'LsapInitLsa failed'
        $parsed.LsaErrorEntries.Count | Should -Be 3
        $parsed.LsaErrorEntries[0].Index | Should -Be 0
        $parsed.LsaErrorEntries[0].Status | Should -Be 3221226021
        $parsed.LsaErrorEntries[0].Message | Should -Be 'LoadParameters failed'
        $parsed.LsaErrorEntries[1].Index | Should -Be 1
        $parsed.LsaErrorEntries[1].Status | Should -Be 3221226021
        $parsed.LsaErrorEntries[1].Message | Should -Be 'LsapDbInitializeServer(1) failed'
        $parsed.LsaErrorEntries[2].Index | Should -Be 2
        $parsed.LsaErrorEntries[2].Status | Should -Be 3221225473
        $parsed.LsaErrorEntries[2].Message | Should -Be 'LsapInitLsa failed'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'lsass.exe'
        $parsed.LastErrorValue | Should -Be 3221226021
        $parsed.LastErrorSource | Should -Be 'ntterminate'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'lsass.exe'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
        $parsed.PanicCallerResolved | Should -BeTrue
    }

    It 'drops entries at or beyond the count (round 32)' {
        # Count 2: entries 2..4 are garbage the fixed reads
        # returned anyway (the command has no branch). The
        # parser must drop them -- a garbage status must never
        # become the verdict -- while LAST (entry 1 here) still
        # names the last real entry.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r32KdLogCount2 -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 2
        $parsed.LsaErrorArray | Should -Be 2412750843728
        $parsed.LsaErrorStatus | Should -Be 3221226021
        $parsed.LsaErrorMessage | Should -Be 'LsapDbInitializeServer(1) failed'
        $parsed.LsaErrorEntries.Count | Should -Be 2
        $parsed.LsaErrorEntries[0].Message | Should -Be 'LoadParameters failed'
        $parsed.LsaErrorEntries[1].Message | Should -Be 'LsapDbInitializeServer(1) failed'
        ($parsed.LsaErrorEntries.Message -join ' ') | Should -Not -Match 'GARBAGE'
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'ignores all entries when the history count is 0 (round 32)' {
        # Count 0 means the history is empty -- every fixed and
        # LAST read ran anyway and returned garbage; all of it
        # must be ignored. The count itself IS recorded, so the
        # check record can tell "empty" from "unreadable".
        $parsed = ConvertFrom-CleanKdLog -Content $script:r32KdLogZeroFull -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 0
        $parsed.LsaErrorArray | Should -Be 2412750843728
        $parsed.LsaErrorStatus | Should -BeNullOrEmpty
        $parsed.LsaErrorMessage | Should -BeNullOrEmpty
        $parsed.LsaErrorEntries.Count | Should -Be 0
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'leaves the LSA fields empty when the history reads fail (round 32)' {
        # No Evaluate line in any LSAERR block (every read errored
        # inside `.catch`): nothing is recorded, never guessed.
        # The NTTERMINATE block itself still parses -- a failed
        # LSAERR read must not drop the hit.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r32KdLogFailedFull -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeFalse
        $parsed.LsaErrorCount | Should -BeNullOrEmpty
        $parsed.LsaErrorArray | Should -BeNullOrEmpty
        $parsed.LsaErrorStatus | Should -BeNullOrEmpty
        $parsed.LsaErrorMessage | Should -BeNullOrEmpty
        $parsed.LsaErrorEntries.Count | Should -Be 0
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.LastErrorValue | Should -Be 3221226021
        $parsed.LastErrorSource | Should -Be 'ntterminate'
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'keeps the entry status when its message read fails (round 32)' {
        # A partial entry block: entry 0's status came back, but
        # the `du` failed (the message pointer was unreadable) --
        # the status is still evidence, the message stays empty,
        # and the block still counts as recorded.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r32KdLogPartialFull -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 3
        $parsed.LsaErrorArray | Should -Be 2412750843728
        $parsed.LsaErrorStatus | Should -Be 3221225473
        $parsed.LsaErrorMessage | Should -Be 'LsapInitLsa failed'
        $parsed.LsaErrorEntries.Count | Should -Be 3
        $parsed.LsaErrorEntries[0].Status | Should -Be 3221226021
        $parsed.LsaErrorEntries[0].Message | Should -BeNullOrEmpty
        $parsed.LsaErrorEntries[1].Message | Should -Be 'LsapDbInitializeServer(1) failed'
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'promotes the last fixed entry when the LAST block fails (round 32)' {
        # The LAST block's reads errored inside `.catch`, but
        # the fixed block for index count-1 read the same slot
        # -- it promotes to the last entry instead of leaving
        # the status empty. The garbage entries 3..4 are still
        # dropped by the count filter.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r32KdLogLastFailed -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 3
        $parsed.LsaErrorArray | Should -Be 2412750843728
        $parsed.LsaErrorStatus | Should -Be 3221225473
        $parsed.LsaErrorMessage | Should -Be 'LsapInitLsa failed'
        $parsed.LsaErrorEntries.Count | Should -Be 3
        $parsed.LsaErrorEntries[2].Status | Should -Be 3221225473
        $parsed.LsaErrorEntries[2].Message | Should -Be 'LsapInitLsa failed'
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'joins a du message split across two lines (round 33)' {
        # Round 32's verdict showed only the first 32 characters
        # of entry 0's message ("LsapCheckIfMachineIsSecureByDefa")
        # because the parser took only the first quoted `du` line.
        # WinDbg's `du` wraps a message longer than 32 UTF-16
        # chars onto a continuation line (0x40 bytes later), and a
        # message of exactly 32 chars gets an empty continuation
        # line (""). The parser must join all continuation lines
        # of one `du` into a single message. Fixture values are
        # the verbatim r32 live log (entry 0 status 0xC0070002).
        $parsed = ConvertFrom-CleanKdLog -Content $script:r33KdLogDuSplit -Transport 'kdnet'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 3
        $parsed.LsaErrorEntries.Count | Should -Be 3
        $parsed.LsaErrorEntries[0].Status | Should -Be 3221684226
        $parsed.LsaErrorEntries[0].Message | Should -Be 'LsapCheckIfMachineIsSecureByDefault failed'
        $parsed.LsaErrorEntries[1].Status | Should -Be 3221225473
        $parsed.LsaErrorEntries[1].Message | Should -Be 'LsapDbInitializeServer(1) failed'
        $parsed.LsaErrorEntries[2].Status | Should -Be 3221225473
        $parsed.LsaErrorEntries[2].Message | Should -Be 'LsapInitLsa failed'
        $parsed.LsaErrorStatus | Should -Be 3221225473
        $parsed.LsaErrorMessage | Should -Be 'LsapInitLsa failed'
        $parsed.DeadProcess | Should -Be 'lsass.exe'
    }

    It 'names the dead process and the LSA error without any shutdown hit (round 32)' {
        # Round 31's truncation shape: lsass exited, the LSA
        # history was read, but the KD log ends before wininit's
        # NtShutdownSystem call. The parser must still name the
        # dead process (last exit overall) and the LSA error --
        # the evidence does not depend on the shutdown hit.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r32KdLogNoShutdown -Transport 'kdnet'
        $parsed.ShutdownRequested | Should -BeFalse
        $parsed.PowerWriteHit | Should -BeFalse
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'lsass.exe'
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 3
        $parsed.LsaErrorStatus | Should -Be 3221225473
        $parsed.LsaErrorMessage | Should -Be 'LsapInitLsa failed'
        $parsed.LsaErrorEntries.Count | Should -Be 3
        $parsed.ShutdownCallerProcess | Should -BeNullOrEmpty
    }

    It 'verdict evidence names the dead process and the history with a shutdown (round 32)' {
        # The evidence helper is the single source for the
        # verdict's evidence lines (shutdown throw and
        # black-screen throw both call it): dead process +
        # killer + last error + lsa init error + the earlier
        # history entries (all but the last, which the lsa init
        # error line already names).
        $parsed = ConvertFrom-CleanKdLog -Content $script:r32KdLogFull -Transport 'kdnet'
        $evidence = Get-CleanKdVerdictEvidence -KdShutdown $parsed
        $evidence | Should -Match 'dead process \(last exit before shutdown\): lsass.exe'
        $evidence | Should -Match 'terminated by lsass.exe'
        $evidence | Should -Match 'last error at exit: 0xc0000225 \(ntterminate\)'
        $evidence | Should -Match 'lsa init error: 0xc0000001 \(LsapInitLsa failed\)'
        $evidence | Should -Match 'lsa error history: \[0\] 0xc0000225 \(LoadParameters failed\); \[1\] 0xc0000225 \(LsapDbInitializeServer\(1\) failed\)'
    }

    It 'verdict evidence names the dead process and the history without a shutdown (round 32)' {
        # The split: the evidence lines do NOT depend on the
        # shutdown hit. A log with no shutdown at all (round 31's
        # truncation) still yields the same evidence -- the
        # black-screen failure message carries it instead of
        # dropping it.
        $parsed = ConvertFrom-CleanKdLog -Content $script:r32KdLogNoShutdown -Transport 'kdnet'
        $evidence = Get-CleanKdVerdictEvidence -KdShutdown $parsed
        $evidence | Should -Match 'dead process \(last exit before shutdown\): lsass.exe'
        $evidence | Should -Match 'lsa init error: 0xc0000001 \(LsapInitLsa failed\)'
        $evidence | Should -Match 'lsa error history: \[0\] 0xc0000225 \(LoadParameters failed\)'
        $evidence | Should -Not -Match 'shutdown caller'
    }

    It 'verdict evidence names the empty history (round 32)' {
        $parsed = ConvertFrom-CleanKdLog -Content $script:r32KdLogZeroFull -Transport 'kdnet'
        $evidence = Get-CleanKdVerdictEvidence -KdShutdown $parsed
        $evidence | Should -Match 'lsa init error history empty \(count 0\)'
        $evidence | Should -Match 'dead process \(last exit before shutdown\): lsass.exe'
    }

    It 'verdict evidence is empty when nothing was recorded (round 32)' {
        $parsed = ConvertFrom-CleanKdLog -Content 'Connected to Windows 10 22621 x64 target at (Sat Nov 28 19:47:11.855 2026 (UTC + 0:00)), ptr64 TRUE' -Transport 'kdnet'
        $evidence = Get-CleanKdVerdictEvidence -KdShutdown $parsed
        $evidence | Should -Be ''
    }

    It 'the shutdown throw still names the shutdown caller (round 32)' {
        # Source-level wiring: the shutdown branch keeps the
        # caller line gated on ShutdownRequested, while the
        # evidence helper is called outside the gate (so the
        # black-screen throw can reuse it).
        $script:r32Verify | Should -Match 'live KD captured a guest-initiated shutdown'
        $script:r32Verify | Should -Match 'Get-CleanKdVerdictEvidence'
        $script:r32Verify | Should -Match 'shutdown caller'
    }

    It 'mock lsaerrfull then exit then shutdown wires through (round 32)' {
        # The mock emits the full history shape (count 3, entries
        # 0/1/2, garbage entries 3/4, LAST) after the NTTERMINATE
        # block, then the exit sequence, then the shutdown hit.
        # The session continues past the reads -- that is the
        # whole point of the `.catch` guards.
        $log = Join-Path $script:r32Work 'micpe-kd-lsaerrfull.log'
        Write-CleanKdInitScript -InitScriptPath $script:r32KdInit | Out-Null
        $proc = Start-R32MockKd -KdLogPath $log -InitPath $script:r32KdInit -ExtraArgs @('-bonc', '-ntterminate', '-lsaerrfull', '-processexit')
        $state = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $script:r32KdInit -State @{} -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
        $state['Done'] | Should -BeTrue
        $state['InitScriptRan'] | Should -BeTrue
        $state['BuIssued'] | Should -BeTrue
        $content = Get-Content -LiteralPath $log -Raw
        $content | Should -Match 'NTTERMINATE HIT'
        $content | Should -Match 'LSAERR 0'
        $content | Should -Match 'LSAERR LAST'
        $content | Should -Match 'LoadParameters failed'
        $content | Should -Match 'LsapInitLsa failed'
        $content | Should -Match 'PROCESS EXIT'
        $content | Should -Match 'NTSHUTDOWNSYSTEM HIT'
        $parsed = ConvertFrom-CleanKdLog -Content $content -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.LsaErrorRecorded | Should -BeTrue
        $parsed.LsaErrorCount | Should -Be 3
        $parsed.LsaErrorArray | Should -Be 2412750843728
        $parsed.LsaErrorStatus | Should -Be 3221225473
        $parsed.LsaErrorMessage | Should -Be 'LsapInitLsa failed'
        $parsed.LsaErrorEntries.Count | Should -Be 3
        $parsed.LsaErrorEntries[0].Message | Should -Be 'LoadParameters failed'
        $parsed.LsaErrorEntries[1].Message | Should -Be 'LsapDbInitializeServer(1) failed'
        $parsed.LsaErrorEntries[2].Message | Should -Be 'LsapInitLsa failed'
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.DeadProcess | Should -Be 'csrss.exe'
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
    }

    It 'shutdown grace wait returns at once when the hit already landed (round 32)' {
        $log = Join-Path $script:r32Work 'grace-already.log'
        @('Connected to Windows 10 22621 x64 target', '*** NTSHUTDOWNSYSTEM HIT ***') | Set-Content -LiteralPath $log
        Wait-CleanKdShutdown -KdLogPath $log -TimeoutSec 5 -PollIntervalSec 1 | Should -BeTrue
    }

    It 'shutdown grace wait does not wait without an lsass exit (round 32)' {
        # No PROCESS EXIT block at all: nothing is imminent, so
        # the wait must return immediately instead of burning the
        # timeout on a guest that is still booting.
        $log = Join-Path $script:r32Work 'grace-noexit.log'
        @('Connected to Windows 10 22621 x64 target', 'refs.sys loaded.') | Set-Content -LiteralPath $log
        Wait-CleanKdShutdown -KdLogPath $log -TimeoutSec 5 -PollIntervalSec 1 | Should -BeFalse
    }

    It 'shutdown grace wait waits for the hit to land (round 32)' {
        $log = Join-Path $script:r32Work 'grace-midwait.log'
        @('Connected to Windows 10 22621 x64 target', '*** PROCESS EXIT ***', 'PROCESS ffff8706f6f8c080', '    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278', '    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.', '    Image: lsass.exe') | Set-Content -LiteralPath $log
        $job = Start-Job -ScriptBlock { param($p) Start-Sleep -Seconds 2; Add-Content -LiteralPath $p -Value '*** NTSHUTDOWNSYSTEM HIT ***' } -ArgumentList $log
        try {
            Wait-CleanKdShutdown -KdLogPath $log -TimeoutSec 10 -PollIntervalSec 1 | Should -BeTrue
        }
        finally {
            $null = Wait-Job -Job $job -Timeout 10 -ErrorAction SilentlyContinue
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
    }

    It 'shutdown grace wait times out without a hit (round 32)' {
        $log = Join-Path $script:r32Work 'grace-timeout.log'
        @('Connected to Windows 10 22621 x64 target', '*** PROCESS EXIT ***', 'PROCESS ffff8706f6f8c080', '    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278', '    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.', '    Image: lsass.exe') | Set-Content -LiteralPath $log
        Wait-CleanKdShutdown -KdLogPath $log -TimeoutSec 3 -PollIntervalSec 1 | Should -BeFalse
    }

    It 'shutdown grace wait prints an explicit line when it triggers (round 33)' {
        # Round 32's check record could only infer the wait ran from
        # 46 quiet seconds in the job log. The wait now prints one
        # line when it triggers (lsass exited, no shutdown hit yet),
        # stating the trigger and the wait budget, so the next
        # round's checker can confirm it ran from the job log.
        # Write-Host writes to the Information stream (6) in
        # PowerShell 5+, so 6>&1 captures the line; the $false
        # return value rides along and is ignored by the match.
        $log = Join-Path $script:r32Work 'grace-logline.log'
        @('Connected to Windows 10 22621 x64 target', '*** PROCESS EXIT ***', 'PROCESS ffff8706f6f8c080', '    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278', '    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.', '    Image: lsass.exe') | Set-Content -LiteralPath $log
        $out = Wait-CleanKdShutdown -KdLogPath $log -TimeoutSec 2 -PollIntervalSec 1 6>&1
        ($out -join "`n") | Should -Match 'shutdown grace wait: lsass exited, no NTSHUTDOWNSYSTEM/HALPPOWERWRITERESETCOMMAND hit yet'
        ($out -join "`n") | Should -Match 'waiting up to 2s, poll every 1s'
    }

    It 'lsass exit detection needs a PROCESS EXIT block naming lsass (round 32)' {
        $log = Join-Path $script:r32Work 'exit-detect.log'
        @('Connected to Windows 10 22621 x64 target', '*** PROCESS EXIT ***', 'PROCESS ffff8706f6f8c080', '    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278', '    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.', '    Image: lsass.exe') | Set-Content -LiteralPath $log
        Test-CleanKdLsassExited -KdLogPath $log | Should -BeTrue
        $log2 = Join-Path $script:r32Work 'exit-detect-neg.log'
        @('Connected to Windows 10 22621 x64 target', '*** PROCESS EXIT ***', 'PROCESS ffff8706f6f8c080', '    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278', '    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.', '    Image: csrss.exe') | Set-Content -LiteralPath $log2
        Test-CleanKdLsassExited -KdLogPath $log2 | Should -BeFalse
        Test-CleanKdLsassExited -KdLogPath (Join-Path $script:r32Work 'does-not-exist.log') | Should -BeFalse
    }
}

Describe 'Round 42 seed (rerun 38) KD MiniNT discrimination probes and NTTERMINATE verdict' {
    BeforeAll {
        # Same dot-source pattern as the round 32 block.
        $script:r38Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r38-$(Get-Random)"
        $script:r38Share = Join-Path $script:r38Dir 'share'
        New-Item -ItemType Directory -Path $script:r38Share -Force | Out-Null
        $script:r38Iso = Join-Path $script:r38Dir 'test.iso'
        New-Item -ItemType File -Path $script:r38Iso -Force | Out-Null
        $script:r38Work = Join-Path $script:r38Dir 'work'
        New-Item -ItemType Directory -Path $script:r38Work -Force | Out-Null
        $script:r38Code = Join-Path $script:r38Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r38Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r38Iso -OvmfPath $script:r38Code -WorkDir $script:r38Work
        $script:r38Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r38KdInit = Join-Path $script:r38Work 'kd-init.txt'
        $script:r38MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r38Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R38MockKd {
            # Same launcher as the round 32 block.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r38Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r38MockProcs.Add($proc)
            return $proc
        }

        function Stop-R38MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }
    }

    AfterAll {
        foreach ($p in $script:r38MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r38Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'carries the four round 44 registry probes in the NtTerminateProcess breakpoint (round 44)' {
        # Round 44 (r44-diag/mechanism-note.md §2): the probe set
        # shrinks from six to four. MININT-CCSNS is deleted (three
        # rounds of "Could not find key", ruled not-trustworthy in
        # r39 -- and it killed r43's third hit); MININT-FINDKCB is
        # deleted (three rounds of "Sorry" only). The four that stay
        # are the ControlSet001 MiniNT proof, the CrashControl
        # positive control, the live Select values, and the hivelist
        # reachability proof.
        Write-CleanKdInitScript -InitScriptPath $script:r38KdInit
        $init = Get-Content -LiteralPath $script:r38KdInit
        $init.Count | Should -Be 11
        $init[5] | Should -Match 'bu nt!NtTerminateProcess'
        $init[5] | Should -Match 'MININT'
        $init[5] | Should -Match 'MININT-NS'
        $init[5] | Should -Match 'MININT-POS'
        $init[5] | Should -Match 'MININT-SELECT'
        $init[5] | Should -Match 'MININT-HIVELIST'
        $init[5] | Should -Not -Match 'MININT-CCS'
        $init[5] | Should -Not -Match 'MININT-FINDKCB'
        $init[5] | Should -Match '!reg querykey'
        $init[5] | Should -Not -Match '!reg findkcb'
        $init[5] | Should -Not -Match 'CurrentControlSet'
        $init[5] | Should -Match 'CrashControl'
        $init[5] | Should -Match 'Select'
        # No `.if` anywhere: a breakpoint command that fails to parse
        # would swallow `g` and freeze the guest at the breakpoint.
        ($init -join "`n") | Should -Not -Match '\.if'
    }

    It 'runs the LSAERR block before the registry probes so the decision-critical reads survive a mid-command transport loss (round 44)' {
        # Round 44 inverts the round 38 placement rule
        # (r44-diag/mechanism-note.md §2): r43 lost the LSAERR
        # reads because the transport died during the MININT-CCSNS
        # probe, before the LSAERR block ever ran -- so the
        # decision-critical reads now go first, and the probes
        # (supporting evidence, already proven 3/3 in r43) run
        # after `.reload /user` and after the LSAERR block.
        Write-CleanKdInitScript -InitScriptPath $script:r38KdInit
        $cmd = (Get-Content -LiteralPath $script:r38KdInit)[5]
        $reloadAt = $cmd.IndexOf('.reload /user')
        $reloadAt | Should -BeGreaterThan 0
        $cmd.IndexOf('*** LSAERR ***') | Should -BeLessThan $cmd.IndexOf('*** MININT-NS ***')
        $cmd.IndexOf('*** LSAERR LAST ***') | Should -BeLessThan $cmd.IndexOf('*** MININT-NS ***')
        foreach ($marker in @('*** MININT-NS ***', '*** MININT-POSNS ***', '*** MININT-SELECTNS ***', '*** MININT-HIVELIST ***')) {
            $at = $cmd.IndexOf($marker)
            $at | Should -BeGreaterThan -1
            $at | Should -BeGreaterThan $reloadAt
        }
        $cmd | Should -Not -Match 'MININT-CCSNS'
        $cmd | Should -Not -Match 'MININT-FINDKCB'
        # Every probe is `.catch`-guarded (round 29): a failed
        # `!reg` read must not swallow the trailing `g`.
        $cmd | Should -Match '\.catch \{ !reg querykey'
    }

    It 'names lsass as the dead process when its PROCESS EXIT block never arrived (round 38)' {
        # Regression for the round 37 verdict bug: the verdict read
        # smss/winlogon (the last PROCESS EXIT block, r37 kd.log
        # line 371) while the last two NTTERMINATE hits (lines
        # 434/521) were lsass self-terminating (RtlExitUserProcess
        # calls NtTerminateProcess twice, handle 0 then -1, exit
        # 0xC0000001) and their PROCESS EXIT block never reached
        # the log -- the transport was lost during the fourth
        # hit's command, before the target resumed into
        # PspExitProcess. Shape modeled on the REAL round 37
        # micpe-kd.log, condensed: two smss NTTERMINATE hits with
        # exit 0, two PROCESS EXIT blocks (smss/smss, then
        # smss/winlogon), two lsass NTTERMINATE hits with exit
        # 0xC0000001, then the transport-loss lines. No
        # NTSHUTDOWNSYSTEM HIT (round 37 had none: 0 actual hits).
        $log = @'
Connected to Windows 10 22621 x64 target at (Mon Nov 30 22:58:20.000 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** KD-INIT START ***
*** KD-INIT BU ISSUED ***
refs.sys loaded.
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffff8706f6ed3080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`09832858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`09832860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffff8706f6ed3080       Image:         smss.exe
PROCESS ffff8706f6ed3080
    SessionId: 0  Cid: 0278    Peb: 00000000  ParentCid: 0004
    Image: smss.exe
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffff8706f6ed3080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`09832858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`09832860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffff8706f6f4c080       Image:         winlogon.exe
PROCESS ffff8706f6ed3080
    SessionId: 1  Cid: 0278    Peb: 00000000  ParentCid: 0004
    Image: smss.exe
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 31 = 00000000`0000001f
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 000000c7812e7000 Win32Thread: 0000000000000000 RUNNING on processor 3
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 203 = 00000000`000000cb
... Retry sending the same data packet for 64 times.
The transport connection between host kernel debugger and target Windows seems lost.
'@
        $parsed = ConvertFrom-CleanKdLog -Content $log -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 4
        $parsed.NtTerminateBlocks[2].Process | Should -Be 'lsass.exe'
        $parsed.NtTerminateBlocks[2].Handle | Should -Be 0
        $parsed.NtTerminateBlocks[3].Process | Should -Be 'lsass.exe'
        $parsed.NtTerminateBlocks[3].Handle | Should -Be -1
        $parsed.ProcessExitHit | Should -BeTrue
        $parsed.ProcessExitImages.Count | Should -Be 2
        $parsed.ProcessExitImages[1] | Should -Be 'smss.exe'
        $parsed.ShutdownRequested | Should -BeFalse
        # The NTTERMINATE hit -- not the stale PROCESS EXIT block --
        # names the dead process.
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'lsass.exe'
    }

    It 'keeps the PROCESS EXIT verdict for a cross-process kill (round 38 guard)' {
        # The NTTERMINATE hit names the dead process only when it
        # is a self-termination (handle 0 or -1). A cross-process
        # kill (any other handle) keeps the PROCESS EXIT
        # derivation, which names the victim via `!process @rdx 0`:
        # wininit's death worker terminates lsass (round 26 shape).
        $log = @'
Connected to Windows 10 22621 x64 target at (Mon Nov 30 22:58:20.000 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 000000bc6dd7f000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffff8706f6ed3080       Image:         wininit.exe
Evaluate expression: 4660 = 00000000`00001234
Evaluate expression: 3221225473 = 00000000`c0000001
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`09832858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`09832860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 000000bc6dd7f000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffff8706f6ed3080       Image:         wininit.exe
PROCESS ffff8706f6f8c080
    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278
    Image: lsass.exe
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`096779d8 fffff804`3623dce5     nt!NtShutdownSystem
01 ffffd800`096779e0 00007ffb`c8f32654     nt!KiSystemServiceCopyEnd+0x25
02 000000bc`6e17f1c8 00007ff6`09d43905     ntdll!NtShutdownSystem+0x14
03 000000bc`6e17f1d0 00007ff6`09d3e7fe     wininit!InitiatePanicSystemShutdown+0x245
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 000000bc6dd7f000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffff8706f6ed3080       Image:         wininit.exe
'@
        $parsed = ConvertFrom-CleanKdLog -Content $log -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'wininit.exe'
        $parsed.NtTerminateBlocks[0].Handle | Should -Be 4660
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'wininit.exe'
        $parsed.ShutdownRequested | Should -BeTrue
        $parsed.ShutdownCallerProcess | Should -Be 'wininit.exe'
    }

    It 'does not take an exit-0 self-termination as the dead process (round 38 guard)' {
        # An exit-code-0 NtTerminateProcess call is a normal exit
        # (smss session 0) or a kernel-thread artifact (the round
        # 30 bad-read fixture: System, handle -1, exit 0), not
        # evidence of the trigger death -- the trigger death in
        # every observed failure is abnormal (0xC0000001). The
        # PROCESS EXIT derivation stays authoritative for it.
        $log = @'
Connected to Windows 10 22621 x64 target at (Mon Nov 30 22:58:20.000 2026 (UTC + 0:00)), ptr64 TRUE
Kernel Debugger connection established.
*** NTTERMINATE HIT ***
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffff8706f6ed3080       Image:         System
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
*** PROCESS EXIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`09832858 fffff804`364a9695     nt!PspExitProcess
01 ffffd800`09832860 fffff804`3649d4e2     nt!PspExitThread+0x5ed
THREAD ffff8706f6f4c080  Cid 0318.031c  Teb: 0000000000000000 Win32Thread: 0000000000000000 RUNNING on processor 3
Owning Process            ffff8706f6f8c080       Image:         lsass.exe
PROCESS ffff8706f6f8c080
    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278
    Image: lsass.exe
*** NTSHUTDOWNSYSTEM HIT ***
 # Child-SP          RetAddr               Call Site
00 ffffd800`096779d8 fffff804`3623dce5     nt!NtShutdownSystem
THREAD ffff8706f6f4c080  Cid 0278.034c  Teb: 000000bc6dd7f000 Win32Thread: 0000000000000000 RUNNING on processor 2
Owning Process            ffff8706f6ed3080       Image:         wininit.exe
'@
        $parsed = ConvertFrom-CleanKdLog -Content $log -Transport 'kdnet'
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 1
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'System'
        $parsed.NtTerminateBlocks[0].Handle | Should -Be -1
        $parsed.NtTerminateBlocks[0].ExitCode32 | Should -Be 0
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $parsed.DeadProcessKiller | Should -Be 'lsass.exe'
        $parsed.ShutdownRequested | Should -BeTrue
    }

    It 'mock stores the four round 44 probe paths with single backslashes (round 44)' {
        # The stored command (after kd's C-style unescape) must
        # carry all four probe paths with single backslashes --
        # the form `!reg querykey` needs -- and no
        # backslash-stripped malformed path may survive (round 36
        # lesson: a single backslash before a letter is dropped).
        # CCSNS/FINDKCB are deleted in round 44, so neither marker
        # nor the CurrentControlSet path may appear.
        $init = Join-Path $script:r38Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r38Work 'micpe-kd-r38probes.log'
        $proc = Start-R38MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $stored = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu nt!NtTerminateProcess ' })
            $stored.Count | Should -Be 1
            $stored[0] | Should -Match 'MININT-NS'
            $stored[0] | Should -Match 'MININT-POS'
            $stored[0] | Should -Match 'MININT-SELECT'
            $stored[0] | Should -Match 'MININT-HIVELIST'
            $stored[0] | Should -Not -Match 'MININT-CCS'
            $stored[0] | Should -Not -Match 'MININT-FINDKCB'
            $stored[0] | Should -Not -Match 'CurrentControlSet'
            $stored[0] | Should -Match 'CrashControl'
            $stored[0].Contains('REGISTRYMACHINESYSTEM') | Should -BeFalse
        }
        finally { Stop-R38MockKd -Proc $proc }
    }
}

Describe 'Round 42 seed (rerun 39) KD trailing-space probe fix' {
    BeforeAll {
        # Same dot-source pattern as the round 32 block.
        $script:r39Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r39-$(Get-Random)"
        $script:r39Share = Join-Path $script:r39Dir 'share'
        New-Item -ItemType Directory -Path $script:r39Share -Force | Out-Null
        $script:r39Iso = Join-Path $script:r39Dir 'test.iso'
        New-Item -ItemType File -Path $script:r39Iso -Force | Out-Null
        $script:r39Work = Join-Path $script:r39Dir 'work'
        New-Item -ItemType Directory -Path $script:r39Work -Force | Out-Null
        $script:r39Code = Join-Path $script:r39Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r39Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r39Iso -OvmfPath $script:r39Code -WorkDir $script:r39Work
        $script:r39Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r39KdInit = Join-Path $script:r39Work 'kd-init.txt'
        $script:r39MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r39Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R39MockKd {
            # Same launcher as the round 32 block.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r39Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r39MockProcs.Add($proc)
            return $proc
        }

        function Stop-R39MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }
    }

    AfterAll {
        foreach ($p in $script:r39MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r39Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'carries the four round 44 registry probes in the NtTerminateProcess breakpoint (round 44)' {
        # Round 44 (r44-diag/mechanism-note.md §2) deletes two of
        # the six round 40 probes: MININT-CCSNS (three rounds of
        # "Could not find key", ruled not-trustworthy in r39 -- and
        # it killed r43's third hit) and MININT-FINDKCB (three
        # rounds of "Sorry" only). Four probes remain, all no-space
        # form: MININT-NS / MININT-POSNS / MININT-SELECTNS, and
        # MININT-HIVELIST proves whether the extension can reach
        # the registry at all. `!reg keyinfo` is deliberately
        # absent: it needs addresses from a previous probe's output
        # and cannot be chained inside one static breakpoint command.
        Write-CleanKdInitScript -InitScriptPath $script:r39KdInit
        $init = Get-Content -LiteralPath $script:r39KdInit
        $init.Count | Should -Be 11
        $init[5] | Should -Match 'bu nt!NtTerminateProcess'
        foreach ($m in @('MININT-NS', 'MININT-POSNS', 'MININT-SELECTNS', 'MININT-HIVELIST')) {
            $init[5] | Should -Match $m
        }
        $init[5] | Should -Not -Match 'MININT-CCSNS'
        $init[5] | Should -Not -Match 'MININT-FINDKCB'
        $init[5] | Should -Match '!reg querykey'
        $init[5] | Should -Not -Match '!reg findkcb'
        $init[5] | Should -Match '!reg hivelist'
        $init[5] | Should -Not -Match 'CurrentControlSet'
        $init[5] | Should -Match 'CrashControl'
        $init[5] | Should -Match 'Select'
        $init[5] | Should -Not -Match 'keyinfo'
        # No `.if` anywhere: a breakpoint command that fails to parse
        # would swallow `g` and freeze the guest at the breakpoint.
        ($init -join "`n") | Should -Not -Match '\.if'
    }

    It 'runs the LSAERR block before the four probes so the decision-critical reads survive a mid-command transport loss (round 44)' {
        # Round 44 inverts the round 38/39 placement rule
        # (r44-diag/mechanism-note.md §2): r43 lost the LSAERR
        # reads because the transport died during the MININT-CCSNS
        # probe, before the LSAERR block ever ran -- so the
        # decision-critical reads now go first, and the four
        # remaining probes run after `.reload /user` and after the
        # LSAERR block.
        Write-CleanKdInitScript -InitScriptPath $script:r39KdInit
        $cmd = (Get-Content -LiteralPath $script:r39KdInit)[5]
        $reloadAt = $cmd.IndexOf('.reload /user')
        $reloadAt | Should -BeGreaterThan 0
        $cmd.IndexOf('*** LSAERR ***') | Should -BeLessThan $cmd.IndexOf('*** MININT-NS ***')
        $cmd.IndexOf('*** LSAERR LAST ***') | Should -BeLessThan $cmd.IndexOf('*** MININT-NS ***')
        foreach ($marker in @('*** MININT-NS ***', '*** MININT-POSNS ***', '*** MININT-SELECTNS ***', '*** MININT-HIVELIST ***')) {
            $at = $cmd.IndexOf($marker)
            $at | Should -BeGreaterThan -1
            $at | Should -BeGreaterThan $reloadAt
        }
        $cmd | Should -Not -Match 'MININT-CCSNS'
        $cmd | Should -Not -Match 'MININT-FINDKCB'
        # Every probe is `.catch`-guarded (round 29): a failed
        # `!reg` read must not swallow the trailing `g`.
        $cmd | Should -Match '\.catch \{ !reg querykey'
        $cmd | Should -Match '\.catch \{ !reg hivelist'
    }

    It 'mock stores the four round 44 probe paths with single backslashes (round 44)' {
        # The stored command (after kd's C-style unescape) must
        # carry all four probe paths with single backslashes --
        # the form `!reg querykey` needs -- and no
        # backslash-stripped malformed path may survive (round 36
        # lesson: a single backslash before a letter is dropped).
        # The no-space form must survive the store too: the
        # stored `MiniNT}` (no space before `}`) is what the
        # extension will receive. CCSNS/FINDKCB are deleted in
        # round 44, so neither marker nor the CurrentControlSet
        # path may appear.
        $init = Join-Path $script:r39Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r39Work 'micpe-kd-r39probes.log'
        $proc = Start-R39MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $stored = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu nt!NtTerminateProcess ' })
            $stored.Count | Should -Be 1
            foreach ($m in @('MININT-NS', 'MININT-POSNS', 'MININT-SELECTNS', 'MININT-HIVELIST')) {
                $stored[0] | Should -Match $m
            }
            $stored[0] | Should -Not -Match 'MININT-CCSNS'
            $stored[0] | Should -Not -Match 'MININT-FINDKCB'
            $stored[0] | Should -Not -Match 'CurrentControlSet'
            $stored[0] | Should -Match 'CrashControl'
            $stored[0].Contains('MiniNT}') | Should -BeTrue
            $stored[0].Contains('REGISTRYMACHINESYSTEM') | Should -BeFalse
        }
        finally { Stop-R39MockKd -Proc $proc }
    }
}

Describe 'Round 42 seed (rerun 42) KD NtLoadKey entry breakpoint (live one-shot return breakpoint in round 46)' {
    BeforeAll {
        # Same dot-source pattern as the round 39 block.
        $script:r42Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r42-$(Get-Random)"
        $script:r42Share = Join-Path $script:r42Dir 'share'
        New-Item -ItemType Directory -Path $script:r42Share -Force | Out-Null
        $script:r42Iso = Join-Path $script:r42Dir 'test.iso'
        New-Item -ItemType File -Path $script:r42Iso -Force | Out-Null
        $script:r42Work = Join-Path $script:r42Dir 'work'
        New-Item -ItemType Directory -Path $script:r42Work -Force | Out-Null
        $script:r42Code = Join-Path $script:r42Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r42Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r42Iso -OvmfPath $script:r42Code -WorkDir $script:r42Work
        $script:r42Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r42KdInit = Join-Path $script:r42Work 'kd-init.txt'
        $script:r42MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r42Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R42MockKd {
            # Same launcher as the round 39 block.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r42Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r42MockProcs.Add($proc)
            return $proc
        }

        function Stop-R42MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }
    }

    AfterAll {
        foreach ($p in $script:r42MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r42Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'entry breakpoint arms a live one-shot return breakpoint (round 46)' {
        # Round 46 (r46-diag/mechanism-note.md §0/§2): the r44
        # deletion stands for the STATIC `bu KernelBase+0xb704d`
        # line (r43: it never resolves -- `bl` showed it `u`,
        # 189 `Unable to resolve` lines), but the return value
        # is now read by a DYNAMIC breakpoint: the entry command
        # reloads user symbols and sets `bp /1
        # kernelbase+0xb704d "<RET command>"` at hit time, when
        # the module IS in the debugger's table. `bp` evaluates
        # immediately (unlike `bu`'s deferred resolution); `/1`
        # is one-shot, so each entry hit re-arms its own return
        # breakpoint. No `/p`: KernelBase is a KnownDll, one
        # absolute address serves wininit and lsass (r45 kd.log:
        # both hits' stacks show 0x8476704d, and the module table
        # lists KERNELBASE.dll at 7ffd846b0000; 0x846b0000 +
        # 0xb704d = 0x8476704d). The offset itself was right
        # (0xb704d, verified by disassembly); the parse timing
        # was the failure, and the timing is now live.
        Write-CleanKdInitScript -InitScriptPath $script:r42KdInit
        $init = Get-Content -LiteralPath $script:r42KdInit
        $init.Count | Should -Be 11
        $init[5] | Should -Match 'bu nt!NtTerminateProcess'
        $init[6] | Should -Match 'bu nt!NtLoadKey'
        $init[6] | Should -Match 'NTLOADKEY'
        $init[6] | Should -Match 'du poi\(poi\(@rdx\+0x10\)\+8\)'
        $init[6] | Should -Match 'du poi\(poi\(@rcx\+0x10\)\+8\)'
        $init[6] | Should -Match '!thread'
        $init[6] | Should -Not -Match 'gu'
        $init[6] | Should -Match 'NTLOADKEY RET'
        $init[6] | Should -Match '\? @rax'
        $init[6] | Should -Match '\.reload /user'
        $init[6] | Should -Match 'bp /1 kernelbase\+0xb704d'
        $init[6] | Should -Not -Match '/p '
        $init[6] | Should -Match '; g"$'
        # Order: reload (for the module table) before the `bp`,
        # the `bp` before the RET echo, the RET echo before the
        # `du` reads (a failed `bp` must not swallow them).
        $init[6].IndexOf('.reload /user') | Should -BeLessThan $init[6].IndexOf('bp /1 kernelbase')
        $init[6].IndexOf('bp /1 kernelbase') | Should -BeLessThan $init[6].IndexOf('NTLOADKEY RET')
        $init[6].IndexOf('NTLOADKEY RET') | Should -BeLessThan $init[6].IndexOf('du poi(poi(@rdx')
        # Exactly two escaped inner quotes: the RET command is
        # one quoted string inside the outer `bu "..."`.
        ([regex]::Matches($init[6], '\\"').Count) | Should -Be 2
        # `.catch` count: bp 1 + RET read 1 + path probes 4 + `du` reads 2 = 8 (round 49: DEVMAP+DEVDIR replace DOSDIR, probes 3 -> 4).
        ([regex]::Matches($init[6], '\.catch').Count) | Should -Be 8
        ($init -join "`n") | Should -Match 'kernelbase'
        ($init -join "`n") | Should -Match 'NTLOADKEY RET'
        $init[7] | Should -Be 'bl'
        $init[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $init[9] | Should -Be 'g'
        $init[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
        # No `.if` anywhere: a breakpoint command that fails to parse
        # would swallow `g` and freeze the guest at the breakpoint.
        ($init -join "`n") | Should -Not -Match '\.if'
    }

    It 'LSAERR-first NTTERMINATE command with four probes (round 44)' {
        # Round 44 (r44-diag/mechanism-note.md §2): the LSAERR
        # block moves before the probes (`.reload /user` first --
        # lsasrv symbols are needed to read it), and the probe set
        # shrinks from six to four. MININT-CCSNS is deleted (three
        # rounds of "Could not find key", ruled not-trustworthy in
        # r39 -- and it killed r43's third hit); MININT-FINDKCB is
        # deleted (three rounds of "Sorry" only). The four that stay
        # are NS, POSNS, SELECTNS, HIVELIST. `.catch` count is 15
        # LSAERR reads + 4 probes = 19.
        Write-CleanKdInitScript -InitScriptPath $script:r42KdInit
        $cmd = (Get-Content -LiteralPath $script:r42KdInit)[5]
        $cmd.IndexOf('.reload /user') | Should -BeLessThan $cmd.IndexOf('*** LSAERR ***')
        $cmd.IndexOf('*** LSAERR ***') | Should -BeLessThan $cmd.IndexOf('*** MININT-NS ***')
        $cmd.IndexOf('*** LSAERR LAST ***') | Should -BeLessThan $cmd.IndexOf('*** MININT-NS ***')
        foreach ($m in @('MININT-NS', 'MININT-POSNS', 'MININT-SELECTNS', 'MININT-HIVELIST')) {
            $cmd | Should -Match $m
        }
        $cmd | Should -Not -Match 'MININT-CCSNS'
        $cmd | Should -Not -Match 'MININT-FINDKCB'
        ([regex]::Matches($cmd, 'MiniNT\}')).Count | Should -Be 1
        ([regex]::Matches($cmd, 'MiniNT \}')).Count | Should -Be 0
        $cmd | Should -Not -Match '\*\*\* MININT \*\*\*'
        ([regex]::Matches($cmd, '\.catch').Count) | Should -Be 19
    }

    It 'mock stores the NtLoadKey entry line with the live return breakpoint (round 46)' {
        # The stored commands (after kd's C-style unescape) must
        # carry the entry line with `!thread`, the reload, and
        # the one-shot `bp` whose inner command is a REAL quoted
        # string (the `\"` escapes restored to `"` by the
        # converter -- the model of r44 §3 question 3). Still no
        # STATIC `bu KernelBase` line: the return breakpoint is
        # set at runtime by the entry command, not at init.
        $init = Join-Path $script:r42Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r42Work 'micpe-kd-r42ntloadkey.log'
        $proc = Start-R42MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $entry = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu nt!NtLoadKey ' })
            $entry.Count | Should -Be 1
            $entry[0] | Should -Match 'NTLOADKEY'
            $entry[0] | Should -Match '!thread'
            $entry[0] | Should -Match 'NTLOADKEY RET'
            $entry[0] | Should -Match 'bp /1 kernelbase\+0xb704d'
            $entry[0] | Should -Match '\? @rax'
            $entry[0] | Should -Match '\.reload /user'
            $entry[0] | Should -Match 'kernelbase\+0xb704d "\.echo \*\*\* NTLOADKEY RET'
            $entry[0] | Should -Not -Match '\\"'
            $entry[0] | Should -Not -Match 'gu'
            $ret = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu KernelBase' })
            $ret.Count | Should -Be 0
        }
        finally { Stop-R42MockKd -Proc $proc }
    }
}

Describe 'Round 43 KD UDP port conflict pre-flight and fail-fast' {
    BeforeAll {
        $script:r43Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r43-$(Get-Random)"
        $script:r43Work = Join-Path $script:r43Dir 'work'
        New-Item -ItemType Directory -Path $script:r43Work -Force | Out-Null
        $script:r43Iso = Join-Path $script:r43Dir 'test.iso'
        New-Item -ItemType File -Path $script:r43Iso -Force | Out-Null
        $script:r43Code = Join-Path $script:r43Dir 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r43Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r43Iso -OvmfPath $script:r43Code -WorkDir $script:r43Work
        $script:r43Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r43Procs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
    }
    AfterAll {
        foreach ($p in $script:r43Procs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
        }
        Remove-Item -LiteralPath $script:r43Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'Test-CleanUdpPortFree reports a free port, a held port, and a released port (round 43)' {
        # Real bind test, not a weak check: hold a port with a
        # UdpClient and the helper must say busy; release it and
        # the helper must say free. This is the exact probe the
        # kdnet pre-flight runs before kd.exe starts.
        $holder = [System.Net.Sockets.UdpClient]::new([System.Net.Sockets.AddressFamily]::InterNetworkV6)
        $holder.Client.DualMode = $true
        $holder.Client.Bind([System.Net.IPEndPoint]::new([System.Net.IPAddress]::IPv6Any, 0))
        $port = $holder.Client.LocalEndPoint.Port
        try {
            Test-CleanUdpPortFree -Port $port | Should -BeFalse
        }
        finally { $holder.Dispose() }
        Test-CleanUdpPortFree -Port $port | Should -BeTrue
    }

    It 'Test-CleanUdpPortFree detects an IPv4 holder on the same port (round 43)' {
        # kd.exe binds IPv6 first, then IPv4 -- a dual-mode probe
        # that missed an IPv4 holder would be useless. Verified by
        # hand on this host: an IPv4 UdpClient holding the port
        # blocks a dual-mode IPv6 bind with AddressAlreadyInUse.
        $holder = [System.Net.Sockets.UdpClient]::new([System.Net.Sockets.AddressFamily]::InterNetwork)
        $holder.Client.Bind([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, 0))
        $port = $holder.Client.LocalEndPoint.Port
        try {
            Test-CleanUdpPortFree -Port $port | Should -BeFalse
        }
        finally { $holder.Dispose() }
        Test-CleanUdpPortFree -Port $port | Should -BeTrue
    }

    It 'Start-CleanKdSession throws when kd.exe dies on a busy UDP port (round 43)' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'the fake kd.exe is a shell script with a shebang; it only executes directly on Linux. The port-conflict path runs for real on the CI Windows runner with the real kd.exe'
        }
        # Fake kd.exe that dies exactly like r42: prints the port
        # message and exits 1. One attempt only, so the throw is
        # immediate.
        $fake = Join-Path $script:r43Work 'fake-kd-port.sh'
        [System.IO.File]::WriteAllText($fake, "#!/bin/sh`necho 'Port 50002 in use by OS. Restart this computer or reconfigure KDNET to use a different port and try again.'`necho 'Kernel debugger failed initialization, HRESULT 0x80004005'`nexit 1`n")
        chmod +x $fake
        $kdLog = Join-Path $script:r43Work 'micpe-kd-port.log'
        $init = Join-Path $script:r43Work 'kd-init-port.txt'
        $out = Join-Path $script:r43Work 'kd-console-port.out'
        $err = Join-Path $script:r43Work 'kd-console-port.err'
        { Start-CleanKdSession -KdPort 50002 -WorkDir $script:r43Work -KdLogPath $kdLog -InitScriptPath $init -DebuggerPath $fake -Variant 'baseline' -Transport 'kdnet' -KdNetKey '1.2.3.4' -ConsoleOutPath $out -ConsoleErrPath $err -StartupWaitSec 1 -PortStartAttempts 1 -PortRetryWaitSec 0 } | Should -Throw -ExpectedMessage '*UDP port 50002 is in use by the OS*'
    }

    It 'Start-CleanKdSession retries after a port conflict and succeeds on the second start (round 43)' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'the fake kd.exe is a shell script with a shebang; it only executes directly on Linux. The retry path runs for real on the CI Windows runner with the real kd.exe'
        }
        # First run dies on the port message; second run stays
        # alive (marker file). Three attempts, no wait, so the
        # second start is reached immediately.
        $marker = Join-Path $script:r43Work 'fake-kd-retry.marker'
        if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force }
        $fake = Join-Path $script:r43Work 'fake-kd-retry.sh'
        [System.IO.File]::WriteAllText($fake, "#!/bin/sh`nif [ -f '$marker' ]; then sleep 60; else touch '$marker'; echo 'Port 50002 in use by OS.'; exit 1; fi`n")
        chmod +x $fake
        $kdLog = Join-Path $script:r43Work 'micpe-kd-retry.log'
        $init = Join-Path $script:r43Work 'kd-init-retry.txt'
        $out = Join-Path $script:r43Work 'kd-console-retry.out'
        $err = Join-Path $script:r43Work 'kd-console-retry.err'
        $proc = Start-CleanKdSession -KdPort 50002 -WorkDir $script:r43Work -KdLogPath $kdLog -InitScriptPath $init -DebuggerPath $fake -Variant 'baseline' -Transport 'kdnet' -KdNetKey '1.2.3.4' -ConsoleOutPath $out -ConsoleErrPath $err -StartupWaitSec 1 -PortStartAttempts 3 -PortRetryWaitSec 0
        try {
            $proc | Should -Not -BeNullOrEmpty
            $proc.HasExited | Should -BeFalse
        }
        finally { if ($null -ne $proc) { $script:r43Procs.Add($proc) } }
    }

    It 'Start-CleanKdSession still returns null on a non-port immediate exit (round 43)' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'the fake kd.exe is a shell script with a shebang; it only executes directly on Linux. The non-port path runs for real on the CI Windows runner with the real kd.exe'
        }
        # Pin the round 31/34 behaviour: only a port conflict
        # throws. Any other immediate exit keeps returning $null.
        $fake = Join-Path $script:r43Work 'fake-kd-other.sh'
        [System.IO.File]::WriteAllText($fake, "#!/bin/sh`necho 'some other debugger failure'`nexit 1`n")
        chmod +x $fake
        $kdLog = Join-Path $script:r43Work 'micpe-kd-other.log'
        $init = Join-Path $script:r43Work 'kd-init-other.txt'
        $out = Join-Path $script:r43Work 'kd-console-other.out'
        $err = Join-Path $script:r43Work 'kd-console-other.err'
        $proc = Start-CleanKdSession -KdPort 50002 -WorkDir $script:r43Work -KdLogPath $kdLog -InitScriptPath $init -DebuggerPath $fake -Variant 'baseline' -Transport 'kdnet' -KdNetKey '1.2.3.4' -ConsoleOutPath $out -ConsoleErrPath $err -StartupWaitSec 1 -PortStartAttempts 3 -PortRetryWaitSec 0
        $proc | Should -BeNullOrEmpty
    }

    It 'the KD attach catch re-throws a port-conflict start failure (round 43)' {
        # Source-text wiring: the attach block wraps the session
        # start in try/catch and swallows ordinary failures as
        # diagnostic-only. A port conflict must escape (throw) so
        # the KD pass fails with the real reason instead of running
        # two QEMU rounds with no live KD. (The escaped pattern goes
        # in a variable first: passing [regex]::Escape(...) inline
        # after Should -Match does not bind as expected.)
        $expected = [regex]::Escape("if (`$_.Exception.Message -match 'UDP port \d+ is in use by the OS') { throw }")
        $script:r43Verify | Should -Match $expected
    }
}

Describe 'Round 44 KD LSAERR-first NTTERMINATE command and deleted return breakpoint' {
    BeforeAll {
        # Same dot-source pattern as the round 42 block.
        $script:r44Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r44-$(Get-Random)"
        $script:r44Share = Join-Path $script:r44Dir 'share'
        New-Item -ItemType Directory -Path $script:r44Share -Force | Out-Null
        $script:r44Iso = Join-Path $script:r44Dir 'test.iso'
        New-Item -ItemType File -Path $script:r44Iso -Force | Out-Null
        $script:r44Work = Join-Path $script:r44Dir 'work'
        New-Item -ItemType Directory -Path $script:r44Work -Force | Out-Null
        $script:r44Code = Join-Path $script:r44Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r44Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r44Iso -OvmfPath $script:r44Code -WorkDir $script:r44Work
        $script:r44Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r44KdInit = Join-Path $script:r44Work 'kd-init.txt'
        $script:r44MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r44Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R44MockKd {
            # Same launcher as the round 42 block.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r44Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r44MockProcs.Add($proc)
            return $proc
        }

        function Stop-R44MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }
    }

    AfterAll {
        foreach ($p in $script:r44MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r44Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'init script is 11 lines with 6 static breakpoints and a live return breakpoint in the entry command (round 46)' {
        # Round 44 (r44-diag/mechanism-note.md §0/§1): r43 proved
        # the STATIC `bu KernelBase+0xb704d` never resolves in a
        # kernel kdnet session (KernelBase.dll is user-mode, not
        # in the kernel debugger's module table; user-mode module
        # load events never reach the debugger -- `bl` showed it
        # `u`, and the log carried 189 `Unable to resolve
        # unqualified symbol` lines). The r42 premise ("KernelBase
        # is already loaded at the initial break-in, `bu` resolves
        # at once, same mechanism as `bu nt!NtLoadKey`") is wrong:
        # `nt` is the kernel itself, KernelBase is not. The dead
        # STATIC line stays deleted: 12 lines -> 11, 7 breakpoints
        # -> 6. Round 46 (r46-diag/mechanism-note.md §2) reads
        # the return value a different way: the entry command
        # reloads user symbols and sets a one-shot `bp` at the
        # live-evaluated absolute address -- no static `bu` line,
        # no extra init line, still 11 lines and 6 static
        # breakpoints. The entry line keeps the corrected register
        # map (rcx = TargetKey key name, rdx = SourceFile file
        # name) and `!thread` so the calling process is printed
        # (r43's two hits had different addresses but the caller
        # was never printed).
        Write-CleanKdInitScript -InitScriptPath $script:r44KdInit
        $init = Get-Content -LiteralPath $script:r44KdInit
        $init.Count | Should -Be 11
        $init[0] | Should -Be '.echo *** KD-INIT START ***'
        $init[5] | Should -Match 'bu nt!NtTerminateProcess'
        $init[6] | Should -Match 'bu nt!NtLoadKey'
        $init[6] | Should -Match 'NTLOADKEY'
        $init[6] | Should -Match 'du poi\(poi\(@rdx\+0x10\)\+8\)'
        $init[6] | Should -Match 'du poi\(poi\(@rcx\+0x10\)\+8\)'
        $init[6] | Should -Match '!thread'
        $init[6] | Should -Not -Match 'gu'
        $init[6] | Should -Match 'NTLOADKEY RET'
        $init[6] | Should -Match '\? @rax'
        $init[6] | Should -Match '\.reload /user'
        $init[6] | Should -Match 'bp /1 kernelbase\+0xb704d'
        $init[6] | Should -Match '; g"$'
        # Round 47: `.catch` count 5 -> 8 (three path probes).
        # Round 48: 8 -> 7 (the RET command dropped `!thread`).
        # Round 49: 7 -> 8 (DEVMAP+DEVDIR replace DOSDIR, probes 3 -> 4).
        ([regex]::Matches($init[6], '\.catch').Count) | Should -Be 8
        # The return breakpoint lives in the entry command now:
        # `kernelbase` appears, but never as a static `bu` line.
        ($init -join "`n") | Should -Match 'kernelbase'
        ($init -join "`n") | Should -Match 'NTLOADKEY RET'
        ($init -join "`n") | Should -Match '\? @rax'
        ($init -join "`n") | Should -Not -Match 'bu kernelbase'
        $init[7] | Should -Be 'bl'
        $init[8] | Should -Be '.echo *** KD-INIT BU ISSUED ***'
        $init[9] | Should -Be 'g'
        $init[10] | Should -Be '.echo *** KD-INIT G ISSUED ***'
        # No `.if` anywhere: a breakpoint command that fails to parse
        # would swallow `g` and freeze the guest at the breakpoint.
        ($init -join "`n") | Should -Not -Match '\.if'
    }

    It 'NTTERMINATE command reads LSAERR before the probes and keeps four probes (round 44)' {
        # Round 44 (r44-diag/mechanism-note.md §2): LSAERR is
        # readable in lsass context (r32, r36-r39 all read it);
        # r43 lost it only because the transport died during the
        # MININT-CCSNS probe, before the LSAERR block ever ran.
        # The transport died four times mid-command-string, always
        # inside one slow read -- so the decision-critical reads go
        # first (same survival logic round 38 used for the probes).
        # CCSNS is deleted (three rounds of "Could not find key",
        # ruled not-trustworthy in r39 -- and it is the probe that
        # killed r43's third hit) and FINDKCB is deleted (three
        # rounds of "Sorry" only, zero output). Four probes stay:
        # NS (live MiniNT proof), POSNS (positive control),
        # SELECTNS (live Select), HIVELIST (registry reachability).
        Write-CleanKdInitScript -InitScriptPath $script:r44KdInit
        $cmd = (Get-Content -LiteralPath $script:r44KdInit)[5]
        $cmd | Should -Match 'bu nt!NtTerminateProcess'
        # Order: `.reload /user` (lsasrv symbols) before the
        # LSAERR block, and the LSAERR block before every probe.
        $cmd.IndexOf('.reload /user') | Should -BeLessThan $cmd.IndexOf('*** LSAERR ***')
        $cmd.IndexOf('*** LSAERR ***') | Should -BeLessThan $cmd.IndexOf('*** MININT-NS ***')
        $cmd.IndexOf('*** LSAERR LAST ***') | Should -BeLessThan $cmd.IndexOf('*** MININT-NS ***')
        foreach ($m in @('MININT-NS', 'MININT-POSNS', 'MININT-SELECTNS', 'MININT-HIVELIST')) {
            $cmd | Should -Match $m
        }
        $cmd | Should -Not -Match 'MININT-CCSNS'
        $cmd | Should -Not -Match 'MININT-FINDKCB'
        # Exactly one probe ends in `MiniNT}` (NS); CCSNS is gone.
        ([regex]::Matches($cmd, 'MiniNT\}')).Count | Should -Be 1
        ([regex]::Matches($cmd, 'MiniNT \}')).Count | Should -Be 0
        # Every read is `.catch`-guarded: 1 LastError + count +
        # array + 5 entries x 2 + last x 2 = 15 `.catch`es, plus
        # 4 for the remaining `!reg` probes = 19.
        ([regex]::Matches($cmd, '\.catch').Count) | Should -Be 19
        $cmd | Should -Match '\.catch \{ \? dwo\(lsasrv\+0x177c48\) \}'
        $cmd | Should -Match '\.catch \{ \? poi\(lsasrv\+0x177c40\) \}'
        $cmd | Should -Match 'LSAERR 0'
        $cmd | Should -Match 'LSAERR 4'
        $cmd | Should -Match 'LSAERR LAST'
    }

    It 'mock stores the NtLoadKey entry line with the live return breakpoint, no KernelBase bu line (round 46)' {
        # The stored commands (after kd's C-style unescape) must
        # carry the entry line with `!thread`, the reload, and
        # the one-shot `bp` whose inner command is a REAL quoted
        # string (the `\"` escapes restored to `"` by the
        # converter -- the model of r44 §3 question 3). The r42
        # mock test asserted both lines; the STATIC return line
        # stays deleted in round 44, and round 46 sets the return
        # breakpoint at runtime instead, so its absence as a `bu`
        # line is still the assertion.
        $init = Join-Path $script:r44Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r44Work 'micpe-kd-r44ntloadkey.log'
        $proc = Start-R44MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $entry = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu nt!NtLoadKey ' })
            $entry.Count | Should -Be 1
            $entry[0] | Should -Match 'NTLOADKEY'
            $entry[0] | Should -Match '!thread'
            $entry[0] | Should -Match 'NTLOADKEY RET'
            $entry[0] | Should -Match 'bp /1 kernelbase\+0xb704d'
            $entry[0] | Should -Match '\? @rax'
            $entry[0] | Should -Match '\.reload /user'
            $entry[0] | Should -Match 'kernelbase\+0xb704d "\.echo \*\*\* NTLOADKEY RET'
            $entry[0] | Should -Not -Match '\\"'
            $entry[0] | Should -Not -Match 'gu'
            $ret = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu KernelBase' })
            $ret.Count | Should -Be 0
        }
        finally { Stop-R44MockKd -Proc $proc }
    }

    It 'port pre-flight idle path logs the free check (round 44)' {
        # Round 44 (r44-diag/mechanism-note.md §5): r43's gap was
        # that `Test-CleanUdpPortFree` only logs on the busy branch,
        # so a free pre-flight left no log line -- the round could
        # only prove the check ran indirectly ("kd.exe started at
        # the first try"). The free path now logs one line per
        # attempt. Source-text wiring, same pattern as the round 43
        # attach-catch test: the busy branch and the free branch
        # both live in `Start-CleanKdSession`'s retry loop.
        $script:r44Verify | Should -Match 'is free \(pre-flight check passed'
    }
}

Describe 'Round 45 seed (rerun 44) KD evidence grace wait' {
    BeforeAll {
        # Same dot-source pattern as the round 44 block.
        $script:r45Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r45-$(Get-Random)"
        $script:r45Share = Join-Path $script:r45Dir 'share'
        New-Item -ItemType Directory -Path $script:r45Share -Force | Out-Null
        $script:r45Iso = Join-Path $script:r45Dir 'test.iso'
        New-Item -ItemType File -Path $script:r45Iso -Force | Out-Null
        $script:r45Work = Join-Path $script:r45Dir 'work'
        New-Item -ItemType Directory -Path $script:r45Work -Force | Out-Null
        $script:r45Code = Join-Path $script:r45Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r45Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r45Iso -OvmfPath $script:r45Code -WorkDir $script:r45Work
    }

    AfterAll {
        Remove-Item -LiteralPath $script:r45Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'returns at once when the lsass exit already landed (round 45)' {
        # The common case costs 0 seconds: lsass already exited, so
        # there is nothing to wait for (same shape as the round 32
        # shutdown grace wait returning at once on a landed hit).
        $log = Join-Path $script:r45Work 'evidence-already.log'
        @('Connected to Windows 10 22621 x64 target', '*** PROCESS EXIT ***', 'PROCESS ffff8706f6f8c080', '    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278', '    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.', '    Image: lsass.exe') | Set-Content -LiteralPath $log
        Wait-CleanKdLsassExit -KdLogPath $log -TimeoutSec 5 -PollIntervalSec 1 | Should -BeTrue
    }

    It 'returns at once without waiting when the log is missing (round 45)' {
        # Control pass: no kd.log at all. The wait must return
        # immediately instead of burning the timeout on a file
        # that will never appear.
        Wait-CleanKdLsassExit -KdLogPath (Join-Path $script:r45Work 'does-not-exist.log') -TimeoutSec 5 -PollIntervalSec 1 | Should -BeFalse
    }

    It 'waits for the lsass exit to land mid-wait (round 45)' {
        # Round 44's shape: two smss PROCESS EXIT blocks, no lsass
        # yet. The lsass exit lands 2 s into the wait (background
        # job appends it, same pattern as the round 32 mid-wait
        # test); the wait must notice it and return true.
        $log = Join-Path $script:r45Work 'evidence-midwait.log'
        @('Connected to Windows 10 22621 x64 target',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f754080', '    SessionId: 0  Cid: 022c    Peb: 5e17072000  ParentCid: 01ac', '    DirBase: 1114b9000  ObjectTable: ffff9f0bfcafe200  HandleCount:  41.', '    Image: smss.exe',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f8d1080', '    SessionId: 1  Cid: 0278    Peb: fe31486000  ParentCid: 01ac', '    DirBase: 1114b9000  ObjectTable: ffff9f0bfcafe200  HandleCount:  41.', '    Image: smss.exe') | Set-Content -LiteralPath $log
        $job = Start-Job -ScriptBlock { param($p) Start-Sleep -Seconds 2; Add-Content -LiteralPath $p -Value @('*** PROCESS EXIT ***', 'PROCESS ffff8706f6f8c080', '    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278', '    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.', '    Image: lsass.exe') } -ArgumentList $log
        try {
            Wait-CleanKdLsassExit -KdLogPath $log -TimeoutSec 10 -PollIntervalSec 1 | Should -BeTrue
        }
        finally {
            $null = Wait-Job -Job $job -Timeout 10 -ErrorAction SilentlyContinue
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
    }

    It 'times out without an lsass exit (round 45)' {
        # Same two-smss shape, but no lsass exit ever lands: the
        # wait must burn the timeout and return false, not hang.
        $log = Join-Path $script:r45Work 'evidence-timeout.log'
        @('Connected to Windows 10 22621 x64 target',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f754080', '    SessionId: 0  Cid: 022c    Peb: 5e17072000  ParentCid: 01ac', '    DirBase: 1114b9000  ObjectTable: ffff9f0bfcafe200  HandleCount:  41.', '    Image: smss.exe',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f8d1080', '    SessionId: 1  Cid: 0278    Peb: fe31486000  ParentCid: 01ac', '    DirBase: 1114b9000  ObjectTable: ffff9f0bfcafe200  HandleCount:  41.', '    Image: smss.exe') | Set-Content -LiteralPath $log
        Wait-CleanKdLsassExit -KdLogPath $log -TimeoutSec 3 -PollIntervalSec 1 | Should -BeFalse
    }

    It 'prints an explicit line when it triggers (round 45)' {
        # Round 32's check record could only infer the shutdown
        # grace wait ran from 46 quiet seconds in the job log;
        # round 33 fixed that with one explicit line. The new
        # wait follows the same rule: one line on the first poll,
        # stating the trigger and the wait budget, so the next
        # round's checker can confirm it ran from the job log.
        # Write-Host writes to the Information stream (6) in
        # PowerShell 5+, so 6>&1 captures the line; the $false
        # return value rides along and is ignored by the match.
        $log = Join-Path $script:r45Work 'evidence-logline.log'
        @('Connected to Windows 10 22621 x64 target',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f754080', '    SessionId: 0  Cid: 022c    Peb: 5e17072000  ParentCid: 01ac', '    DirBase: 1114b9000  ObjectTable: ffff9f0bfcafe200  HandleCount:  41.', '    Image: smss.exe') | Set-Content -LiteralPath $log
        $out = Wait-CleanKdLsassExit -KdLogPath $log -TimeoutSec 2 -PollIntervalSec 1 6>&1
        ($out -join "`n") | Should -Match 'KD evidence grace wait: no lsass exit in micpe-kd.log yet'
        ($out -join "`n") | Should -Match 'waiting up to 2s for the lsass exit, poll every 1s'
    }

    It 'returns at once when a shutdown hit already landed (round 45)' {
        # A shutdown hit ends the wait too: the shutdown branch
        # below the wait handles it, so waiting for an lsass exit
        # on top of it would burn the timeout for nothing.
        $log = Join-Path $script:r45Work 'evidence-shutdown.log'
        @('Connected to Windows 10 22621 x64 target', '*** NTSHUTDOWNSYSTEM HIT ***') | Set-Content -LiteralPath $log
        Wait-CleanKdLsassExit -KdLogPath $log -TimeoutSec 5 -PollIntervalSec 1 | Should -BeTrue
    }

    It 'flow gates the wait on the black-screen error and re-reads after it (round 45)' {
        # Round 45 (r45-diag/mechanism-note.md §2.2): the wait is
        # only called when the round is already heading for the
        # black-screen gate, so a guest that reached LogonUI costs
        # 0 seconds; and $kdCaptured/$blackScreenError are
        # recomputed after the wait, so a bugcheck landing during
        # the wait flips the round 36 waiver instead of being
        # mislabelled as a black-screen stall. Source-text wiring,
        # same pattern as the round 44 pre-flight log-line test.
        $verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $verify | Should -Match 'Wait-CleanKdLsassExit -KdLogPath \$kdLog -TimeoutSec 120 -PollIntervalSec 5 -QemuProcess \$qemu'
        $verify | Should -Match 'KD evidence grace wait'
    }
}

Describe 'Round 46 seed (rerun 45) KD live one-shot return breakpoint for RegLoadKeyW' {
    BeforeAll {
        # Same dot-source pattern as the round 44 block.
        $script:r46Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r46-$(Get-Random)"
        $script:r46Share = Join-Path $script:r46Dir 'share'
        New-Item -ItemType Directory -Path $script:r46Share -Force | Out-Null
        $script:r46Iso = Join-Path $script:r46Dir 'test.iso'
        New-Item -ItemType File -Path $script:r46Iso -Force | Out-Null
        $script:r46Work = Join-Path $script:r46Dir 'work'
        New-Item -ItemType Directory -Path $script:r46Work -Force | Out-Null
        $script:r46Code = Join-Path $script:r46Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r46Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r46Iso -OvmfPath $script:r46Code -WorkDir $script:r46Work
        $script:r46Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r46KdInit = Join-Path $script:r46Work 'kd-init.txt'
        $script:r46MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r46Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R46MockKd {
            # Same launcher as the round 44 block.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r46Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r46MockProcs.Add($proc)
            return $proc
        }

        function Stop-R46MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }
    }

    AfterAll {
        foreach ($p in $script:r46MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r46Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'entry line arms the return breakpoint after reload, with escaped inner quotes (round 46)' {
        # Round 46 (r46-diag/mechanism-note.md §2): the entry
        # command reloads user symbols and sets a one-shot `bp`
        # at the live-evaluated absolute address, reading @rax
        # on return. Order matters: reload (module table) before
        # the `bp`; the `bp` before the RET echo; the RET echo
        # before the `du` reads, so a failed `bp` cannot swallow
        # them. The inner RET command is one quoted string, so
        # the raw line carries exactly two `\"` escapes. No `/p`
        # (KnownDlls share the base -- r46-diag §1), no `gu`
        # (r41: execution inside an event handler gets skipped),
        # no `.if` (the init-script tests forbid it).
        Write-CleanKdInitScript -InitScriptPath $script:r46KdInit
        $init = Get-Content -LiteralPath $script:r46KdInit
        $line = $init[6]
        $line | Should -Match 'bu nt!NtLoadKey'
        $line | Should -Match 'NTLOADKEY'
        $line | Should -Match '!thread'
        $line | Should -Match '\.reload /user'
        $line | Should -Match 'bp /1 kernelbase\+0xb704d'
        $line | Should -Match 'NTLOADKEY RET'
        $line | Should -Match '\.catch \{ \? @rax \}'
        # Round 48: the RET command dropped its `!thread`
        # (the entry `!thread` already named the caller); the
        # RET command is now echo + `? @rax` + `g` only.
        $line | Should -Not -Match 'NTLOADKEY RET.*!thread'
        $line | Should -Match '\? @rax \}; g\\"'
        $line | Should -Not -Match 'gu'
        $line | Should -Not -Match '/p '
        $line | Should -Match '; g"$'
        $line.IndexOf('.reload /user') | Should -BeLessThan $line.IndexOf('bp /1 kernelbase')
        $line.IndexOf('bp /1 kernelbase') | Should -BeLessThan $line.IndexOf('NTLOADKEY RET')
        $line.IndexOf('NTLOADKEY RET') | Should -BeLessThan $line.IndexOf('du poi(poi(@rdx')
        ([regex]::Matches($line, '\\"').Count) | Should -Be 2
        # Round 47: `.catch` count 5 -> 8 (three path probes).
        # Round 48: 8 -> 7 (the RET command dropped `!thread`).
        # Round 49: 7 -> 8 (DEVMAP+DEVDIR replace DOSDIR, probes 3 -> 4).
        ([regex]::Matches($line, '\.catch').Count) | Should -Be 8
        ($init -join "`n") | Should -Not -Match '\.if'
    }

    It 'mock round-trips the nested quotes to a real inner command (round 46)' {
        # Round 46 (r46-diag/mechanism-note.md §3.1): kd parses
        # `bu "..."` with C-style escapes, so `\"` restores to
        # `"` in the stored command -- this is the MODEL of r44
        # §3 question 3, not the live proof (the live proof is
        # the `bl` echo in the CI kd.log). The mock converter
        # already implements the rule (round 36); the test pins
        # the round-trip for the new nested command so a
        # generation regression is caught locally.
        $init = Join-Path $script:r46Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r46Work 'micpe-kd-r46ntloadkey.log'
        $proc = Start-R46MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $entry = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu nt!NtLoadKey ' })
            $entry.Count | Should -Be 1
            $entry[0] | Should -Match 'NTLOADKEY RET'
            $entry[0] | Should -Match 'bp /1 kernelbase\+0xb704d'
            $entry[0] | Should -Match 'kernelbase\+0xb704d "\.echo \*\*\* NTLOADKEY RET'
            $entry[0] | Should -Match '\.echo \*\*\* NTLOADKEY RET \*\*\*; \.catch \{ \? @rax \}; g"'
            $entry[0] | Should -Match 'g" \}; \.catch \{ du'
            $entry[0] | Should -Not -Match '\\"'
            $entry[0] | Should -Not -Match 'gu'
            $ret = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu KernelBase' })
            $ret.Count | Should -Be 0
        }
        finally { Stop-R46MockKd -Proc $proc }
    }

    It 'init script stays 11 lines with 6 static breakpoints (round 46)' {
        # The return breakpoint is set at runtime by the entry
        # command -- it adds no init line and no static `bu`
        # line. The `bl` at init still shows 6 breakpoints.
        Write-CleanKdInitScript -InitScriptPath $script:r46KdInit
        $init = Get-Content -LiteralPath $script:r46KdInit
        $init.Count | Should -Be 11
        (@($init | Where-Object { $_ -match '^bu nt!' }).Count) | Should -Be 6
        (@($init | Where-Object { $_ -match '^bu kernelbase' }).Count) | Should -Be 0
        (@($init | Where-Object { $_ -match 'kernelbase' }).Count) | Should -Be 1
        $init[6] | Should -Match 'bu nt!NtLoadKey'
    }

    It 'RET marker does not break NTTERMINATE parsing (round 46)' {
        # Round 46 (r46-diag/mechanism-note.md §2.4): the new
        # `*** NTLOADKEY RET ***` marker matches no parser
        # branch, and the NTTERMINATE block scan breaks at any
        # `***` marker -- so a RET block sitting between two
        # NTTERMINATE blocks must leave both blocks intact (the
        # smss exit 0 and the lsass exit 0xC0000001 with its
        # LastErrorValue), and its own Evaluate line must not
        # leak into either block or into an LSAERR record.
        $parsed = ConvertFrom-CleanKdLog -Content @'
Connected to Windows 10 22621 x64 target at (Tue Dec  1 16:43:25.322 2026 (UTC + 0:00)), ptr64 TRUE
*** NTTERMINATE HIT ***
THREAD ffffa304a4ccf080  Cid 0228.022c  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4cce080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 0 = 00000000`00000000
*** NTLOADKEY RET ***
Evaluate expression: 0 = 00000000`00000000
Owning Process            ffffa304a4d90080       Image:         wininit.exe
*** NTTERMINATE HIT ***
THREAD ffffa304a4d8c080  Cid 0320.0324  Teb: 000000972f90b000 Win32Thread: 0000000000000000 RUNNING on processor 0
Owning Process            ffffa304a4d90080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 203 = 00000000`000000cb
'@
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 2
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'smss.exe'
        $parsed.NtTerminateBlocks[0].ExitCode32 | Should -Be 0
        $parsed.NtTerminateBlocks[1].Process | Should -Be 'lsass.exe'
        $parsed.NtTerminateBlocks[1].ExitCode32 | Should -Be 3221225473
        $parsed.NtTerminateBlocks[1].LastErrorValue | Should -Be 203
        $parsed.LastErrorValue | Should -Be 203
        $parsed.LastErrorSource | Should -Be 'ntterminate'
        $parsed.LsaErrorRecorded | Should -BeFalse
    }
}

Describe 'Round 47 seed (rerun 46) path-segment probes for 0xC000003A' {
    BeforeAll {
        # Same dot-source pattern as the round 44/46 blocks.
        $script:r47Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r47-$(Get-Random)"
        $script:r47Share = Join-Path $script:r47Dir 'share'
        New-Item -ItemType Directory -Path $script:r47Share -Force | Out-Null
        $script:r47Iso = Join-Path $script:r47Dir 'test.iso'
        New-Item -ItemType File -Path $script:r47Iso -Force | Out-Null
        $script:r47Work = Join-Path $script:r47Dir 'work'
        New-Item -ItemType Directory -Path $script:r47Work -Force | Out-Null
        $script:r47Code = Join-Path $script:r47Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r47Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r47Iso -OvmfPath $script:r47Code -WorkDir $script:r47Work
        $script:r47Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r47KdInit = Join-Path $script:r47Work 'kd-init.txt'
        $script:r47MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r47Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R47MockKd {
            # Same launcher as the round 44/46 blocks.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r47Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r47MockProcs.Add($proc)
            return $proc
        }

        function Stop-R47MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }
    }

    AfterAll {
        foreach ($p in $script:r47MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r47Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'entry line probes the runtime path segments before reload (round 47)' {
        # Round 47 (r47-diag/mechanism-note.md §3): r46 fixed
        # the verdict at C (RegLoadKeyW itself fails with
        # 0xC000003A) but the file exists in the image, so the
        # next question is which segment of
        # `\??\X:\MICPE\system32\config\software` is missing at
        # runtime. Three `.catch`-guarded fast reads run right
        # after `!thread`, BEFORE `.reload /user` (the slowest
        # step -- round 38/44 survival logic: the decisive
        # reads print even if the transport dies in the reload):
        # `!object \??\X:` (is the X: drive letter in the DOS
        # namespace?), `!object \SystemRoot` (which device the
        # live SOFTWARE hive actually loaded from -- compare
        # with X:'s target), and `? poi(@rcx+0x08)` (the
        # TargetKey OBJECT_ATTRIBUTES RootDirectory handle --
        # non-zero closes candidate (c), zero reopens it).
        # Backslashes are doubled in the raw init line (round
        # 36: kd parses `bu "..."` with C-style escapes), so
        # the file carries `\\??\\X:` and `\\SystemRoot`.
        # Round 48: SYSROOT is deleted, DOSDIR (`!object \??`)
        # replaces it (r48-diag/mechanism-note.md §2), and the
        # RET command dropped its `!thread`.
        # Round 49: DOSDIR is deleted, DEVMAP+DEVDIR (`dt
        # nt!_DEVICE_MAP ... DriveMap / DosDevicesDirectory`)
        # replace it (r49-diag/mechanism-note.md §2).
        Write-CleanKdInitScript -InitScriptPath $script:r47KdInit
        $init = Get-Content -LiteralPath $script:r47KdInit
        $init.Count | Should -Be 11
        $line = $init[6]
        $line | Should -Match 'bu nt!NtLoadKey'
        $line | Should -Match 'NTLOADKEY'
        $line | Should -Match 'NTLOADKEY XDRIVE'
        $line | Should -Match 'NTLOADKEY DEVMAP'
        $line | Should -Match 'NTLOADKEY DEVDIR'
        $line | Should -Not -Match 'NTLOADKEY DOSDIR'
        $line | Should -Not -Match 'NTLOADKEY SYSROOT'
        $line | Should -Match 'NTLOADKEY TGTROOT'
        $line.Contains('!object \\??\\X:') | Should -BeTrue
        $line.Contains('!object \\?? }') | Should -BeFalse
        $line | Should -Match 'poi\(@rcx\+0x08\)'
        $line | Should -Match '\.reload /user'
        $line | Should -Match 'bp /1 kernelbase\+0xb704d'
        $line | Should -Match 'NTLOADKEY RET'
        $line | Should -Match '\? @rax'
        $line | Should -Not -Match 'gu'
        $line | Should -Match '; g"$'
        # Order: the four probes before the reload, the reload
        # before the `bp`, the `bp` before the RET echo, the RET
        # echo before the `du` reads.
        # Round 50: probes reordered (DEVMAP first, XDRIVE last)
        # -- r50-diag/mechanism-note.md §2; the probe set is
        # unchanged, only the order moved.
        $line.IndexOf('NTLOADKEY DEVMAP') | Should -BeLessThan $line.IndexOf('NTLOADKEY DEVDIR')
        $line.IndexOf('NTLOADKEY DEVDIR') | Should -BeLessThan $line.IndexOf('NTLOADKEY TGTROOT')
        $line.IndexOf('NTLOADKEY TGTROOT') | Should -BeLessThan $line.IndexOf('NTLOADKEY XDRIVE')
        $line.IndexOf('NTLOADKEY XDRIVE') | Should -BeLessThan $line.IndexOf('.reload /user')
        $line.IndexOf('.reload /user') | Should -BeLessThan $line.IndexOf('bp /1 kernelbase')
        $line.IndexOf('bp /1 kernelbase') | Should -BeLessThan $line.IndexOf('NTLOADKEY RET')
        $line.IndexOf('NTLOADKEY RET') | Should -BeLessThan $line.IndexOf('du poi(poi(@rdx')
        # Exactly two escaped inner quotes (the RET command only);
        # the probes add no quotes.
        ([regex]::Matches($line, '\\"').Count) | Should -Be 2
        # `.catch` count: bp 1 + RET read 1 + path probes 4 +
        # `du` reads 2 = 8 (round 49: DEVMAP+DEVDIR replace
        # DOSDIR, probes 3 -> 4).
        ([regex]::Matches($line, '\.catch').Count) | Should -Be 8
        ($init -join "`n") | Should -Not -Match '\.if'
    }

    It 'mock stores the path probes with single backslashes (round 47)' {
        # Round 47 (r47-diag/mechanism-note.md §3.1): the mock
        # converter models kd's C-style unescape, so the stored
        # entry line must carry the probes with SINGLE
        # backslashes (`\??\X:`, `\??`) -- the form the
        # live debugger will execute. Doubled backslashes in the
        # stored line would mean the unescape model (or the
        # source doubling) is wrong. Round 48: SYSROOT is
        # deleted, DOSDIR (`!object \??`) replaces it.
        $init = Join-Path $script:r47Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r47Work 'micpe-kd-r47ntloadkey.log'
        $proc = Start-R47MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $entry = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu nt!NtLoadKey ' })
            $entry.Count | Should -Be 1
            $entry[0] | Should -Match 'NTLOADKEY XDRIVE'
            $entry[0] | Should -Match 'NTLOADKEY DEVMAP'
            $entry[0] | Should -Match 'NTLOADKEY DEVDIR'
            $entry[0] | Should -Not -Match 'NTLOADKEY DOSDIR'
            $entry[0] | Should -Not -Match 'NTLOADKEY SYSROOT'
            $entry[0].Contains('!object \??\X:') | Should -BeTrue
            $entry[0].Contains('!object \\??\\X:') | Should -BeFalse
            $entry[0] | Should -Match 'dt nt!_DEVICE_MAP'
            $entry[0] | Should -Match 'poi\(@\$proc\+0x588\)'
            $entry[0] | Should -Match '0xfffffffffffffff0'
            $entry[0] | Should -Match 'DriveMap'
            $entry[0] | Should -Match 'DosDevicesDirectory'
            $entry[0] | Should -Match 'poi\(@rcx\+0x08\)'
            $entry[0] | Should -Match 'NTLOADKEY RET'
            $entry[0] | Should -Match 'bp /1 kernelbase\+0xb704d'
            $entry[0] | Should -Not -Match '\\"'
            $entry[0] | Should -Not -Match 'gu'
            $ret = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu KernelBase' })
            $ret.Count | Should -Be 0
        }
        finally { Stop-R47MockKd -Proc $proc }
    }

    It 'path-probe markers do not break NTTERMINATE parsing (round 47)' {
        # Round 47 (r47-diag/mechanism-note.md §3.2): the new
        # `*** NTLOADKEY XDRIVE/SYSROOT/TGTROOT ***` markers match
        # no parser branch, and the NTTERMINATE block scan breaks
        # at any `***` marker -- so a probe block (with its
        # `!object` output lines and the TGTROOT `Evaluate
        # expression:` line) sitting between two NTTERMINATE
        # blocks must leave both blocks intact, and the TGTROOT
        # Evaluate line must not leak into either block or into
        # an LSAERR record. Same shape as the round 46 RET-marker
        # test, with the new markers added.
        $parsed = ConvertFrom-CleanKdLog -Content @'
Connected to Windows 10 22621 x64 target at (Tue Dec  1 16:43:25.322 2026 (UTC + 0:00)), ptr64 TRUE
*** NTTERMINATE HIT ***
THREAD ffffa304a4ccf080  Cid 0228.022c  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4cce080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 0 = 00000000`00000000
*** NTLOADKEY ***
THREAD ffffa304a4d8c080  Cid 0278.027c  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4d90080       Image:         wininit.exe
*** NTLOADKEY XDRIVE ***
Object: ffffa304a4d90080  Type: (fffff8002eaf952f) SymbolicLink
    ObjectHeader: ffffa304a4d90050
    HandleCount: 1  PointerCount: 1
    Directory Object: ffffa304a4d90100  Name: X:
*** NTLOADKEY SYSROOT ***
Object: ffffa304a4d90080  Type: (fffff8002eaf952f) SymbolicLink
    ObjectHeader: ffffa304a4d90050
    HandleCount: 1  PointerCount: 1
    Directory Object: ffffa304a4d90100  Name: SystemRoot
*** NTLOADKEY TGTROOT ***
Evaluate expression: 4 = 00000000`00000004
*** NTLOADKEY RET ***
Evaluate expression: 0 = 00000000`00000000
Owning Process            ffffa304a4d90080       Image:         wininit.exe
*** NTTERMINATE HIT ***
THREAD ffffa304a4d8c080  Cid 0320.0324  Teb: 000000972f90b000 Win32Thread: 0000000000000000 RUNNING on processor 0
Owning Process            ffffa304a4d90080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 203 = 00000000`000000cb
'@
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 2
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'smss.exe'
        $parsed.NtTerminateBlocks[0].ExitCode32 | Should -Be 0
        $parsed.NtTerminateBlocks[1].Process | Should -Be 'lsass.exe'
        $parsed.NtTerminateBlocks[1].ExitCode32 | Should -Be 3221225473
        $parsed.NtTerminateBlocks[1].LastErrorValue | Should -Be 203
        $parsed.LastErrorValue | Should -Be 203
        $parsed.LastErrorSource | Should -Be 'ntterminate'
        $parsed.LsaErrorRecorded | Should -BeFalse
    }
}

Describe 'Round 48 seed (rerun 47) DOS namespace directory probe for (a1)' {
    BeforeAll {
        # Same dot-source pattern as the round 44/46/47 blocks.
        $script:r48Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r48-$(Get-Random)"
        $script:r48Share = Join-Path $script:r48Dir 'share'
        New-Item -ItemType Directory -Path $script:r48Share -Force | Out-Null
        $script:r48Iso = Join-Path $script:r48Dir 'test.iso'
        New-Item -ItemType File -Path $script:r48Iso -Force | Out-Null
        $script:r48Work = Join-Path $script:r48Dir 'work'
        New-Item -ItemType Directory -Path $script:r48Work -Force | Out-Null
        $script:r48Code = Join-Path $script:r48Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r48Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r48Iso -OvmfPath $script:r48Code -WorkDir $script:r48Work
        $script:r48Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r48KdInit = Join-Path $script:r48Work 'kd-init.txt'
        $script:r48MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r48Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R48MockKd {
            # Same launcher as the round 44/46/47 blocks.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r48Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r48MockProcs.Add($proc)
            return $proc
        }

        function Stop-R48MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }
    }

    AfterAll {
        foreach ($p in $script:r48MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r48Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'entry line lists the DOS namespace directory instead of probing SystemRoot (round 48)' {
        # Round 48 (r48-diag/mechanism-note.md §0-§2): r47
        # split the (a1) reading -- XDRIVE said `Object ??\X:
        # not found` but SYSROOT said `Object SystemRoot not
        # found` too, and the judgment table had no row for a
        # missing SystemRoot. The new probe does not resolve
        # any single symlink name: `!object \??` opens the DOS
        # namespace directory itself and lists its contents, so
        # X:'s presence or absence is read off the list instead
        # of a name lookup. SYSROOT is deleted (it proved
        # non-discriminating -- it reports not found in the same
        # shape as XDRIVE, so it adds zero information and costs
        # one probe slot). XDRIVE and TGTROOT stay. The RET
        # command drops its `!thread` (the entry `!thread`
        # already named the caller; r45/r46: all four RET hits'
        # `!thread` matched their entry process) -- the ~20
        # saved lines pay for the DOSDIR listing, so the entry
        # command's total output is no larger than round 47's.
        # The `bp /1` mechanism itself is untouched (same
        # address, same `? @rax` read, same `/1` semantics).
        # Round 49: DOSDIR is deleted, DEVMAP+DEVDIR (`dt
        # nt!_DEVICE_MAP ... DriveMap / DosDevicesDirectory`)
        # replace it (r49-diag/mechanism-note.md §2); the RET
        # slimming stays.
        Write-CleanKdInitScript -InitScriptPath $script:r48KdInit
        $init = Get-Content -LiteralPath $script:r48KdInit
        $init.Count | Should -Be 11
        $line = $init[6]
        $line | Should -Match 'bu nt!NtLoadKey'
        $line | Should -Match 'NTLOADKEY'
        $line | Should -Match 'NTLOADKEY XDRIVE'
        $line | Should -Match 'NTLOADKEY DEVMAP'
        $line | Should -Match 'NTLOADKEY DEVDIR'
        $line | Should -Not -Match 'NTLOADKEY DOSDIR'
        $line | Should -Not -Match 'NTLOADKEY SYSROOT'
        $line | Should -Not -Match 'SystemRoot'
        $line | Should -Match 'NTLOADKEY TGTROOT'
        $line.Contains('!object \\??\\X:') | Should -BeTrue
        $line.Contains('!object \\?? }') | Should -BeFalse
        $line | Should -Match 'poi\(@rcx\+0x08\)'
        $line | Should -Match '\.reload /user'
        $line | Should -Match 'bp /1 kernelbase\+0xb704d'
        $line | Should -Match 'NTLOADKEY RET'
        $line | Should -Match '\? @rax'
        # RET command: echo + `? @rax` + `g` only -- no
        # `!thread` (round 48 slimming, see above). The entry
        # `!thread` is still there (one occurrence: the entry
        # read, not the RET read).
        ([regex]::Matches($line, '!thread').Count) | Should -Be 1
        $line | Should -Not -Match 'NTLOADKEY RET.*!thread'
        $line | Should -Not -Match 'gu'
        $line | Should -Match '; g"$'
        # Order: the four probes before the reload, the reload
        # before the `bp`, the `bp` before the RET echo, the RET
        # echo before the `du` reads.
        # Round 50: probes reordered (DEVMAP first, XDRIVE last)
        # -- r50-diag/mechanism-note.md §2; the probe set is
        # unchanged, only the order moved.
        $line.IndexOf('NTLOADKEY DEVMAP') | Should -BeLessThan $line.IndexOf('NTLOADKEY DEVDIR')
        $line.IndexOf('NTLOADKEY DEVDIR') | Should -BeLessThan $line.IndexOf('NTLOADKEY TGTROOT')
        $line.IndexOf('NTLOADKEY TGTROOT') | Should -BeLessThan $line.IndexOf('NTLOADKEY XDRIVE')
        $line.IndexOf('NTLOADKEY XDRIVE') | Should -BeLessThan $line.IndexOf('.reload /user')
        $line.IndexOf('.reload /user') | Should -BeLessThan $line.IndexOf('bp /1 kernelbase')
        $line.IndexOf('bp /1 kernelbase') | Should -BeLessThan $line.IndexOf('NTLOADKEY RET')
        $line.IndexOf('NTLOADKEY RET') | Should -BeLessThan $line.IndexOf('du poi(poi(@rdx')
        # Exactly two escaped inner quotes (the RET command only);
        # the probes add no quotes.
        ([regex]::Matches($line, '\\"').Count) | Should -Be 2
        # `.catch` count: bp 1 + RET read 1 + path probes 4 +
        # `du` reads 2 = 8 (round 49: DEVMAP+DEVDIR replace
        # DOSDIR, probes 3 -> 4).
        ([regex]::Matches($line, '\.catch').Count) | Should -Be 8
        ($init -join "`n") | Should -Not -Match '\.if'
    }

    It 'mock stores the DOSDIR probe with single backslashes and the slim RET (round 48)' {
        # Round 48 (r48-diag/mechanism-note.md §2.1): the mock
        # converter models kd's C-style unescape, so the stored
        # entry line must carry the probes with SINGLE
        # backslashes (`\??\X:`, `\??`) -- the form the live
        # debugger will execute -- and the stored RET command
        # must carry no `!thread` (the slimming). Doubled
        # backslashes in the stored line would mean the unescape
        # model (or the source doubling) is wrong.
        $init = Join-Path $script:r48Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r48Work 'micpe-kd-r48ntloadkey.log'
        $proc = Start-R48MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $entry = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu nt!NtLoadKey ' })
            $entry.Count | Should -Be 1
            $entry[0] | Should -Match 'NTLOADKEY XDRIVE'
            $entry[0] | Should -Match 'NTLOADKEY DEVMAP'
            $entry[0] | Should -Match 'NTLOADKEY DEVDIR'
            $entry[0] | Should -Not -Match 'NTLOADKEY DOSDIR'
            $entry[0] | Should -Not -Match 'NTLOADKEY SYSROOT'
            $entry[0].Contains('!object \??\X:') | Should -BeTrue
            $entry[0].Contains('!object \\??\\X:') | Should -BeFalse
            $entry[0] | Should -Match 'dt nt!_DEVICE_MAP'
            $entry[0] | Should -Match 'poi\(@\$proc\+0x588\)'
            $entry[0] | Should -Match '0xfffffffffffffff0'
            $entry[0] | Should -Match 'DriveMap'
            $entry[0] | Should -Match 'DosDevicesDirectory'
            $entry[0] | Should -Match 'poi\(@rcx\+0x08\)'
            $entry[0] | Should -Match 'NTLOADKEY RET'
            $entry[0] | Should -Match 'bp /1 kernelbase\+0xb704d'
            $entry[0] | Should -Match 'kernelbase\+0xb704d "\.echo \*\*\* NTLOADKEY RET'
            $entry[0] | Should -Match '\.echo \*\*\* NTLOADKEY RET \*\*\*; \.catch \{ \? @rax \}; g"'
            $entry[0] | Should -Not -Match 'NTLOADKEY RET.*!thread'
            $entry[0] | Should -Not -Match '\\"'
            $entry[0] | Should -Not -Match 'gu'
            $ret = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu KernelBase' })
            $ret.Count | Should -Be 0
        }
        finally { Stop-R48MockKd -Proc $proc }
    }

    It 'DOSDIR listing does not break NTTERMINATE parsing (round 48)' {
        # Round 48 (r48-diag/mechanism-note.md §2.4): the new
        # `*** NTLOADKEY DOSDIR ***` marker matches no parser
        # branch, and the NTTERMINATE block scan breaks at any
        # `***` marker -- so a DOSDIR listing (directory header
        # + one line per entry, no `Evaluate expression:` /
        # `Owning Process` / `Image:` lines) sitting between two
        # NTTERMINATE blocks must leave both blocks intact. The
        # fixture lists C: and D: but no X: -- the (a1) shape.
        $parsed = ConvertFrom-CleanKdLog -Content @'
Connected to Windows 10 22621 x64 target at (Tue Dec  1 16:43:25.322 2026 (UTC + 0:00)), ptr64 TRUE
*** NTTERMINATE HIT ***
THREAD ffffa304a4ccf080  Cid 0228.022c  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4cce080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 0 = 00000000`00000000
*** NTLOADKEY ***
THREAD ffffa304a4d8c080  Cid 0278.027c  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4d90080       Image:         wininit.exe
*** NTLOADKEY XDRIVE ***
Object ??\X:  not found
*** NTLOADKEY DOSDIR ***
Object: ffffa304a4d90080  Type: (fffff8002eaf952f) Directory
    ObjectHeader: ffffa304a4d90050
    HandleCount: 1  PointerCount: 1
    Directory Object: ffffa304a4d90100  Name: ??
Object: ffffa304a4d90110  Type: (fffff8002eaf952f) SymbolicLink
    Directory Object: ffffa304a4d90100  Name: C:
Object: ffffa304a4d90120  Type: (fffff8002eaf952f) SymbolicLink
    Directory Object: ffffa304a4d90100  Name: D:
*** NTLOADKEY TGTROOT ***
Evaluate expression: 184 = 00000000`000000b8
*** NTLOADKEY RET ***
Evaluate expression: 3221225530 = 00000000`c000003a
*** NTTERMINATE HIT ***
THREAD ffffa304a4d8c080  Cid 0320.0324  Teb: 000000972f90b000 Win32Thread: 0000000000000000 RUNNING on processor 0
Owning Process            ffffa304a4d90080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 203 = 00000000`000000cb
'@
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 2
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'smss.exe'
        $parsed.NtTerminateBlocks[0].ExitCode32 | Should -Be 0
        $parsed.NtTerminateBlocks[1].Process | Should -Be 'lsass.exe'
        $parsed.NtTerminateBlocks[1].ExitCode32 | Should -Be 3221225473
        $parsed.NtTerminateBlocks[1].LastErrorValue | Should -Be 203
        $parsed.LastErrorValue | Should -Be 203
        $parsed.LastErrorSource | Should -Be 'ntterminate'
        $parsed.LsaErrorRecorded | Should -BeFalse
    }

    It 'grace wait skips at once when the transport is already lost (round 48)' {
        # Round 48 (r48-diag/mechanism-note.md §5.1): r47's
        # log truncated at the lsass NTLOADKEY entry and the
        # 120 s wait that followed waited on a dead log. When
        # kd.exe's transport-lost line is already in the log,
        # the wait must return at once with one explicit skip
        # line instead of burning the timeout -- and it must
        # return fast (the stopwatch proves no waiting).
        $log = Join-Path $script:r48Work 'evidence-transport-lost.log'
        @('Connected to Windows 10 22621 x64 target',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f754080', '    SessionId: 0  Cid: 022c    Peb: 5e17072000  ParentCid: 01ac', '    DirBase: 1114b9000  ObjectTable: ffff9f0bfcafe200  HandleCount:  41.', '    Image: smss.exe',
          '*** NTLOADKEY XDRIVE ***',
          '... Retry sending the same data packet for 64 times.',
          'The transport connection between host kernel debugger and target Windows seems lost.',
          'please try resync with target, recycle the host debugger, or reboot the target Windows.') | Set-Content -LiteralPath $log
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $out = Wait-CleanKdLsassExit -KdLogPath $log -TimeoutSec 10 -PollIntervalSec 1 6>&1
        $sw.Stop()
        $result = @($out | Where-Object { $_ -is [bool] })
        $result.Count | Should -Be 1
        $result[0] | Should -BeFalse
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 5
        ($out -join "`n") | Should -Match 'KD evidence grace wait skipped: transport already lost in micpe-kd.log'
        ($out -join "`n") | Should -Not -Match 'KD evidence grace wait: no lsass exit in micpe-kd.log yet'
    }

    It 'grace wait aborts mid-wait when the transport dies (round 48)' {
        # Round 48 (r48-diag/mechanism-note.md §5.1): the
        # transport can also die DURING the wait -- each poll
        # re-checks the log, so the wait returns false as soon
        # as the lost line lands instead of burning the full
        # timeout. Background job appends the lost line 2 s in
        # (same pattern as the round 45 mid-wait test); the
        # stopwatch proves the early return.
        $log = Join-Path $script:r48Work 'evidence-transport-midwait.log'
        @('Connected to Windows 10 22621 x64 target',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f754080', '    SessionId: 0  Cid: 022c    Peb: 5e17072000  ParentCid: 01ac', '    DirBase: 1114b9000  ObjectTable: ffff9f0bfcafe200  HandleCount:  41.', '    Image: smss.exe') | Set-Content -LiteralPath $log
        $job = Start-Job -ScriptBlock { param($p) Start-Sleep -Seconds 2; Add-Content -LiteralPath $p -Value @('... Retry sending the same data packet for 64 times.', 'The transport connection between host kernel debugger and target Windows seems lost.') } -ArgumentList $log
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $out = Wait-CleanKdLsassExit -KdLogPath $log -TimeoutSec 10 -PollIntervalSec 1 6>&1
            $sw.Stop()
            $result = @($out | Where-Object { $_ -is [bool] })
            $result.Count | Should -Be 1
            $result[0] | Should -BeFalse
            $sw.Elapsed.TotalSeconds | Should -BeLessThan 8
            ($out -join "`n") | Should -Match 'KD evidence grace wait aborted: transport lost during the wait'
        }
        finally {
            $null = Wait-Job -Job $job -Timeout 10 -ErrorAction SilentlyContinue
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
    }

    It 'grace wait still returns true when the lsass exit already landed despite a lost transport (round 48)' {
        # Round 48 (r48-diag/mechanism-note.md §5.1): the
        # lsass exit and the shutdown hit win over the
        # transport check -- evidence already in the log means
        # the wait's job is done, so a log holding both the
        # lsass exit AND the lost line returns true at once.
        # (The return value is discarded by the caller, but
        # the function's documented contract is "true as soon
        # as the exit lands".)
        $log = Join-Path $script:r48Work 'evidence-exit-then-lost.log'
        @('Connected to Windows 10 22621 x64 target',
          '*** PROCESS EXIT ***', 'PROCESS ffff8706f6f8c080', '    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278', '    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.', '    Image: lsass.exe',
          'The transport connection between host kernel debugger and target Windows seems lost.') | Set-Content -LiteralPath $log
        Wait-CleanKdLsassExit -KdLogPath $log -TimeoutSec 5 -PollIntervalSec 1 | Should -BeTrue
    }

    It 'verdict names the lsass exit as not captured when the dead process is smss (round 48)' {
        # Round 48 (r48-diag/mechanism-note.md §5.2): r47's
        # verdict read smss/winlogon only because the
        # transport died at the lsass NTLOADKEY entry and the
        # lsass exit never reached the log. The evidence string
        # must now say so explicitly whenever the dead process
        # is not lsass and no NTTERMINATE block captured an
        # lsass exit at all. The fixture mirrors r47: two
        # smss NTTERMINATE hits (exit 0) and a final PROCESS
        # EXIT block whose killer is winlogon.
        $parsed = ConvertFrom-CleanKdLog -Content @'
Connected to Windows 10 22621 x64 target at (Tue Dec  1 22:14:40.227 2026 (UTC + 0:00)), ptr64 TRUE
*** NTTERMINATE HIT ***
THREAD ffffa304a4ccf080  Cid 0224.0228  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4cce080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 0 = 00000000`00000000
*** NTTERMINATE HIT ***
THREAD ffffa304a4ccf080  Cid 0274.0278  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4cce080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 0 = 00000000`00000000
*** PROCESS EXIT ***
THREAD ffffa304a4ccf080  Cid 0274.0278  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4cce080       Image:         winlogon.exe
PROCESS ffffa304a4cce080
    SessionId: 1  Cid: 0274    Peb: fe31486000  ParentCid: 01ac
    Image: smss.exe
'@
        $parsed.DeadProcess | Should -Be 'smss.exe'
        $parsed.DeadProcessKiller | Should -Be 'winlogon.exe'
        $evidence = Get-CleanKdVerdictEvidence -KdShutdown $parsed
        $evidence | Should -Match 'dead process \(last exit before shutdown\): smss.exe'
        $evidence | Should -Match 'terminated by winlogon.exe'
        $evidence | Should -Match 'lsass exit not captured in kd.log'
    }

    It 'verdict does not add the lsass annotation when lsass is the dead process (round 48)' {
        # The r45/r46 shape: the last NTTERMINATE block is an
        # lsass self-termination, so the dead process is
        # lsass.exe and there is nothing to annotate.
        $parsed = ConvertFrom-CleanKdLog -Content @'
Connected to Windows 10 22621 x64 target at (Tue Dec  1 16:43:25.322 2026 (UTC + 0:00)), ptr64 TRUE
*** NTTERMINATE HIT ***
THREAD ffffa304a4ccf080  Cid 0228.022c  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4cce080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 0 = 00000000`00000000
*** NTTERMINATE HIT ***
THREAD ffffa304a4d8c080  Cid 0320.0324  Teb: 000000972f90b000 Win32Thread: 0000000000000000 RUNNING on processor 0
Owning Process            ffffa304a4d90080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 203 = 00000000`000000cb
'@
        $parsed.DeadProcess | Should -Be 'lsass.exe'
        $evidence = Get-CleanKdVerdictEvidence -KdShutdown $parsed
        $evidence | Should -Match 'dead process \(last exit before shutdown\): lsass.exe'
        $evidence | Should -Not -Match 'lsass exit not captured'
    }

    It 'verdict annotation stays out when nothing was recorded (round 48)' {
        $parsed = ConvertFrom-CleanKdLog -Content 'Connected to Windows 10 22621 x64 target at (Sat Nov 28 19:47:11.855 2026 (UTC + 0:00)), ptr64 TRUE' -Transport 'kdnet'
        $evidence = Get-CleanKdVerdictEvidence -KdShutdown $parsed
        $evidence | Should -Be ''
    }
}

Describe 'Round 49 seed (rerun 48) DeviceMap drive-letter probe for (a1)' {
    BeforeAll {
        # Same dot-source pattern as the round 44/46/47/48 blocks.
        $script:r49Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r49-$(Get-Random)"
        $script:r49Share = Join-Path $script:r49Dir 'share'
        New-Item -ItemType Directory -Path $script:r49Share -Force | Out-Null
        $script:r49Iso = Join-Path $script:r49Dir 'test.iso'
        New-Item -ItemType File -Path $script:r49Iso -Force | Out-Null
        $script:r49Work = Join-Path $script:r49Dir 'work'
        New-Item -ItemType Directory -Path $script:r49Work -Force | Out-Null
        $script:r49Code = Join-Path $script:r49Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r49Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r49Iso -OvmfPath $script:r49Code -WorkDir $script:r49Work
        $script:r49Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r49KdInit = Join-Path $script:r49Work 'kd-init.txt'
        $script:r49MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r49Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R49MockKd {
            # Same launcher as the round 44/46/47/48 blocks.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r49Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r49MockProcs.Add($proc)
            return $proc
        }

        function Stop-R49MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }
    }

    AfterAll {
        foreach ($p in $script:r49MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r49Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'entry line reads the DeviceMap instead of listing the DOS directory (round 49)' {
        # Round 49 (r49-diag/mechanism-note.md §0-§2): r48's
        # DOSDIR probe failed as a method -- `!object \??`
        # cannot resolve even the `\??` directory object itself
        # at the NtLoadKey entry, so another `!object` path
        # probe would repeat the same failure in a new shape.
        # The new probes do not resolve any path: they read the
        # calling process's DeviceMap structure with `dt`
        # (field-selected, one line each). DEVMAP reads DriveMap
        # (bit 23 = X: assigned; X is drive letter 23, A=0);
        # DEVDIR reads DosDevicesDirectory (the directory object
        # address, or 0). The DeviceMap address comes from the
        # EPROCESS: `poi(@$proc+0x588)` is the EX_FAST_REF value
        # (_EPROCESS.DeviceMap = 0x588, verified offline from
        # the target kernel's ntkrnlmp.pdb, GUID
        # 4738AC02284CCC451E86A727E513D1131; the PDB's
        # _KTHREAD.Teb = 0xF0 matches round 30's live-verified
        # offset, so the layout is trusted), masked with
        # `& 0xfffffffffffffff0` to clear the low RefCnt bits
        # (PDB bitfield bits 0..3). DOSDIR is deleted; XDRIVE
        # stays (the direct read, for the DriveMap对照) and
        # TGTROOT stays ((c) re-check). The RET command is
        # untouched. No `.if` anywhere (the init-script tests
        # forbid it -- a breakpoint command that fails to parse
        # would swallow `g` and freeze the guest, round 29);
        # probe splitting (round 47 §十二 suggestion 2) is
        # NOT done this round for exactly that reason -- see
        # the mechanism note §5.2.
        Write-CleanKdInitScript -InitScriptPath $script:r49KdInit
        $init = Get-Content -LiteralPath $script:r49KdInit
        $init.Count | Should -Be 11
        $line = $init[6]
        $line | Should -Match 'bu nt!NtLoadKey'
        $line | Should -Match 'NTLOADKEY'
        $line | Should -Match 'NTLOADKEY XDRIVE'
        $line | Should -Match 'NTLOADKEY DEVMAP'
        $line | Should -Match 'NTLOADKEY DEVDIR'
        $line | Should -Not -Match 'NTLOADKEY DOSDIR'
        $line | Should -Not -Match 'NTLOADKEY SYSROOT'
        $line | Should -Not -Match 'SystemRoot'
        $line | Should -Match 'NTLOADKEY TGTROOT'
        $line.Contains('!object \\??\\X:') | Should -BeTrue
        $line.Contains('!object \\?? }') | Should -BeFalse
        $line | Should -Match 'dt nt!_DEVICE_MAP'
        $line | Should -Match 'poi\(@\$proc\+0x588\)'
        $line | Should -Match '0xfffffffffffffff0'
        $line | Should -Match 'DriveMap'
        $line | Should -Match 'DosDevicesDirectory'
        $line | Should -Match 'poi\(@rcx\+0x08\)'
        $line | Should -Match '\.reload /user'
        $line | Should -Match 'bp /1 kernelbase\+0xb704d'
        $line | Should -Match 'NTLOADKEY RET'
        $line | Should -Match '\? @rax'
        # RET command: echo + `? @rax` + `g` only -- no
        # `!thread` (round 48 slimming, kept). The entry
        # `!thread` is still there (one occurrence: the entry
        # read, not the RET read).
        ([regex]::Matches($line, '!thread').Count) | Should -Be 1
        $line | Should -Not -Match 'NTLOADKEY RET.*!thread'
        $line | Should -Not -Match 'gu'
        $line | Should -Match '; g"$'
        # Order: the four probes before the reload, the reload
        # before the `bp`, the `bp` before the RET echo, the RET
        # echo before the `du` reads.
        # Round 50: probes reordered (DEVMAP first, XDRIVE last)
        # -- r50-diag/mechanism-note.md §2; the probe set is
        # unchanged, only the order moved.
        $line.IndexOf('NTLOADKEY DEVMAP') | Should -BeLessThan $line.IndexOf('NTLOADKEY DEVDIR')
        $line.IndexOf('NTLOADKEY DEVDIR') | Should -BeLessThan $line.IndexOf('NTLOADKEY TGTROOT')
        $line.IndexOf('NTLOADKEY TGTROOT') | Should -BeLessThan $line.IndexOf('NTLOADKEY XDRIVE')
        $line.IndexOf('NTLOADKEY XDRIVE') | Should -BeLessThan $line.IndexOf('.reload /user')
        $line.IndexOf('.reload /user') | Should -BeLessThan $line.IndexOf('bp /1 kernelbase')
        $line.IndexOf('bp /1 kernelbase') | Should -BeLessThan $line.IndexOf('NTLOADKEY RET')
        $line.IndexOf('NTLOADKEY RET') | Should -BeLessThan $line.IndexOf('du poi(poi(@rdx')
        # Exactly two escaped inner quotes (the RET command only);
        # the probes add no quotes.
        ([regex]::Matches($line, '\\"').Count) | Should -Be 2
        # `.catch` count: bp 1 + RET read 1 + path probes 4 +
        # `du` reads 2 = 8 (round 48 was 7: probes were 3).
        ([regex]::Matches($line, '\.catch').Count) | Should -Be 8
        ($init -join "`n") | Should -Not -Match '\.if'
    }

    It 'mock stores the DeviceMap probes verbatim and the slim RET (round 49)' {
        # Round 49 (r49-diag/mechanism-note.md §2.3): the mock
        # converter models kd's C-style unescape, so the stored
        # entry line must carry the `dt` probes verbatim (no
        # backslashes in them at all -- nothing to double) and
        # the stored RET command must carry no `!thread` (the
        # round 48 slimming). The MASM mask expression must
        # survive the round trip intact: a dropped `&` or
        # parenthesis would mean the stored command no longer
        # computes the DeviceMap address.
        $init = Join-Path $script:r49Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r49Work 'micpe-kd-r49ntloadkey.log'
        $proc = Start-R49MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $entry = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu nt!NtLoadKey ' })
            $entry.Count | Should -Be 1
            $entry[0] | Should -Match 'NTLOADKEY XDRIVE'
            $entry[0] | Should -Match 'NTLOADKEY DEVMAP'
            $entry[0] | Should -Match 'NTLOADKEY DEVDIR'
            $entry[0] | Should -Not -Match 'NTLOADKEY DOSDIR'
            $entry[0] | Should -Not -Match 'NTLOADKEY SYSROOT'
            $entry[0].Contains('!object \??\X:') | Should -BeTrue
            $entry[0].Contains('!object \\??\\X:') | Should -BeFalse
            $entry[0] | Should -Match 'dt nt!_DEVICE_MAP'
            $entry[0] | Should -Match 'poi\(@\$proc\+0x588\)'
            $entry[0] | Should -Match '0xfffffffffffffff0'
            $entry[0] | Should -Match 'DriveMap'
            $entry[0] | Should -Match 'DosDevicesDirectory'
            $entry[0] | Should -Match 'poi\(@rcx\+0x08\)'
            $entry[0] | Should -Match 'NTLOADKEY RET'
            $entry[0] | Should -Match 'bp /1 kernelbase\+0xb704d'
            $entry[0] | Should -Match 'kernelbase\+0xb704d "\.echo \*\*\* NTLOADKEY RET'
            $entry[0] | Should -Match '\.echo \*\*\* NTLOADKEY RET \*\*\*; \.catch \{ \? @rax \}; g"'
            $entry[0] | Should -Not -Match 'NTLOADKEY RET.*!thread'
            $entry[0] | Should -Not -Match '\\"'
            $entry[0] | Should -Not -Match 'gu'
            $ret = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu KernelBase' })
            $ret.Count | Should -Be 0
        }
        finally { Stop-R49MockKd -Proc $proc }
    }

    It 'DeviceMap dt output does not break NTTERMINATE parsing (round 49)' {
        # Round 49 (r49-diag/mechanism-note.md §2.4): the new
        # `*** NTLOADKEY DEVMAP ***` / `*** NTLOADKEY DEVDIR ***`
        # markers match no parser branch, and the NTTERMINATE
        # block scan breaks at any `***` marker -- so a DeviceMap
        # probe block (two one-line `dt` field reads, no
        # `Evaluate expression:` / `Owning Process` / `Image:`
        # lines) sitting between two NTTERMINATE blocks must
        # leave both blocks intact. The fixture has DriveMap
        # 0x800000 (bit 23 set -- X: assigned, the (a1)-收回
        # shape) and a nonzero DosDevicesDirectory.
        $parsed = ConvertFrom-CleanKdLog -Content @'
Connected to Windows 10 22621 x64 target at (Tue Dec  1 16:43:25.322 2026 (UTC + 0:00)), ptr64 TRUE
*** NTTERMINATE HIT ***
THREAD ffffa304a4ccf080  Cid 0228.022c  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4cce080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 0 = 00000000`00000000
*** NTLOADKEY ***
THREAD ffffa304a4d8c080  Cid 0278.027c  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4d90080       Image:         wininit.exe
*** NTLOADKEY DEVMAP ***
   +0x100 DriveMap       : 0x800000
*** NTLOADKEY DEVDIR ***
   +0x000 DosDevicesDirectory : 0xffff980e8fc07210
*** NTLOADKEY TGTROOT ***
Evaluate expression: 184 = 00000000`000000b8
*** NTLOADKEY XDRIVE ***
Object ??\X:  not found
*** NTLOADKEY RET ***
Evaluate expression: 3221225530 = 00000000`c000003a
*** NTTERMINATE HIT ***
THREAD ffffa304a4d8c080  Cid 0320.0324  Teb: 000000972f90b000 Win32Thread: 0000000000000000 RUNNING on processor 0
Owning Process            ffffa304a4d90080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 203 = 00000000`000000cb
'@
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 2
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'smss.exe'
        $parsed.NtTerminateBlocks[0].ExitCode32 | Should -Be 0
        $parsed.NtTerminateBlocks[1].Process | Should -Be 'lsass.exe'
        $parsed.NtTerminateBlocks[1].ExitCode32 | Should -Be 3221225473
        $parsed.NtTerminateBlocks[1].LastErrorValue | Should -Be 203
        $parsed.LastErrorValue | Should -Be 203
        $parsed.LastErrorSource | Should -Be 'ntterminate'
        $parsed.LsaErrorRecorded | Should -BeFalse
    }

    It 'stale log is detected when it has not grown (round 49)' {
        # Round 49 (r49-diag/mechanism-note.md §5.1): the
        # transport-lost line lags the debugger state (round
        # 48: block-buffered `-logo` output, ~3 min late), so
        # the grace wait needs a signal that does not depend
        # on that line landing: file growth. A log whose size
        # and LastWriteTime are unchanged since a baseline taken
        # more than StaleAfterSec ago is stale -- no new
        # evidence is arriving. A missing log is never stale
        # (the caller returns false on a missing log anyway).
        $log = Join-Path $script:r49Work 'evidence-stale.log'
        @('Connected to Windows 10 22621 x64 target',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f754080', '    SessionId: 0  Cid: 022c    Peb: 5e17072000  ParentCid: 01ac', '    DirBase: 1114b9000  ObjectTable: ffff9f0bfcafe200  HandleCount:  41.', '    Image: smss.exe') | Set-Content -LiteralPath $log
        $item = Get-Item -LiteralPath $log
        $item.LastWriteTime = (Get-Date).AddSeconds(-120)
        $baseline = Get-Item -LiteralPath $log
        Test-CleanKdLogStale -KdLogPath $log -BaselineLength $baseline.Length -BaselineLastWriteTime $baseline.LastWriteTime -Since (Get-Date).AddSeconds(-120) -StaleAfterSec 90 | Should -BeTrue
        Test-CleanKdLogStale -KdLogPath (Join-Path $script:r49Work 'no-such-log.log') -BaselineLength 0 -BaselineLastWriteTime (Get-Date) -Since (Get-Date) -StaleAfterSec 90 | Should -BeFalse
    }

    It 'stale log is not reported when the log grew or is fresh (round 49)' {
        # Round 49: growth (size or LastWriteTime changed since
        # the baseline) resets the stale clock, and a log that
        # has not been still for StaleAfterSec yet is not stale
        # -- otherwise a live transport whose lsass exit is
        # about to land (round 44: 40-60 s after the gate) would
        # be cut off.
        $log = Join-Path $script:r49Work 'evidence-fresh.log'
        @('Connected to Windows 10 22621 x64 target',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f754080', '    SessionId: 0  Cid: 022c    Peb: 5e17072000  ParentCid: 01ac', '    DirBase: 1114b9000  ObjectTable: ffff9f0bfcafe200  HandleCount:  41.', '    Image: smss.exe') | Set-Content -LiteralPath $log
        $baseline = Get-Item -LiteralPath $log
        # Fresh: baseline just taken, nothing is stale yet.
        Test-CleanKdLogStale -KdLogPath $log -BaselineLength $baseline.Length -BaselineLastWriteTime $baseline.LastWriteTime -Since (Get-Date) -StaleAfterSec 90 | Should -BeFalse
        # Grew: one line appended, size and mtime both moved.
        Add-Content -LiteralPath $log -Value '*** NTLOADKEY XDRIVE ***'
        Test-CleanKdLogStale -KdLogPath $log -BaselineLength $baseline.Length -BaselineLastWriteTime $baseline.LastWriteTime -Since (Get-Date).AddSeconds(-120) -StaleAfterSec 90 | Should -BeFalse
        # mtime moved but size did not: still not stale -- any
        # write resets the clock, even without growth. Rewind
        # the mtime 120 s, take the baseline, then touch the
        # file with identical bytes (mtime returns to now).
        $old = Get-Item -LiteralPath $log
        $old.LastWriteTime = (Get-Date).AddSeconds(-120)
        $baselineOld = Get-Item -LiteralPath $log
        [System.IO.File]::WriteAllText($log, (Get-Content -LiteralPath $log -Raw))
        Test-CleanKdLogStale -KdLogPath $log -BaselineLength $baselineOld.Length -BaselineLastWriteTime $baselineOld.LastWriteTime -Since (Get-Date).AddSeconds(-120) -StaleAfterSec 90 | Should -BeFalse
    }

    It 'grace wait aborts when the log stops growing (round 49)' {
        # Round 49 (r49-diag/mechanism-note.md §5.1): the
        # round 48 shape -- transport dead in the lsass hit,
        # the lost line still buffered, the wait triggered --
        # must abort on staleness instead of running out the
        # timeout. No background writer touches the log, so
        # after StaleAfterSec the wait returns false with one
        # explicit stale line; the stopwatch proves the early
        # return. The lost-line abort message must NOT appear
        # (the lost line never lands in this fixture).
        $log = Join-Path $script:r49Work 'evidence-stale-wait.log'
        @('Connected to Windows 10 22621 x64 target',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f754080', '    SessionId: 0  Cid: 022c    Peb: 5e17072000  ParentCid: 01ac', '    DirBase: 1114b9000  ObjectTable: ffff9f0bfcafe200  HandleCount:  41.', '    Image: smss.exe') | Set-Content -LiteralPath $log
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $out = Wait-CleanKdLsassExit -KdLogPath $log -TimeoutSec 30 -PollIntervalSec 1 -StaleAfterSec 3 6>&1
        $sw.Stop()
        $result = @($out | Where-Object { $_ -is [bool] })
        $result.Count | Should -Be 1
        $result[0] | Should -BeFalse
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 10
        ($out -join "`n") | Should -Match 'KD evidence grace wait aborted: micpe-kd.log has not grown for 3s'
        ($out -join "`n") | Should -Not -Match 'transport lost during the wait'
        ($out -join "`n") | Should -Match 'KD evidence grace wait: no lsass exit in micpe-kd.log yet'
    }

    It 'grace wait does not abort on staleness while the log keeps growing (round 49)' {
        # Round 49: growth resets the stale clock, so a live
        # transport whose log keeps gaining lines must run the
        # wait out (here to the timeout -- the appended lines
        # are heartbeats, not an lsass exit). Background job
        # appends one line per second; StaleAfterSec is 3, so
        # without the reset the wait would abort at ~3 s.
        $log = Join-Path $script:r49Work 'evidence-growing-wait.log'
        @('Connected to Windows 10 22621 x64 target',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f754080', '    SessionId: 0  Cid: 022c    Peb: 5e17072000  ParentCid: 01ac', '    DirBase: 1114b9000  ObjectTable: ffff9f0bfcafe200  HandleCount:  41.', '    Image: smss.exe') | Set-Content -LiteralPath $log
        $job = Start-Job -ScriptBlock { param($p) for ($i = 0; $i -lt 8; $i++) { Start-Sleep -Seconds 1; Add-Content -LiteralPath $p -Value 'heartbeat' } } -ArgumentList $log
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $out = Wait-CleanKdLsassExit -KdLogPath $log -TimeoutSec 6 -PollIntervalSec 1 -StaleAfterSec 3 6>&1
            $sw.Stop()
            $result = @($out | Where-Object { $_ -is [bool] })
            $result.Count | Should -Be 1
            $result[0] | Should -BeFalse
            $sw.Elapsed.TotalSeconds | Should -BeGreaterThan 5
            ($out -join "`n") | Should -Not -Match 'has not grown'
        }
        finally {
            $null = Wait-Job -Job $job -Timeout 10 -ErrorAction SilentlyContinue
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
    }

    It 'grace wait still returns true when the lsass exit already landed despite a stale log (round 49)' {
        # Round 49: the lsass exit wins over every transport
        # check, including the new staleness check -- evidence
        # already in the log means the wait's job is done. The
        # fixture log is old (LastWriteTime 120 s ago) and the
        # stale threshold is 1 s, so a misordered check would
        # abort instead of returning true.
        $log = Join-Path $script:r49Work 'evidence-exit-stale.log'
        @('Connected to Windows 10 22621 x64 target',
          '*** PROCESS EXIT ***', 'PROCESS ffffd1085f754080', '    SessionId: 0  Cid: 0318    Peb: c7812e6000  ParentCid: 0278', '    DirBase: 114aa0000  ObjectTable: ffffa7072e3f04c0  HandleCount:  85.', '    Image: lsass.exe') | Set-Content -LiteralPath $log
        (Get-Item -LiteralPath $log).LastWriteTime = (Get-Date).AddSeconds(-120)
        Wait-CleanKdLsassExit -KdLogPath $log -TimeoutSec 5 -PollIntervalSec 1 -StaleAfterSec 1 | Should -BeTrue
    }
}

Describe 'Round 50 seed (rerun 49) probe reorder for the transport death + control serial-port retry' {
    BeforeAll {
        # Same dot-source pattern as the round 44/46/47/48/49 blocks.
        $script:r50Dir = Join-Path ([System.IO.Path]::GetTempPath()) "clean-r50-$(Get-Random)"
        $script:r50Share = Join-Path $script:r50Dir 'share'
        New-Item -ItemType Directory -Path $script:r50Share -Force | Out-Null
        $script:r50Iso = Join-Path $script:r50Dir 'test.iso'
        New-Item -ItemType File -Path $script:r50Iso -Force | Out-Null
        $script:r50Work = Join-Path $script:r50Dir 'work'
        New-Item -ItemType Directory -Path $script:r50Work -Force | Out-Null

        # Round 23 pattern: loopback TCP from PowerShell is blocked in
        # this sandbox (the connect "succeeds" but AcceptTcpClient
        # never returns -- sandbox other_tcp policy), so a test that
        # needs a live monitor handshake must skip here and run on
        # the CI Windows runner. The probe is the round 23 one.
        function Test-CleanLoopbackTcp {
            $port = 45200 + (Get-Random -Maximum 2000)
            $listener = $null
            $client = $null
            $serverSide = $null
            try {
                $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $port)
                $listener.Start()
                $acceptTask = $listener.AcceptTcpClientAsync()
                $client = [System.Net.Sockets.TcpClient]::new()
                try { $client.Connect('127.0.0.1', $port) } catch { return $false }
                if (-not $acceptTask.Wait(2000)) { return $false }
                $serverSide = $acceptTask.Result
                $writer = [System.IO.StreamWriter]::new($serverSide.GetStream())
                $writer.AutoFlush = $true
                $writer.Write('ping')
                $client.GetStream().ReadTimeout = 2000
                $buf = [byte[]]::new(16)
                $n = $client.GetStream().Read($buf, 0, $buf.Length)
                if ($n -le 0) { return $false }
                return ([System.Text.Encoding]::ASCII.GetString($buf, 0, $n) -eq 'ping')
            }
            catch {
                return $false
            }
            finally {
                if ($serverSide) { $serverSide.Dispose() }
                if ($client) { $client.Dispose() }
                if ($listener) { $listener.Stop() }
            }
        }
        $script:r50Code = Join-Path $script:r50Share 'edk2-x86_64-code.fd'
        [System.IO.File]::WriteAllBytes($script:r50Code, (New-Object byte[] 3653632))
        . "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -ParseOnly -IsoPath $script:r50Iso -OvmfPath $script:r50Code -WorkDir $script:r50Work
        $script:r50Verify = Get-Content -LiteralPath "$PSScriptRoot/../src/ci/Invoke-CleanQemuVerify.ps1" -Raw
        $script:r50KdInit = Join-Path $script:r50Work 'kd-init.txt'
        $script:r50MockProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        $script:r50Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Start-R50MockKd {
            # Same launcher as the round 44/46/47/48/49 blocks.
            param([string] $KdLogPath, [string] $InitPath, [string[]] $ExtraArgs)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:r50Pwsh
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add((Join-Path $PSScriptRoot 'MockKd.ps1'))
            $psi.ArgumentList.Add('-k')
            $psi.ArgumentList.Add('net:port=50002,key=1.2.3.4')
            $psi.ArgumentList.Add('-y')
            $psi.ArgumentList.Add('SRV*C:\\fake-symbols')
            $psi.ArgumentList.Add('-logo')
            $psi.ArgumentList.Add($KdLogPath)
            $psi.ArgumentList.Add('-c')
            $psi.ArgumentList.Add(('$$>' + $InitPath))
            foreach ($a in $ExtraArgs) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            $null = $proc.Start()
            $null = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            $script:r50MockProcs.Add($proc)
            return $proc
        }

        function Stop-R50MockKd {
            param([System.Diagnostics.Process] $Proc)
            if ($null -eq $Proc) { return }
            try { $Proc.StandardInput.Close() } catch {}
            if (-not $Proc.WaitForExit(5000)) {
                try { $Proc.Kill() } catch {}
                $null = $Proc.WaitForExit(5000)
            }
            try { $Proc.Dispose() } catch {}
        }

        function Get-R50FreeTcpPort {
            # A free loopback TCP port for the fake monitor / serial
            # pre-flight (same port-0 pattern as the round 43 UDP test).
            $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $probe.Start()
            try { return $probe.LocalEndpoint.Port }
            finally { try { $probe.Stop() } catch {} }
        }

        function New-R50FakeQemu {
            # Fake QEMU (a pwsh script, so it runs on Linux and on the
            # Windows runner alike): counts its invocations in the
            # marker file. 'die-bind' dies at once with the exact
            # r49 serial bind failure on stderr; 'die-other' dies at
            # once with a non-port error; 'die-bind-then-serve' dies
            # on the first invocation and serves the monitor on the
            # next ones (TcpListener on the monitor port: reads one
            # command line, answers 'VM status: running' + the
            # '(qemu)' prompt, and holds the connection open past
            # the client's read timeout so the trailing WriteLine
            # succeeds -- the real monitor never closes the
            # connection after answering).
            $fake = Join-Path $script:r50Work 'fake-qemu.ps1'
            [System.IO.File]::WriteAllText($fake, @'
param([string] $MarkerPath, [string] $MonitorPort, [string] $Mode = 'die-bind-then-serve')
Add-Content -LiteralPath $MarkerPath -Value 'invocation'
$invocations = @(Get-Content -LiteralPath $MarkerPath).Count
if ($Mode -eq 'die-other') {
    [Console]::Error.WriteLine('qemu-system-x86_64.exe: could not load PC BIOS: bios-256k.bin not found')
    exit 1
}
if ($Mode -eq 'die-bind' -or ($Mode -eq 'die-bind-then-serve' -and $invocations -eq 1)) {
    [Console]::Error.WriteLine('qemu-system-x86_64.exe: -serial tcp:127.0.0.1:50001,server,nowait: Failed to bind socket: Input/output error')
    [Console]::Error.WriteLine("qemu-system-x86_64.exe: -serial tcp:127.0.0.1:50001,server,nowait: could not connect serial device to character backend 'tcp:127.0.0.1:50001,server,nowait'")
    exit 1
}
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, [int]$MonitorPort)
$listener.Start()
try {
    while ($true) {
        $client = $listener.AcceptTcpClient()
        try {
            $stream = $client.GetStream()
            $reader = [System.IO.StreamReader]::new($stream)
            $writer = [System.IO.StreamWriter]::new($stream)
            $writer.AutoFlush = $true
            $null = $reader.ReadLine()
            $writer.WriteLine('VM status: running')
            $writer.WriteLine('(qemu)')
            Start-Sleep -Seconds 5
        }
        catch {}
        finally { try { $client.Close() } catch {} }
    }
}
finally { try { $listener.Stop() } catch {} }
'@)
            return $fake
        }
    }

    AfterAll {
        foreach ($p in $script:r50MockProcs) {
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            try { $p.Dispose() } catch {}
        }
        Remove-Item -LiteralPath $script:r50Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'entry line reorders the probes: DeviceMap first, XDRIVE last (round 50)' {
        # Round 50 (r50-diag/mechanism-note.md §2): r49 died in the
        # FIRST probe (wininit XDRIVE), so the (a1) answer -- the
        # DeviceMap reads -- sat behind the suspected killer and
        # never printed. The probe SET is unchanged (same four
        # probes, same output volume, same .catch count): only the
        # ORDER changes, so the experiment isolates the command,
        # not the volume. DEVMAP+DEVDIR move to first place (right
        # after `!thread`), TGTROOT stays third, XDRIVE moves to
        # last among the probes (after TGTROOT, before
        # `.reload /user`). XDRIVE is NOT deleted this round:
        # deleting it would conflate "removed `!object`" with
        # "shortened the command" and destroy the attribution --
        # if the death follows `!object` to its new last place,
        # that is the evidence; if it follows the first position
        # instead, `!object` is exonerated. Probe splitting
        # (`.if` / dual breakpoint) is NOT done this round: `.if`
        # cannot be validated locally (MockKd never executes
        # breakpoint command strings) and the reorder already
        # banks the (a1) answer before the suspected killer runs
        # (r49 §5.2 reasons still hold).
        Write-CleanKdInitScript -InitScriptPath $script:r50KdInit
        $init = Get-Content -LiteralPath $script:r50KdInit
        $init.Count | Should -Be 11
        $line = $init[6]
        $line | Should -Match 'bu nt!NtLoadKey'
        $line | Should -Match 'NTLOADKEY'
        $line | Should -Match 'NTLOADKEY XDRIVE'
        $line | Should -Match 'NTLOADKEY DEVMAP'
        $line | Should -Match 'NTLOADKEY DEVDIR'
        $line | Should -Not -Match 'NTLOADKEY DOSDIR'
        $line | Should -Not -Match 'NTLOADKEY SYSROOT'
        $line | Should -Match 'NTLOADKEY TGTROOT'
        $line.Contains('!object \\??\\X:') | Should -BeTrue
        $line.Contains('!object \\?? }') | Should -BeFalse
        $line | Should -Match 'dt nt!_DEVICE_MAP'
        $line | Should -Match 'poi\(@\$proc\+0x588\)'
        $line | Should -Match '0xfffffffffffffff0'
        $line | Should -Match 'DriveMap'
        $line | Should -Match 'DosDevicesDirectory'
        $line | Should -Match 'poi\(@rcx\+0x08\)'
        $line | Should -Match '\.reload /user'
        $line | Should -Match 'bp /1 kernelbase\+0xb704d'
        $line | Should -Match 'NTLOADKEY RET'
        $line | Should -Match '\? @rax'
        # RET command: echo + `? @rax` + `g` only -- no
        # `!thread` (round 48 slimming, kept). The entry
        # `!thread` is still there (one occurrence: the entry
        # read, not the RET read).
        ([regex]::Matches($line, '!thread').Count) | Should -Be 1
        $line | Should -Not -Match 'NTLOADKEY RET.*!thread'
        $line | Should -Not -Match 'gu'
        $line | Should -Match '; g\"$'
        # Order: DEVMAP first, DEVDIR second, TGTROOT third,
        # XDRIVE last among the probes, then the reload, the
        # `bp`, the RET echo, the `du` reads.
        $line.IndexOf('NTLOADKEY DEVMAP') | Should -BeLessThan $line.IndexOf('NTLOADKEY DEVDIR')
        $line.IndexOf('NTLOADKEY DEVDIR') | Should -BeLessThan $line.IndexOf('NTLOADKEY TGTROOT')
        $line.IndexOf('NTLOADKEY TGTROOT') | Should -BeLessThan $line.IndexOf('NTLOADKEY XDRIVE')
        $line.IndexOf('NTLOADKEY XDRIVE') | Should -BeLessThan $line.IndexOf('.reload /user')
        $line.IndexOf('.reload /user') | Should -BeLessThan $line.IndexOf('bp /1 kernelbase')
        $line.IndexOf('bp /1 kernelbase') | Should -BeLessThan $line.IndexOf('NTLOADKEY RET')
        $line.IndexOf('NTLOADKEY RET') | Should -BeLessThan $line.IndexOf('du poi(poi(@rdx')
        # Exactly two escaped inner quotes (the RET command only);
        # the probes add no quotes.
        ([regex]::Matches($line, '\\"').Count) | Should -Be 2
        # `.catch` count: bp 1 + RET read 1 + path probes 4 +
        # `du` reads 2 = 8 (unchanged from round 49: same probe
        # set, only reordered).
        ([regex]::Matches($line, '\.catch').Count) | Should -Be 8
        ($init -join "`n") | Should -Not -Match '\.if'
    }

    It 'mock stores the reordered probes verbatim (round 50)' {
        # Round 50: the mock converter models kd's C-style
        # unescape, so the stored entry line must carry the
        # probes in the new order (DEVMAP, DEVDIR, TGTROOT,
        # XDRIVE) with single backslashes -- the form the live
        # debugger will execute.
        $init = Join-Path $script:r50Work 'kd-init.txt'
        Write-CleanKdInitScript -InitScriptPath $init
        $log = Join-Path $script:r50Work 'micpe-kd-r50ntloadkey.log'
        $proc = Start-R50MockKd -KdLogPath $log -InitPath $init -ExtraArgs @('-bonc')
        try {
            $state = @{}
            $result = Invoke-CleanKdBreakIn -Process $proc -KdLogPath $log -InitScriptPath $init -State $state -BudgetSec 10 -PollIntervalSec 1 -InitTimeoutSec 30
            $result.InitScriptRan | Should -BeTrue
            $content = Get-Content -LiteralPath $log -Raw
            $entry = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu nt!NtLoadKey ' })
            $entry.Count | Should -Be 1
            $entry[0] | Should -Match 'NTLOADKEY XDRIVE'
            $entry[0] | Should -Match 'NTLOADKEY DEVMAP'
            $entry[0] | Should -Match 'NTLOADKEY DEVDIR'
            $entry[0] | Should -Not -Match 'NTLOADKEY DOSDIR'
            $entry[0] | Should -Not -Match 'NTLOADKEY SYSROOT'
            $entry[0].Contains('!object \??\X:') | Should -BeTrue
            $entry[0].Contains('!object \\??\\X:') | Should -BeFalse
            $entry[0] | Should -Match 'dt nt!_DEVICE_MAP'
            $entry[0] | Should -Match 'poi\(@\$proc\+0x588\)'
            $entry[0] | Should -Match '0xfffffffffffffff0'
            $entry[0] | Should -Match 'DriveMap'
            $entry[0] | Should -Match 'DosDevicesDirectory'
            $entry[0] | Should -Match 'poi\(@rcx\+0x08\)'
            $entry[0] | Should -Match 'NTLOADKEY RET'
            $entry[0] | Should -Match 'bp /1 kernelbase\+0xb704d'
            $entry[0] | Should -Not -Match '\\"'
            $entry[0] | Should -Not -Match 'gu'
            $entry[0].IndexOf('NTLOADKEY DEVMAP') | Should -BeLessThan $entry[0].IndexOf('NTLOADKEY DEVDIR')
            $entry[0].IndexOf('NTLOADKEY DEVDIR') | Should -BeLessThan $entry[0].IndexOf('NTLOADKEY TGTROOT')
            $entry[0].IndexOf('NTLOADKEY TGTROOT') | Should -BeLessThan $entry[0].IndexOf('NTLOADKEY XDRIVE')
            $ret = @(($content -split "`n") | Where-Object { $_ -match '^MOCK-BP-STORED: bu KernelBase' })
            $ret.Count | Should -Be 0
        }
        finally { Stop-R50MockKd -Proc $proc }
    }

    It 'reordered probe markers do not break NTTERMINATE parsing (round 50)' {
        # Round 50 (r50-diag/mechanism-note.md §2.2): the probe
        # markers are the same four, in the new order (DEVMAP,
        # DEVDIR, TGTROOT, XDRIVE), and the XDRIVE block here
        # carries the FOUND shape (a SymbolicLink object block,
        # the (a1)-收回 shape: DriveMap 0x800000 + X: found).
        # The NTTERMINATE block scan breaks at any `***` marker,
        # so the reordered probe block sitting between two
        # NTTERMINATE blocks must leave both blocks intact, and
        # the TGTROOT `Evaluate expression:` line must not leak
        # into either block or into an LSAERR record.
        $parsed = ConvertFrom-CleanKdLog -Content @'
Connected to Windows 10 22621 x64 target at (Tue Dec  1 16:43:25.322 2026 (UTC + 0:00)), ptr64 TRUE
*** NTTERMINATE HIT ***
THREAD ffffa304a4ccf080  Cid 0228.022c  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4cce080       Image:         smss.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 0 = 00000000`00000000
Evaluate expression: 0 = 00000000`00000000
*** NTLOADKEY ***
THREAD ffffa304a4d8c080  Cid 0278.027c  Teb: 000000a2c9552000 Win32Thread: ffffa304a16a9910 RUNNING on processor 0
Owning Process            ffffa304a4d90080       Image:         wininit.exe
*** NTLOADKEY DEVMAP ***
   +0x100 DriveMap       : 0x800000
*** NTLOADKEY DEVDIR ***
   +0x000 DosDevicesDirectory : 0xffff980e8fc07210
*** NTLOADKEY TGTROOT ***
Evaluate expression: 184 = 00000000`000000b8
*** NTLOADKEY XDRIVE ***
Object: ffffa304a4d90080  Type: (fffff8002eaf952f) SymbolicLink
    ObjectHeader: ffffa304a4d90050
    HandleCount: 1  PointerCount: 1
    Directory Object: ffffa304a4d90100  Name: X:
*** NTLOADKEY RET ***
Evaluate expression: 3221225530 = 00000000`c000003a
*** NTTERMINATE HIT ***
THREAD ffffa304a4d8c080  Cid 0320.0324  Teb: 000000972f90b000 Win32Thread: 0000000000000000 RUNNING on processor 0
Owning Process            ffffa304a4d90080       Image:         lsass.exe
Evaluate expression: -1 = ffffffff`ffffffff
Evaluate expression: 3221225473 = 00000000`c0000001
Evaluate expression: 203 = 00000000`000000cb
'@
        $parsed.NtTerminateHit | Should -BeTrue
        $parsed.NtTerminateBlocks.Count | Should -Be 2
        $parsed.NtTerminateBlocks[0].Process | Should -Be 'smss.exe'
        $parsed.NtTerminateBlocks[0].ExitCode32 | Should -Be 0
        $parsed.NtTerminateBlocks[1].Process | Should -Be 'lsass.exe'
        $parsed.NtTerminateBlocks[1].ExitCode32 | Should -Be 3221225473
        $parsed.NtTerminateBlocks[1].LastErrorValue | Should -Be 203
        $parsed.LastErrorValue | Should -Be 203
        $parsed.LastErrorSource | Should -Be 'ntterminate'
        $parsed.LsaErrorRecorded | Should -BeFalse
    }

    It 'Test-CleanTcpPortFree reports a free port, a held port, and a released port (round 50)' {
        # Real bind test, not a weak check: hold a port with a
        # TcpListener on 127.0.0.1 and the helper must say busy;
        # release it and the helper must say free. This is the
        # exact probe the QEMU serial pre-flight runs before
        # QEMU binds tcp:127.0.0.1:50001.
        $port = Get-R50FreeTcpPort
        Test-CleanTcpPortFree -Port $port | Should -BeTrue
        $holder = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $port)
        $holder.Start()
        try {
            Test-CleanTcpPortFree -Port $port | Should -BeFalse
        }
        finally { try { $holder.Stop() } catch {} }
        Test-CleanTcpPortFree -Port $port | Should -BeTrue
    }

    It 'Test-CleanTcpPortFree detects a listener on all interfaces on the same port (round 50)' {
        # QEMU binds 127.0.0.1:50001; a listener on 0.0.0.0
        # reserves that address too, so the probe must catch it
        # -- a probe that only saw 127.0.0.1 listeners would be
        # useless against a wildcard holder.
        $port = Get-R50FreeTcpPort
        $holder = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Any, $port)
        $holder.Start()
        try {
            Test-CleanTcpPortFree -Port $port | Should -BeFalse
        }
        finally { try { $holder.Stop() } catch {} }
        Test-CleanTcpPortFree -Port $port | Should -BeTrue
    }

    It 'Write-CleanTcpPortOccupant never throws when the lookup is unavailable (round 50)' {
        # Best-effort diagnostic only: on a host without
        # Get-NetTCPConnection (this Linux host) it logs one
        # "unavailable" line and returns; it must never throw
        # and never change the start flow.
        { Write-CleanTcpPortOccupant -Port (Get-R50FreeTcpPort) } | Should -Not -Throw
    }

    It 'Start-CleanQemuProcess retries a QEMU that dies on a serial bind failure and succeeds on the second start (round 50)' {
        if (-not (Test-CleanLoopbackTcp)) {
            Set-ItResult -Skipped -Because 'loopback TCP from PowerShell is blocked in this environment (sandbox other_tcp policy); this test runs on the CI Windows runner'
        }
        # The r49 control failure, replayed: first start dies at
        # once with 'Failed to bind socket', second start serves
        # the monitor. Three attempts, no wait, so the second
        # start is reached immediately.
        $fake = New-R50FakeQemu
        $marker = Join-Path $script:r50Work 'fake-qemu-retry.marker'
        if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force }
        $monitorPort = Get-R50FreeTcpPort
        $outLog = Join-Path $script:r50Work 'fake-qemu-retry.out'
        $errLog = Join-Path $script:r50Work 'fake-qemu-retry.err'
        $argString = '-NoProfile -File "{0}" -MarkerPath "{1}" -MonitorPort {2} -Mode die-bind-then-serve' -f $fake, $marker, $monitorPort
        $proc = Start-CleanQemuProcess -QemuPath $script:r50Pwsh -ArgumentList $argString -MonitorPort "$monitorPort" -StdoutLogPath $outLog -StderrLogPath $errLog -KdTransport 'kdnet' -KdPort '50002' -StartAttempts 3 -StartRetryWaitSec 0 -MonitorWaitSec 30 -MonitorPollSec 1
        try {
            $proc | Should -Not -BeNullOrEmpty
            $proc.HasExited | Should -BeFalse
            @(Get-Content -LiteralPath $marker).Count | Should -Be 2
        }
        finally { if ($null -ne $proc) { $script:r50MockProcs.Add($proc) } }
    }

    It 'Start-CleanQemuProcess throws after the attempts run out when QEMU always dies on a bind failure (round 50)' {
        # Same fake, always dying: three attempts, then the throw
        # carries the real reason (exit code + the stderr file
        # where the bind error lives).
        $fake = New-R50FakeQemu
        $marker = Join-Path $script:r50Work 'fake-qemu-exhausted.marker'
        if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force }
        $monitorPort = Get-R50FreeTcpPort
        $outLog = Join-Path $script:r50Work 'fake-qemu-exhausted.out'
        $errLog = Join-Path $script:r50Work 'fake-qemu-exhausted.err'
        $argString = '-NoProfile -File "{0}" -MarkerPath "{1}" -MonitorPort {2} -Mode die-bind' -f $fake, $marker, $monitorPort
        { Start-CleanQemuProcess -QemuPath $script:r50Pwsh -ArgumentList $argString -MonitorPort "$monitorPort" -StdoutLogPath $outLog -StderrLogPath $errLog -KdTransport 'kdnet' -KdPort '50002' -StartAttempts 3 -StartRetryWaitSec 0 -MonitorWaitSec 5 -MonitorPollSec 1 } | Should -Throw -ExpectedMessage '*QEMU exited early*'
        @(Get-Content -LiteralPath $marker).Count | Should -Be 3
    }

    It 'Start-CleanQemuProcess does not retry a QEMU that dies on a non-port error (round 50)' {
        # Pin the round 43 rule for the QEMU start: only a port
        # conflict retries. Any other immediate exit throws at
        # once, after exactly one start.
        $fake = New-R50FakeQemu
        $marker = Join-Path $script:r50Work 'fake-qemu-other.marker'
        if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force }
        $monitorPort = Get-R50FreeTcpPort
        $outLog = Join-Path $script:r50Work 'fake-qemu-other.out'
        $errLog = Join-Path $script:r50Work 'fake-qemu-other.err'
        $argString = '-NoProfile -File "{0}" -MarkerPath "{1}" -MonitorPort {2} -Mode die-other' -f $fake, $marker, $monitorPort
        { Start-CleanQemuProcess -QemuPath $script:r50Pwsh -ArgumentList $argString -MonitorPort "$monitorPort" -StdoutLogPath $outLog -StderrLogPath $errLog -KdTransport 'kdnet' -KdPort '50002' -StartAttempts 3 -StartRetryWaitSec 0 -MonitorWaitSec 5 -MonitorPollSec 1 } | Should -Throw -ExpectedMessage '*QEMU exited early*'
        @(Get-Content -LiteralPath $marker).Count | Should -Be 1
    }

    It 'Start-CleanQemuProcess throws on a persistently busy serial TCP port before starting QEMU (round 50)' {
        # The pre-flight, not the bind: hold the serial port with
        # a listener and the start must refuse with the port
        # reason instead of launching QEMU into a certain
        # immediate failure. One attempt only, so the throw is
        # immediate and the fake is never invoked.
        $serialPort = Get-R50FreeTcpPort
        $holder = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $serialPort)
        $holder.Start()
        try {
            $fake = New-R50FakeQemu
            $marker = Join-Path $script:r50Work 'fake-qemu-busy.marker'
            if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force }
            $monitorPort = Get-R50FreeTcpPort
            $outLog = Join-Path $script:r50Work 'fake-qemu-busy.out'
            $errLog = Join-Path $script:r50Work 'fake-qemu-busy.err'
            $argString = '-NoProfile -File "{0}" -MarkerPath "{1}" -MonitorPort {2} -Mode serve' -f $fake, $marker, $monitorPort
            { Start-CleanQemuProcess -QemuPath $script:r50Pwsh -ArgumentList $argString -MonitorPort "$monitorPort" -StdoutLogPath $outLog -StderrLogPath $errLog -KdTransport 'serial' -KdPort "$serialPort" -StartAttempts 1 -StartRetryWaitSec 0 -MonitorWaitSec 5 -MonitorPollSec 1 } | Should -Throw -ExpectedMessage '*TCP port*is in use*'
            (Test-Path -LiteralPath $marker) | Should -BeFalse
        }
        finally { try { $holder.Stop() } catch {} }
    }

    It 'Start-CleanQemuProcess logs the free serial pre-flight and starts on the first attempt (round 50)' {
        if (-not (Test-CleanLoopbackTcp)) {
            Set-ItResult -Skipped -Because 'loopback TCP from PowerShell is blocked in this environment (sandbox other_tcp policy); this test runs on the CI Windows runner'
        }
        # The free path logs too (round 44 lesson for the UDP
        # pre-flight): a free pre-flight must leave a log line
        # proving the check ran, not just "QEMU started".
        $fake = New-R50FakeQemu
        $marker = Join-Path $script:r50Work 'fake-qemu-free.marker'
        if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force }
        $monitorPort = Get-R50FreeTcpPort
        $serialPort = Get-R50FreeTcpPort
        $outLog = Join-Path $script:r50Work 'fake-qemu-free.out'
        $errLog = Join-Path $script:r50Work 'fake-qemu-free.err'
        $argString = '-NoProfile -File "{0}" -MarkerPath "{1}" -MonitorPort {2} -Mode serve' -f $fake, $marker, $monitorPort
        $out = Start-CleanQemuProcess -QemuPath $script:r50Pwsh -ArgumentList $argString -MonitorPort "$monitorPort" -StdoutLogPath $outLog -StderrLogPath $errLog -KdTransport 'serial' -KdPort "$serialPort" -StartAttempts 1 -StartRetryWaitSec 0 -MonitorWaitSec 30 -MonitorPollSec 1 6>&1
        $proc = @($out | Where-Object { $_ -is [System.Diagnostics.Process] }) | Select-Object -First 1
        try {
            $proc | Should -Not -BeNullOrEmpty
            $proc.HasExited | Should -BeFalse
            @(Get-Content -LiteralPath $marker).Count | Should -Be 1
            (($out | ForEach-Object { "$_" }) -join "`n") | Should -Match 'is free \(pre-flight check passed'
        }
        finally { if ($null -ne $proc) { $script:r50MockProcs.Add($proc) } }
    }

    It 'the main flow starts QEMU through Start-CleanQemuProcess and the finally block guards a null QEMU (round 50)' {
        # Source-text wiring: the launch section must not start
        # QEMU with a bare Start-Process any more (the retry loop
        # lives in the function), and the finally block must not
        # dereference $qemu when the start itself failed (StrictMode
        # would throw on an unassigned variable, masking the real
        # error -- the start stays inside the try precisely so the
        # crash-dump capture still runs on a start failure, the
        # reason r49's control pass still produced its bugcheck
        # report).
        $launch = $script:r50Verify.Substring($script:r50Verify.IndexOf('# --- launch ---'))
        $launch | Should -Match 'Start-CleanQemuProcess -QemuPath \$QemuPath -ArgumentList \$argString'
        $launch | Should -Not -Match '\$qemu = Start-Process'
        $script:r50Verify | Should -Match 'QEMU monitor is up; booting'
        $script:r50Verify | Should -Match ([regex]::Escape('if ($null -ne $qemu -and -not $qemu.HasExited)'))
        $script:r50Verify | Should -Match ([regex]::Escape('if ($null -ne $qemu -and $qemu.HasExited)'))
        $script:r50Verify | Should -Match ([regex]::Escape("throw ('QEMU exited early (exit {0}); see {1}' -f `$qemu.ExitCode, `$StderrLogPath)"))
    }

    It 'build.yml claims the control screenshots and report only when each was actually attached (round 50)' {
        # Round 50 (r50-diag/mechanism-note.md §6): r49's Release
        # notes claimed the control screenshots were attached
        # when the only control extra was the 311-byte stderr log
        # -- `$controlExtrasAdded` was set by ANY control extra.
        # The flag is split: shots and report each get their own
        # flag, and the QEMU log / stdout / stderr set neither.
        $buildYml = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../.github/workflows/build.yml') -Raw
        $buildYml | Should -Match '\$controlShotsAdded = \$false'
        $buildYml | Should -Match '\$controlReportAdded = \$false'
        $buildYml | Should -Not -Match 'controlExtrasAdded'
        $buildYml | Should -Match 'The no-KD control pass screenshots \(shot-control-\*\.png\) are attached too'
        $buildYml | Should -Match 'The no-KD control pass report \(micpe-bugcheck-control\.txt\) is attached too'
    }
}
