# ConPTY reply-path harness safety limits.
#
# hidden-win11-conpty-reply-path.ps1 needs a private desktop and a built noctty,
# so nothing runs it here. Get-ReplyPathProblems checks what its text allows:
# every launch on the private desktop and in the run's job, suspended until
# assigned; keys posted only to a window on that desktop; a portable copy without
# noctty.ico; case 7's pwsh with -NoProfile and its history read back first;
# readers d and d-notiming opt-in only, with their ssh client and sshd hardened;
# and the startup-ledger, history, AUMID-key and clipboard comparisons.
$replyPathScript = Join-Path $repoRoot 'test\windows\hidden-win11-conpty-reply-path.ps1'
. (Join-Path $repoRoot 'test/windows/harness-guard-writes.ps1')

function Get-ReplyPathProblems {
    param(
        [Parameter(Mandatory)] [string] $Harness
    )
    $problems = [Collections.Generic.List[string]]::new()
    $Harness = $Harness -replace "`r`n", "`n"
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($Harness, [ref]$tokens, [ref]$errors)
    if ($errors.Count -ne 0) { $problems.Add("the harness does not parse: $($errors[0].Message)"); return $problems.ToArray() }
    $builder = [Text.StringBuilder]::new($Harness)
    foreach ($token in @($tokens | Where-Object { $_.Kind -eq 'Comment' } | Sort-Object { $_.Extent.StartOffset } -Descending)) {
        [void]$builder.Remove($token.Extent.StartOffset, $token.Extent.EndOffset - $token.Extent.StartOffset)
    }
    $code = $builder.ToString()
    function Need([string] $Literal, [string] $What) { if (-not $code.Contains($Literal)) { $problems.Add($What) } }
    function NeedCount([string] $Literal, [int] $Count, [string] $What) {
        $found = ([regex]::Matches($code, [regex]::Escape($Literal))).Count
        if ($found -ne $Count) { $problems.Add("$What (found $found, expected $Count)") }
    }

    # No real input, foreground, clipboard access, Start-Process or recursive delete.
    if ($code -match '(?:SendInput|keybd_event|mouse_event|SetForegroundWindow|Set-Clipboard|Get-Clipboard|SetClipboardData|OpenClipboard|GetClipboardData|Start-Process|Stop-Process|taskkill|Invoke-Item|Remove-Item\s+-Recurse)') {
        $problems.Add("forbidden call: $($Matches[0])")
    }

    # Every launch names its desktop and its job; the compiler is the only one without a desktop.
    $launches = @($ast.FindAll({
                param($n)
                $n -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
                $n.Expression -is [Management.Automation.Language.TypeExpressionAst] -and
                $n.Expression.TypeName.Name -eq 'ReplyPath' -and $n.Member.Value -eq 'Launch'
            }, $true))
    $byDesktop = @{}
    foreach ($launch in $launches) {
        $arguments = @($launch.Arguments)
        if ($arguments.Count -ne 6) { $problems.Add("a Launch call has $($arguments.Count) arguments"); continue }
        $desktop = $arguments[3].Extent.Text; $jobArgument = $arguments[4].Extent.Text
        $byDesktop[$desktop] = 1 + [int]$byDesktop[$desktop]
        switch -CaseSensitive ($desktop) {
            '$null' { if ($arguments[0].Extent.Text -cne '$cmdExe' -or $jobArgument -ne '$compileJob') { $problems.Add('only the compiler may launch without a desktop, in its own job') } }
            '"WinSta0\$desktopName"' { if ($jobArgument -ne '$job') { $problems.Add('the driver launch is not in the run''s job') } }
            '"WinSta0\$driverDesktop"' { if ($jobArgument -ne '$job') { $problems.Add("a driver launch is not in the run's job: $($launch.Extent.Text)") } }
            default { $problems.Add("a launch names another desktop: $desktop") }
        }
    }
    if ([int]$byDesktop['$null'] -ne 1) { $problems.Add("launches without a desktop: $([int]$byDesktop['$null']), expected the compiler's alone") }
    if ([int]$byDesktop['"WinSta0\$desktopName"'] -ne 1) { $problems.Add('the driver is not launched once on the run''s desktop') }
    if ([int]$byDesktop['"WinSta0\$driverDesktop"'] -ne 5) { $problems.Add("launches on the driver's desktop: $([int]$byDesktop['"WinSta0\$driverDesktop"']), expected 5 (sshd, the reader session's noctty, the ssh console probe, case 7's noctty, the screen reader)") }

    # The native launch: suspended, assigned to the job, then resumed; a named desktop; keys only on this desktop.
    Need 'if(!CreateProcessW(app,new StringBuilder(command),IntPtr.Zero,IntPtr.Zero,false,flags|0x4004,IntPtr.Zero,cwd,ref s,out p))' 'the native launch is no longer created suspended (0x4004) without inherited handles'
    Need 'if(!AssignProcessToJobObject(job,p.process)||ResumeThread(p.thread)==0xFFFFFFFF) {' 'the native launch no longer assigns the job before resuming'
    Need 'var s=new Startup { cb=Marshal.SizeOf<Startup>(),desktop=desktop,flags=1,show=0 };' 'the native launch no longer passes the desktop hidden'
    if ($code -notmatch 'public static void Keys\(IntPtr h,uint target,Stroke\[\] strokes,int strokeGapMs,int holdMs\) \{\s*if\(!OnCallerDesktop\(h\)\) throw') { $problems.Add('Keys no longer refuses a window off the private desktop') }
    NeedCount 'if(-not [ReplyPath]::OnCallerDesktop($surface)) { throw' 2 'the reader session and case 7 must each check the surface is on the private desktop'
    Need 'if(-not $driverDesktop.StartsWith(''noctty-replypath-'',[StringComparison]::Ordinal)) { throw' 'the driver no longer refuses to run off its private desktop'
    Need 'if(-not (Test-Path -LiteralPath (Join-Path $Bin ''noctty.portable''))) { throw' 'the driver no longer requires the portable marker'
    Need 'throw ''Driver AppData isolation failed.''' 'the driver no longer checks both AppData roots'

    # Persistent state: no icon beside the copy; ledger, history, AUMID key and clipboard compared.
    Need 'Where-Object { $_.Name -ne ''noctty.ico'' }' 'the portable copy may take noctty.ico'
    Need 'if(Test-Path -LiteralPath (Join-Path $Bin ''noctty.ico'')) { throw' 'the driver no longer refuses a copy with noctty.ico'
    Need '$unchanged=$before.Exists -eq $after.Exists -and $before.Hash -eq $after.Hash -and $before.Modified -eq $after.Modified' 'the startup-ledger comparison changed'
    Need 'try { Assert-WindowsHarnessHistoryGuard -Guard $historyGuard }' 'the history guard is not asserted'
    Need '$aumidUnchanged=($aumidBefore.Keys -join ''|'') -ceq ($aumidAfter.Keys -join ''|'') -and $aumidBefore.Sha256 -ceq $aumidAfter.Sha256' 'the AUMID key comparison changed'
    Need '$clipboardUnchanged=$clipboardBefore -eq $clipboardAfter' 'the clipboard sequence comparison changed'
    # Require direct statements in the controller. Initializing the guard in
    # a helper or a conditional would let a run skip the entire comparison.
    $driver = $launches | Where-Object { $_.Arguments[3].Extent.Text -ceq '"WinSta0\$desktopName"' }
    $run = $ast.Find({ param($node) $node -is [Management.Automation.Language.TryStatementAst] -and
        $node.Body.Statements.Extent.Text -ccontains ('$pi=' + $driver.Extent.Text) }, $true)
    if (-not $run) { throw 'Expected a guarded driver launch.' }
    $steps = $run.Body.Statements.Extent.Text
    $before = [array]::IndexOf($steps, '$clipboardBefore=[ReplyPath]::GetClipboardSequenceNumber()')
    if ($before -lt 0 -or $steps[$before+1] -cne '$historyGuard=Start-WindowsHarnessHistoryGuard -Harness ''hidden-win11-conpty-reply-path.ps1''' -or
        $steps[$before+2] -cne '$guardsRead=$true' -or $run.Body.Statements[$before+2].Extent.StartOffset -gt $driver.Extent.StartOffset) {
        $problems.Add('the real history and clipboard guards must be active before the driver launch')
    }
    $samples = @('before','after','aumidBefore','aumidAfter','clipboardBefore','clipboardAfter',
        'historyGuard','unchanged','aumidUnchanged','clipboardUnchanged')
    $writes = Get-HarnessGuardWrites $ast ($samples + @('guardsRead','historyFailure'))
    if ($writes.Indirect) { $problems.Add('indirect variable writes can replace isolation evidence') }
    foreach ($name in $samples) {
        if ($writes[$name].Count -ne 1) { $problems.Add("isolation sample or verdict rewritten: $name") }
    }
    if ($writes.historyFailure.Count -ne 2 -or $writes.historyFailure[0].Extent.Text -cne '$historyFailure=$null' -or
        $writes.historyFailure[1].Extent.Text -cne '$historyFailure=$_.Exception.Message') {
        $problems.Add('the history failure must survive cleanup')
    }
    $guardWrites = $writes.guardsRead
    if ($guardWrites.Count -ne 2 -or $guardWrites[0].Extent.Text -cne '$guardsRead=$false' -or
        $guardWrites[1].Extent.Text -cne '$guardsRead=$true') {
        $problems.Add('the isolation guard may only be initialized and armed once')
    }
    $guards = @($run.Finally.Statements | Where-Object { $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -ceq '$guardsRead' })
    if ($before -lt 2 -or $steps[$before-2] -cne '$before=Startup-Fingerprint' -or $steps[$before-1] -cne '$aumidBefore=Aumid-Fingerprint' -or
        $guards.Count -ne 1 -or $guards[0].Clauses[0].Item2.Statements[0].Extent.Text -cne '$after=Startup-Fingerprint' -or
        $guards[0].Clauses[0].Item2.Statements[1].Extent.Text -cne '$aumidAfter=Aumid-Fingerprint' -or
        $guards[0].Clauses[0].Item2.Statements[2].Extent.Text -cne '$clipboardAfter=[ReplyPath]::GetClipboardSequenceNumber()') {
        $problems.Add('the active guard must sample startup, AUMID and clipboard before launch and in cleanup')
    }
    Need 'if(-not $keysDeleted -or $links.Count -gt 0 -or ($guardsRead -and ($historyFailure -or -not $unchanged -or -not $aumidUnchanged -or -not $clipboardUnchanged))) {' 'a changed guard no longer stops the run'
    if ($code -notmatch '(?s)-not \$clipboardUnchanged\)\)\) \{\s*\$compared=[^\n]*\n\s*Write-Host \(''ISOLATION GUARD CHANGED:[^\n]*\n\s*exit 3\s*\}') { $problems.Add('a changed guard no longer exits 3') }
    # The ssh keys are made inside the try whose finally deletes them, so every exit path deletes them.
    if ($code -notmatch '(?s)\[uint32\]\$code=2; \$guardsRead=\$false; \$keyHold=\$null\s*try \{\s*if\(\$sshReaders\.Count -gt 0\) \{.*?ssh-keygen\.exe.*?if\(\$Sabotage -eq ''setup''\) \{ throw .*?\} finally \{.*?foreach\(\$name in \$sshSecrets\)') {
        $problems.Add('the ssh keys are no longer made inside the try whose finally deletes them')
    }

    # Case 7: pwsh without a profile, history read back before anything is typed.
    Need '-e "{3}" -NoLogo -NoProfile -NoExit -Command "{4}"' 'case 7''s pwsh must start -NoLogo -NoProfile -NoExit'
    Need '$historyLiteral=[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($shellHistory)' 'case 7''s history path is no longer escaped as a literal'
    Need '$readyLiteral=[Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($shellReady)' 'case 7''s ready path is no longer escaped as a literal'
    Need 'Set-Content -LiteralPath ''$readyLiteral'' -Value ready }"' 'case 7''s ready file no longer takes the escaped path'
    if ($code -match '''\$shell(History|Ready)''') { $problems.Add('a case 7 path goes into the startup unescaped') }
    if ($code -notmatch '(?s)if\(@\(\$shellBefore\.Prompt\)\.Count -ne 1 -or @\(\$afterSwitch\.Prompt\)\.Count -ne 1\) \{ throw ''No PS prompt row before or after the tab switch[^\n]*\n\s*\$case7\.Complete=\$true') {
        $problems.Add('case 7 completes without a prompt row before and after the switch')
    }
    if ($code -notmatch '(?s)Set-PSReadLineOption -HistorySavePath ''\$historyLiteral'' -HistorySaveStyle SaveNothing; if\(\(Get-PSReadLineOption\)\.HistorySaveStyle -eq ''SaveNothing'' -and \(Get-PSReadLineOption\)\.HistorySavePath -ceq ''\$historyLiteral''\).*?did not become ready \(history isolation not confirmed\); nothing typed') {
        $problems.Add('PSReadLine''s history is no longer read back before anything is typed')
    }
    # Every noctty launch: no saved window state, later tabs on System32's cmd.exe /D (no AutoRun), no clipboard.
    $launchLines = [regex]::Matches($code, '--config-file="\{1\}"[^'']*'' -f [^\r\n]*')
    if ($launchLines.Count -ne 3) { $problems.Add("noctty launch command lines: $($launchLines.Count), expected 3") }
    foreach ($line in $launchLines) {
        if (-not $line.Value.Contains('--config-file="{1}" --window-save-state=never "--command=direct:{2} /D" --clipboard-write=deny --clipboard-read=deny -e "{3}"') -or
            -not $line.Value.Contains("' -f `$exe,`$config,`$cmdExe,")) {
            $problems.Add("a noctty launch lacks --window-save-state=never, --command=direct:<System32 cmd.exe> /D or the clipboard denials: $($line.Value)")
        }
    }
    Need '$cmdExe = Join-Path ([Environment]::GetFolderPath(''System'')) ''cmd.exe''' 'cmd.exe is no longer System32''s'
    if ($code -match '--command=cmd\.exe|\$env:ComSpec') { $problems.Add('a cmd.exe is started without /D or from ComSpec, where the user''s AutoRun can run') }

    # Reader d: off by default, opt-in only, hardened, its keys deleted.
    Need '[string[]] $Readers = @(''a'',''a16'',''b'',''c''),' 'the default readers changed (d and d-notiming must stay opt-in)'
    Need '$sshReaders = @($Readers | Where-Object { $_ -in @(''d'',''d-notiming'') })' 'the ssh readers are no longer recognised'
    if ($code -notmatch 'if\(\$sshReaders\.Count -gt 0 -and -not \$AllowSshFarSideUserProfileAndLocalAppData\) \{\s*throw') { $problems.Add('the ssh readers no longer need -AllowSshFarSideUserProfileAndLocalAppData') }
    Need '$sshArgs=''-tt -a -x -k -F none -p {0} -i "{1}" -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o ClearAllForwardings=yes -o UserKnownHostsFile="{2}" -o StrictHostKeyChecking=accept-new{3} 127.0.0.1''' 'the ssh client''s isolation flags changed'
    Need '$timing=if($Mode -eq ''d-notiming'') { '' -o ObscureKeystrokeTiming=no'' } else { '''' }' 'd-notiming no longer turns the keystroke-timing obfuscation off'
    Need '@("Port $port",''ListenAddress 127.0.0.1'',"HostKey $(Join-Path $sshDir ''host_ed25519'')","AuthorizedKeysFile $(Join-Path $sshDir ''authorized_keys'')",' 'sshd''s listen and key lines changed'
    Need '''PubkeyAuthentication yes'',''PasswordAuthentication no'',''KbdInteractiveAuthentication no'',''DisableForwarding yes'',''PermitUserRC no'',''StrictModes no'',' 'sshd''s authentication or forwarding lines changed'
    Need '"PidFile $(Join-Path $sshDir ''sshd.pid'')","AllowUsers $user")' 'sshd''s AllowUsers line changed'
    Need '& icacls.exe (Join-Path $sshDir $name) /inheritance:r /grant:r "$([Security.Principal.WindowsIdentity]::GetCurrent().Name):F" | Out-Null' 'the private keys are no longer restricted to this user'
    Need '(''"{0}" -d -f "{1}" -E "{2}"'' -f (Join-Path $openssh ''sshd.exe'')' 'sshd no longer serves one connection (-d) from the run''s config'
    Need 'if($listener.Count -gt 0 -and @($listener | Where-Object { $_.OwningProcess -ne $sshd.pid }).Count -gt 0) { throw' 'ssh no longer waits for the run''s own sshd on the port'
    Need '$sshSecrets=@(''host_ed25519'',''host_ed25519.pub'',''client_ed25519'',''client_ed25519.pub'',''authorized_keys'')' 'the run''s ssh keys are not all listed for deletion'
    Need 'try { Remove-Item -LiteralPath $path -Force -ErrorAction Stop } catch { $keyFailures.Add(' 'the run''s ssh keys are no longer deleted best effort, each failure recorded'

    return $problems.ToArray()
}

$replyPathHarnessText = Get-Content -LiteralPath $replyPathScript -Raw
$replyPathProblems = @(Get-ReplyPathProblems -Harness $replyPathHarnessText)
if ($replyPathProblems.Count -gt 0) { throw "The ConPTY reply-path harness breaks its contract: $($replyPathProblems -join '; ')" }
$comparison = '$clipboardUnchanged=$clipboardBefore -eq $clipboardAfter'
foreach ($write in '(Get-Variable guardsRead).Value=$false','(gv guardsRead).Value=$false','set guardsRead $false') {
    $mutated = $replyPathHarnessText.Replace($comparison, $write+'; '+$comparison)
    if (@(Get-ReplyPathProblems $mutated) -cnotcontains 'indirect variable writes can replace isolation evidence') {
        throw 'The reply-path contract missed an indirect write to its guard.'
    }
}
foreach ($override in @('$before=$after','$aumidBefore=$aumidAfter','$clipboardBefore=$clipboardAfter',
    '$unchanged=$true','$aumidUnchanged=$true','$clipboardUnchanged=$true','$historyGuard=$null')) {
    $replacement = if ($override -match 'Unchanged=') { $comparison+'; '+$override } else { $override+'; '+$comparison }
    $mutated = $replyPathHarnessText.Replace($comparison, $replacement)
    $name = $override.Split('=')[0].Substring(1)
    if (@(Get-ReplyPathProblems $mutated) -cnotcontains "isolation sample or verdict rewritten: $name") {
        throw "The reply-path contract missed an extra write to $name"
    }
}
foreach ($control in @(
    @('$guardsRead=$true', '$guardsRead=$true; foreach($guardsRead in $false) {}'),
    @('$guardsRead=$true', '$guardsRead=$true; [void]([ref]$guardsRead)'),
    @('$guardsRead=$true', '$null'),
    @('[void][ReplyPath]::GetExitCodeProcess($pi.process,[ref]$code)', '[void][ReplyPath]::GetExitCodeProcess($pi.process,[ref]$code); $guardsRead=$false'),
    @('[void][ReplyPath]::GetExitCodeProcess($pi.process,[ref]$code)', '[void][ReplyPath]::GetExitCodeProcess($pi.process,[ref]$code); [bool]$script:GuardsRead=$false'),
    @('Start-WindowsHarnessHistoryGuard -Harness ''hidden-win11-conpty-reply-path.ps1''', 'Start-WindowsHarnessHistoryGuard -Harness ''hidden-win11-conpty-reply-path.ps1'' -Paths nul'),
    @('$clipboardAfter=[ReplyPath]::GetClipboardSequenceNumber()', '$clipboardAfter=$clipboardBefore')
)) {
    if (@(Get-ReplyPathProblems ($replyPathHarnessText.Replace($control[0], $control[1]))).Count -eq 0) {
        throw 'The reply-path contract accepted an inactive, redirected or stale guard.'
    }
}
