#requires -Version 7.3
# Static admission controls for a harness that runs historical signed releases.
# No application, download, trust-store import or real-profile read occurs here.
[CmdletBinding()]
param()
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'harness-guard-writes.ps1')
function Get-DirectUpdateProblems([string] $Text) {
    $tokens=$null; $errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseInput($Text,[ref]$tokens,[ref]$errors)
    if($errors.Count){throw 'The acceptance harness does not parse'}
    $active=[Text.StringBuilder]::new($Text)
    foreach($token in @($tokens | Where-Object { $_.Kind -in @('Comment','HereStringLiteral','HereStringExpandable') } | Sort-Object { $_.Extent.StartOffset } -Descending)){
        $null=$active.Remove($token.Extent.StartOffset,$token.Extent.EndOffset-$token.Extent.StartOffset)
    }
    $code=$active.ToString()
    $requirements=[ordered]@{
        Native='\$native -cne \$Architecture -or \$processArchitecture -cne \$Architecture'
        Legacy="\[version\]\`$FromVersion -lt \[version\]'1\.3\.136' -and -not \`$ephemeral"
        NewRun="if \(Test-Path -LiteralPath \`$Run\) \{ throw 'Run directory must be new' \}"
        NewDownload="if \(Test-Path -LiteralPath \`$destination\) \{ throw 'Download destination already exists' \}"
        PublishedHash='(?s)if \(\(Get-Sha \$zip\) -cne \$published -or \$zipAsset\[0\]\.digest -cne "sha256:\$published"\) \{ throw.*?\[IO\.Compression\.ZipFile\]::ExtractToDirectory'
        DriverDesktop='\[HiddenWin\]::CurrentDesktopName\(\) -cne \$DesktopName'
        Profile='\$isolated=\$ActualLocal -ceq \(Join-Path \$Run ''localappdata''\) -and \$ActualRoaming -ceq \(Join-Path \$Run ''appdata''\)\s+if\(-not \$isolated\)\{throw'
        DefaultOracle='if \(\$escaped\.Count -ne 0\) \{ throw'
        StubHash='\$result\.FinalStub\.Sha256 -cne \$result\.TargetStub\.Sha256'
        Rollback="\`$state.Phase -ceq 'rollback'\) \{ throw"
        CryptographicSignature='Assert-ReleaseSignature -Path \$Path -Label .Portable stub. -AllowedPins \$pins -TrustSelfSigned \$true'
        StubLoad='if \(\$errorCode -ne 1114\) \{ throw'
        FinalExit='if\(-not \[HiddenWin\]::GetExitCodeProcess\(\$finalHandle,\[ref\]\$finalCode\) -or \$finalCode -ne 0\)\{throw'
        MesaOptIn='(?m)^\s*\[switch\] \$HostedMesa,'
        MesaScope="if\(\`$HostedMesa -and \(-not \`$ephemeral -or \`$FromVersion -cne '1\.3\.125' -or \`$TargetVersion -cne '1\.3\.137' -or \`$Expected -cne 'Stub'\)\)\{throw"
        MesaNewDownload="if\(Test-Path -LiteralPath \`$destination\)\{throw 'Mesa download directory must be new'\}"
        MesaX64Pin="x64='11dc079e356f33ce2ff84aa399c975da1a7bdd4c470f6eef4cf359ad8b9ca80f'"
        MesaArm64Pin="arm64='067f3aca687fbf5afc8a1f41487bd051487d964d6c1686757a4d8ee6a2d3b901'"
        MesaHashBeforeExtraction='(?s)if\(\(Get-Sha \$archive\) -cne \$pins\[\$Architecture\]\)\{throw.*?& \$seven e \$archive .opengl32\.dll.'
        MesaSingleFile='if\(\$after\.Count -ne \$before\.Count\+1 -or \$changes\.Count -ne 1 -or \$changes\[0\]\.SideIndicator -cne .=>. -or \$changes\[0\]\.InputObject -cnotmatch .\^opengl32'
        MesaBacking='\$modules\.Count -ne 1 -or \$modules\[0\]\.FileName -ine \(Join-Path \$script:install .opengl32\.dll.\) -or \(Get-Sha \$modules\[0\]\.FileName\) -cne \$result\.Mesa\.DllSha256'
        MesaPreserved='if\(\(Get-Sha \(Join-Path \$script:install .opengl32\.dll.\)\) -cne \$result\.Mesa\.DllSha256\)\{throw'
        LegacyDispatch="\`$legacyPainted=\`$FromVersion -ceq '1\.3\.125'"
        Shell='--command=direct:\{3\} /D.*--clipboard-write=deny --clipboard-read=deny'
        ShellSystem="\`$shell=Join-Path \(\[Environment\]::GetFolderPath\('System'\)\) 'cmd\.exe'"
        StubLoadApi='function Get-StubLoadError\(\[string\] \$Path\) \{ \[DirectUpdateUi\]::StubLoadError\(\$Path\) \}'
        ClipboardHosted='function Invoke-ClipboardPositive\(\[string\] \$Pwsh,\[IntPtr\] \$Job,\[string\] \$DesktopName\) \{\s*if\(-not \$ephemeral\)\{return'
        HostedWinSta0='function Invoke-HostedClipboardPositive\(\[string\] \$Pwsh\) \{\s*if\(-not \$ephemeral\)\{throw'
        HostedVerdict='function Assert-HostedClipboardControl\(\$fact,\$Before,\$After\) \{\s*if\(-not \$fact\.Supported -or -not \$fact\.HostedWinSta0 -or \$Before -eq \$After -or \$fact\.Before -ne \$Before -or \$fact\.After -ne \$After\)\{throw'
        ClipboardSupported='if\(-not \$fact.Supported -or -not \$fact.IsolatedStation -or -not \$fact.SequenceAdvanced\)\{throw'
    }
    $problems=[Collections.Generic.List[string]]::new()
    foreach($entry in $requirements.GetEnumerator()){if($code -cnotmatch $entry.Value){$problems.Add($entry.Key)}}
    # Only direct statements count. A helper's positive control, a dead branch
    # or a guard with -Paths pointing at the scratch profile proves nothing here.
    $controller=@($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -ceq '-not $Driver' })
    if($controller.Count -ne 1){throw 'Missing direct-update controller'}
    $samples=@('historyGuard','clipboardBefore','clipboardAfter','startupBefore','startupAfter','jumpsBefore','parentBefore','parentAfter')
    $writes=Get-HarnessGuardWrites $ast ($samples + @('ephemeral','historyFailure','localStateFailure','localStateUnchanged','realStartupChanged'))
    if($writes.Indirect){$problems.Add('IndirectWrite')}
    $hosted=$writes.ephemeral
    if($hosted.Count -ne 1 -or $hosted[0].Parent -ne $ast.EndBlock -or $hosted[0].Extent.StartOffset -gt $controller[0].Extent.StartOffset -or
        $hosted[0].Extent.Text -cne '$ephemeral=$env:GITHUB_ACTIONS -ceq ''true'' -and $env:RUNNER_ENVIRONMENT -ceq ''github-hosted'''){$problems.Add('HostedOnly')}
    $driver=@($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] })
    if($driver.Count -ne 1 -or $driver[0].Body.Statements[1].Extent.Text -cne '$isolated=Assert-DriverProfile $env:LOCALAPPDATA $env:APPDATA $Run'){$problems.Add('DriverProfile')}
    # The hash check must run on the installed DLL after the update has finished.
    $update=@($driver[0].Body.Statements | Where-Object { $_ -is [Management.Automation.Language.IfStatementAst] -and
        $_.ElseClause -and $_.Clauses.Count -eq 1 -and $_.Clauses[0].Item1.Extent.Text -ceq '$Expected -ceq ''Rejected''' })
    $applied=$update[0].ElseClause.Statements
    $finalized=[array]::IndexOf($applied.Extent.Text,'Wait-Check ''target confirmed and helper finalized'' { Test-FinalizedUpdate (Get-UpdateState $script:install) $script:states $exe (Join-Path $target ''noctty.exe'') }')
    $stub=$applied[$finalized+1]
    if($update.Count -ne 1 -or $finalized -lt 0 -or $stub -isnot [Management.Automation.Language.IfStatementAst] -or
        $stub.Clauses[0].Item1.Extent.Text -cne '$Expected -ceq ''Stub''' -or
        $stub.Clauses[0].Item2.Statements[0].Extent.Text -cne 'Assert-InstalledStub $result (Join-Path $script:install ''ghostty-vt.dll'')'){$problems.Add('InstalledStubCall')}
    $body=$controller[0].Clauses[0].Item2.Statements
    $runTry=@($body | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] })
    if($runTry.Count -ne 1){throw 'Missing direct-update run and cleanup'}
    $before=@($body | Where-Object { $_.Extent.StartOffset -lt $runTry[0].Extent.StartOffset } | ForEach-Object { $_.Extent.Text })
    if($before -cnotcontains '$historyGuard=Start-WindowsHarnessHistoryGuard -Harness ''direct-update-acceptance'''){$problems.Add('HistoryStart')}
    if($before -cnotcontains '$clipboardBefore=[HiddenWin]::GetClipboardSequenceNumber()'){$problems.Add('ClipboardBefore')}
    $localBefore=@($body | Where-Object { $_.Extent.StartOffset -lt $runTry[0].Extent.StartOffset -and
        $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -ceq '-not $ephemeral' })
    if($localBefore.Count -ne 1 -or
        $localBefore[0].Clauses[0].Item2.Statements.Extent.Text -cnotcontains '$startupBefore=Startup-Fingerprint' -or
        $localBefore[0].Clauses[0].Item2.Statements.Extent.Text -cnotcontains '$jumpsBefore=@(Get-NocttyJumpList @(Jump-List-Files))'){$problems.Add('LocalBefore')}
    foreach($sample in $samples){
        if($writes[$sample].Count -ne 1){$problems.Add('IsolationRewrite')}
    }
    foreach($failure in 'historyFailure','localStateFailure'){
        $assignments=$writes[$failure]
        if($assignments.Count -ne 2 -or $assignments[0].Extent.Text -cne ('$'+$failure+'=$null') -or
            $assignments[1].Extent.Text -cne ('$'+$failure+'=$_')){$problems.Add('IsolationRewrite')}
    }
    $run=$runTry[0].Body.Statements
    $positive=@($run | Where-Object { $_.Extent.Text -ceq 'Invoke-DefaultOraclePositive $pwsh' })
    $launch=@($run | Where-Object { $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -ceq '$launch' })
    if($positive.Count -ne 1 -or $launch.Count -ne 1 -or $positive[0].Extent.StartOffset -ge $launch[0].Extent.StartOffset){$problems.Add('DefaultPositiveCall')}
    function Get-ControlSteps($Name) {
        $helper=@($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -ceq $Name })
        if($helper.Count -ne 1){throw "Missing unique $Name"}
        $probe=@($helper[0].Body.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] })
        if($probe.Count -ne 1){throw "Missing guarded probe in $Name"}
        $probe[0].Body.Statements.Extent.Text
    }
    $defaultSteps=@(Get-ControlSteps 'Invoke-DefaultOraclePositive')
    if($defaultSteps -cnotcontains 'if(-not $detected -or -not $refused){throw ''Default oracle positive control failed''}'){$problems.Add('DefaultPositiveVerdict')}
    $samples=@(Get-ControlSteps 'Invoke-HostedClipboardPositive')
    if($samples[0] -cne '$parentBefore=[HiddenWin]::GetClipboardSequenceNumber()' -or
        -not $samples[1].StartsWith('$controlLaunch=[HiddenWin]::Launch(') -or
        -not $samples[2].StartsWith('if([HiddenWin]::WaitForSingleObject($controlLaunch.process,') -or
        $samples[3] -cne '$parentAfter=[HiddenWin]::GetClipboardSequenceNumber()' -or
        $samples[-2] -cne 'Assert-HostedClipboardControl $fact $parentBefore $parentAfter'){$problems.Add('HostedSamples')}
    if($run.Extent.Text -cnotcontains '$clipboardPositive=Invoke-ClipboardPositive $pwsh $job $DesktopName'){$problems.Add('PrivateClipboardCall')}
    $poll=@($run | Where-Object { $_ -is [Management.Automation.Language.DoWhileStatementAst] })
    if($poll.Count -ne 1 -or $poll[0].Body.Statements[0].Extent.Text -cne 'Assert-NoDefaultWindows $job'){$problems.Add('DefaultCall')}
    $cleanup=@($runTry[0].Finally.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] })
    if($cleanup.Count -ne 1){throw 'Missing owned job cleanup'}
    $after=@($cleanup[0].Finally.Statements | ForEach-Object { $_.Extent.Text })
    $read=[array]::IndexOf($after,'$clipboardAfter=[HiddenWin]::GetClipboardSequenceNumber()')
    $receipt=[array]::IndexOf($after,'Write-IsolationReceipt $historyGuard $isolation')
    if($read -lt 0 -or $receipt -le $read -or $after[$receipt+1] -cne 'Assert-ClipboardSequence $clipboardBefore $clipboardAfter'){$problems.Add('IsolationChecks')}
    # A receipt is saved even when a later assertion fails. Its fields must
    # report the observed values on both the success and the failure path.
    $record=$cleanup[0].Finally.Statements[$receipt-1]
    $fields=@{}
    if($record -is [Management.Automation.Language.AssignmentStatementAst] -and $record.Left.Extent.Text -ceq '$isolation' -and
        $record.Right -is [Management.Automation.Language.CommandExpressionAst] -and $record.Right.Expression -is [Management.Automation.Language.HashtableAst]){
        foreach($pair in $record.Right.Expression.KeyValuePairs){$fields[$pair.Item1.Extent.Text]=$pair.Item2.Extent.Text}
    }
    if($fields['ClipboardBefore'] -cne '$clipboardBefore' -or $fields['ClipboardAfter'] -cne '$clipboardAfter' -or
        $fields['LocalStateUnchanged'] -cne '$localStateUnchanged' -or
        $fields['RealNocttyDirectoryAccessed'] -cne '$(if($realStartupChanged -eq $true){$true}else{$null})'){$problems.Add('IsolationFields')}
    if($writes.localStateUnchanged.Count -ne 3 -or $writes.realStartupChanged.Count -ne 2 -or
        $after[$read+1] -cne '$localStateUnchanged=$null' -or $after[$read+2] -cne '$realStartupChanged=$null'){$problems.Add('IsolationRewrite')}
    if($after[$receipt+2] -cne 'if($localStateFailure){throw $localStateFailure}' -or
        $after[$receipt+3] -cne 'if($ephemeral){$isolation.HostedClipboardPositive=Invoke-HostedClipboardPositive $pwsh;Save-Receipt ''isolation.json'' $isolation}'){$problems.Add('IsolationVerdict')}
    $local=@($cleanup[0].Finally.Statements | Where-Object { $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -ceq '-not $ephemeral' })
    if($local.Count -ne 1 -or $local[0].Clauses[0].Item2.Statements.Extent.Text -cnotcontains '$startupAfter=Startup-Fingerprint' -or
        $local[0].Clauses[0].Item2.Statements.Extent.Text -cnotcontains '$realStartupChanged=$startupBefore.Exists -ne $startupAfter.Exists -or $startupBefore.Hash -ne $startupAfter.Hash -or $startupBefore.Modified -ne $startupAfter.Modified' -or
        $local[0].Clauses[0].Item2.Statements.Extent.Text -cnotcontains 'try{$localStateUnchanged=Assert-LocalState $startupBefore $startupAfter $jumpsBefore @(Get-NocttyJumpList @(Jump-List-Files))}catch{$localStateUnchanged=$false;$localStateFailure=$_}'){$problems.Add('LocalState')}
    if($code -cnotmatch 'function Write-IsolationReceipt\(\$historyGuard,\$isolation\) \{\s+\$historyFailure=\$null\s+try \{ Assert-WindowsHarnessHistoryGuard -Guard \$historyGuard \} catch \{ \$historyFailure=\$_ \}\s+\$isolation\.HistoryUnchanged=\$null -eq \$historyFailure\s+Save-Receipt ''isolation\.json'' \$isolation\s+if\(\$historyFailure\)\{throw \$historyFailure\}'){$problems.Add('HistoryCheck')}
    if($code -cnotmatch 'function Assert-ClipboardSequence\(\$clipboardBefore,\$clipboardAfter\) \{\s+if\(\$clipboardBefore -ne \$clipboardAfter\)\{throw'){$problems.Add('ClipboardCheck')}
    # Fixture here-strings are later written as scripts: scan ALL original text.
    if($Text -match '(?i)\b(?:Start-Process|Invoke-Item|Invoke-Expression|iex|Set-Clipboard|Get-Clipboard|Import-Certificate|Set-AuthenticodeSignature)\b|--clobber|gh\s+release\s+(?:create|edit|upload)|Remove-Item|\[System\.Windows\.Forms\.Clipboard\]'){ $problems.Add('ForbiddenOperation') }
    return @($problems.ToArray())
}
function Get-ClipboardHelperProblems([string] $Text,[switch] $Hosted) {
    # Preserve offsets while masking C# comments and literals. A string containing
    # a guarded call is data, and preprocessor branches are never admitted here.
    $lex='(?s)/\*.*?\*/|//[^\r\n]*|@"(?:""|[^"])*"|"(?:\\.|[^"\\])*"|''(?:\\.|[^''\\])*'''
    $structure=[regex]::Replace($Text,$lex,{param($m) [regex]::Replace($m.Value,'[^\r\n]',' ')})
    $code=[regex]::Replace($Text,$lex,{param($m) if($m.Value.StartsWith('//') -or $m.Value.StartsWith('/*')){[regex]::Replace($m.Value,'[^\r\n]',' ')}else{$m.Value}})
    $requirements=if($Hosted){[ordered]@{
        HostedEnvironment='if\(!String.Equals\(Environment.GetEnvironmentVariable\("GITHUB_ACTIONS"\),"true",StringComparison.Ordinal\) \|\|\s*!String.Equals\(Environment.GetEnvironmentVariable\("RUNNER_ENVIRONMENT"\),"github-hosted",StringComparison.Ordinal\)\)\s*throw'
        HostedStation='!String.Equals\(ObjectName\(GetProcessWindowStation\(\)\),"WinSta0",StringComparison.OrdinalIgnoreCase\)'
        HostedDesktop='!desktop.StartsWith\("noctty-hw-",StringComparison.Ordinal\) \|\| !Guid.TryParseExact'
        HostedOpen='RequireHostedWinSta0\(\); if\(!OpenClipboard\(window\)\)'
        HostedEmpty='RequireHostedWinSta0\(\); if\(!EmptyClipboard\(\)\)'
        HostedSet='RequireHostedWinSta0\(\); if\(SetClipboardData\(13,memory\)==IntPtr.Zero\)'
        HostedClose='memory=IntPtr.Zero; RequireHostedWinSta0\(\); CloseClipboard\(\);'
        HostedFinallyClose='if\(opened\)\{RequireHostedWinSta0\(\);CloseClipboard\(\);\}'
        HostedBefore='RequireHostedWinSta0\(\); fact.Before=GetClipboardSequenceNumber\(\);'
        HostedAfter='RequireHostedWinSta0\(\); fact.After=GetClipboardSequenceNumber\(\);'
    }}else{[ordered]@{
        FreshStation='station=CreateWindowStationW\(null,0,0x000F037F,IntPtr.Zero\);'
        StationIdentity='GetProcessWindowStation\(\) != station'
        NotWinSta0='String.Equals\(name.ToString\(\), "WinSta0", StringComparison.OrdinalIgnoreCase\)'
        NonemptyStation='name.Length == 0'
        StationSwitch='if\(!SetProcessWindowStation\(station\)\) throw'
        ThreadSwitch='if\(!SetThreadDesktop\(desktop\)\) throw'
        PrivateOpen='RequirePrivate\(station\); if\(!OpenClipboard\(window\)\)'
        PrivateEmpty='RequirePrivate\(station\); if\(!EmptyClipboard\(\)\)'
        PrivateSet='RequirePrivate\(station\); if\(SetClipboardData\(13,memory\)==IntPtr.Zero\)'
        PrivateClose='memory=IntPtr.Zero; RequirePrivate\(station\); CloseClipboard\(\);'
        PrivateFinallyClose='if\(opened\) \{ RequirePrivate\(station\); CloseClipboard\(\); \}'
        PrivateBefore='RequirePrivate\(station\); fact.Before=GetClipboardSequenceNumber\(\);'
        PrivateAfter='RequirePrivate\(station\); fact.After=GetClipboardSequenceNumber\(\);'
    }}
    $problems=[Collections.Generic.List[string]]::new()
    $gatePattern=if($Hosted){'(?s)static void RequireHostedWinSta0\(\) \{.*?\n    \}'}else{'(?s)static void RequirePrivate\(IntPtr station\) \{.*?\n    \}'}
    $expectedGate=if($Hosted){
        'static void RequireHostedWinSta0() { if(!String.Equals(Environment.GetEnvironmentVariable("GITHUB_ACTIONS"),"true",StringComparison.Ordinal) || !String.Equals(Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT"),"github-hosted",StringComparison.Ordinal)) throw new Exception("Hosted-only clipboard control"); string desktop=ObjectName(GetThreadDesktop(GetCurrentThreadId())); Guid id; if(!String.Equals(ObjectName(GetProcessWindowStation()),"WinSta0",StringComparison.OrdinalIgnoreCase) || !desktop.StartsWith("noctty-hw-",StringComparison.Ordinal) || !Guid.TryParseExact(desktop.Substring(10),"N",out id)) throw new Exception("Hosted private desktop identity check failed"); }'
    }else{
        'static void RequirePrivate(IntPtr station) { var name=new StringBuilder(256); int needed; if (station == IntPtr.Zero || GetProcessWindowStation() != station || !GetUserObjectInformationW(station, 2, name, 512, out needed) || name.Length == 0 || String.Equals(name.ToString(), "WinSta0", StringComparison.OrdinalIgnoreCase)) throw new Exception("Private station identity check failed"); }'
    }
    $gates=[regex]::Matches($structure,$gatePattern)
    $gate=if($gates.Count -eq 1){$code.Substring($gates[0].Index,$gates[0].Length)}else{''}
    foreach($entry in $requirements.GetEnumerator()){
        $scope=if($entry.Key -in @('HostedEnvironment','HostedStation','HostedDesktop','StationIdentity','NotWinSta0','NonemptyStation')){$gate}else{$structure}
        if($scope -cnotmatch $entry.Value){$problems.Add($entry.Key)}
    }
    if($gates.Count -ne 1 -or -not [string]::Equals([regex]::Replace($gate,'[ \t\r\n]+',' '),$expectedGate,[StringComparison]::Ordinal)){$problems.Add('CompleteStationGate')}
    if($structure -match '(?m)^\s*#\s*(?:if|define)\b'){$problems.Add('Preprocessor')}
    if($Text -match '\$@?"|@\$"|"""'){$problems.Add('UnsupportedLiteral')}
    foreach($entry in (@{OpenClipboard=2;EmptyClipboard=2;SetClipboardData=2;CloseClipboard=3;GetClipboardSequenceNumber=3}).GetEnumerator()){
        if([regex]::Matches($structure,('\b'+$entry.Key+'\s*\(')).Count -ne $entry.Value){$problems.Add('ClipboardCallCount')}
    }
    if($structure -match '\b(?:GetClipboardData|EnumClipboardFormats)\s*\('){$problems.Add('ClipboardContentRead')}
    if($structure -match '\bEntryPoint\s*='){$problems.Add('NativeAlias')}
    return @($problems.ToArray())
}
$source=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'direct-update-acceptance.ps1') -Raw
$issues=@(Get-DirectUpdateProblems $source)
if($issues.Count){throw "Direct update admission failed: $($issues -join ', ')"}
# Exercise only the two pure comparisons, with no real profile or Shell data.
function Test-LocalStateVerdict($Text) {
    $root=[scriptblock]::Create($Text).Ast
    foreach($name in 'Get-NocttyJumpList','Assert-LocalState'){
        $defs=@($root.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq $name })
        if($defs.Count -ne 1){throw "Missing unique $name"}
        . ([scriptblock]::Create($defs[0].Extent.Text))
    }
    $before=@{Exists=$true;Hash='a';Modified='t'}
    $jump=@{Path='c2214d6ebc43ff3f.customDestinations-ms';Written='a'}
    if(-not (Assert-LocalState $before $before @($jump) @($jump,@{Path='other';Written='b'}))){return $false}
    foreach($case in @(
        @(@{Exists=$false;Hash='a';Modified='t'},@($jump)),
        @(@{Exists=$true;Hash='b';Modified='t'},@($jump)),
        @(@{Exists=$true;Hash='a';Modified='u'},@($jump)),
        @($before,@()),
        @($before,@(@{Path=$jump.Path;Written='b'}))
    )){
        try{$null=Assert-LocalState $before $case[0] @($jump) $case[1]; return $false}
        catch {if($_.Exception.Message -notlike 'Real startup or jump-list state changed*'){throw}}
    }
    return $true
}
if(-not (Test-LocalStateVerdict $source) -or (Test-LocalStateVerdict $source.Replace('if(-not $unchanged -or $jumpChanges.Count)', 'if($false)'))){
    throw 'Local state comparison did not distinguish a changed startup record or jump list.'
}
foreach($control in @(
    @('InstalledStubCall', 'Assert-InstalledStub $result (Join-Path $script:install ''ghostty-vt.dll'')', 'if($false){Assert-InstalledStub $result (Join-Path $script:install ''ghostty-vt.dll'')}'),
    @('IsolationRewrite', '$isolation=@{ Desktop=', '$localStateUnchanged=$true; $isolation=@{ Desktop='),
    @('IsolationRewrite', '$isolation=@{ Desktop=', '$realStartupChanged=$false; $isolation=@{ Desktop='),
    @('IsolationFields', 'ClipboardAfter=$clipboardAfter;', 'ClipboardAfter=$clipboardBefore;'),
    @('IsolationFields', 'LocalStateUnchanged=$localStateUnchanged;', 'LocalStateUnchanged=$true;'),
    @('IsolationFields', 'if($realStartupChanged -eq $true)', 'if($false)'),
    @('LocalBefore', '$startupBefore=Startup-Fingerprint', '$startupBefore=$null'),
    @('LocalBefore', '$jumpsBefore=@(Get-NocttyJumpList @(Jump-List-Files))', '$jumpsBefore=@()'),
    @('IsolationRewrite', 'Write-IsolationReceipt $historyGuard $isolation', '$localStateFailure=$null;Write-IsolationReceipt $historyGuard $isolation'),
    @('IsolationRewrite', 'if($historyFailure){throw $historyFailure}', '$historyFailure=$null;if($historyFailure){throw $historyFailure}'),
    @('IsolationRewrite', 'Assert-HostedClipboardControl $fact $parentBefore $parentAfter', '$parentAfter=$fact.After;Assert-HostedClipboardControl $fact $parentBefore $parentAfter'),
    @('HistoryStart', 'Start-WindowsHarnessHistoryGuard -Harness ''direct-update-acceptance''', 'Start-WindowsHarnessHistoryGuard -Harness ''direct-update-acceptance'' -Paths $Run'),
    @('HistoryCheck', 'Assert-WindowsHarnessHistoryGuard -Guard $historyGuard', '$null'),
    @('HistoryCheck', 'throw $historyFailure', '$null'),
    @('DefaultCall', 'Assert-NoDefaultWindows $job', '$null'),
    @('DefaultPositiveCall', 'Invoke-DefaultOraclePositive $pwsh', '$null'),
    @('DefaultPositiveVerdict', 'if(-not $detected -or -not $refused){throw ''Default oracle positive control failed''}', '$null'),
    @('DriverProfile', 'Assert-DriverProfile $env:LOCALAPPDATA $env:APPDATA $Run', '$true'),
    @('HostedOnly', '$env:RUNNER_ENVIRONMENT -ceq ''github-hosted''', '$true'),
    @('HostedOnly', '$env:RUNNER_ENVIRONMENT -ceq ''github-hosted''', '$env:RUNNER_ENVIRONMENT -ceq ''github-hosted''; [bool]$ephemeral=$true'),
    @('HostedOnly', '$env:RUNNER_ENVIRONMENT -ceq ''github-hosted''', '$env:RUNNER_ENVIRONMENT -ceq ''github-hosted''; $script:Ephemeral=$true'),
    @('PrivateClipboardCall', 'Invoke-ClipboardPositive $pwsh $job $DesktopName', '$null'),
    @('HostedSamples', '$parentAfter=[HiddenWin]::GetClipboardSequenceNumber()', '$parentAfter=$parentBefore'),
    @('HostedSamples', 'Assert-HostedClipboardControl $fact $parentBefore $parentAfter', '$null'),
    @('HostedVerdict', '$Before -eq $After -or ', ''),
    @('IsolationVerdict', 'Invoke-HostedClipboardPositive $pwsh', '$null'),
    @('LocalState', 'Assert-LocalState $startupBefore $startupAfter $jumpsBefore @(Get-NocttyJumpList @(Jump-List-Files))', '$true'),
    @('IsolationVerdict', 'if($localStateFailure){throw $localStateFailure}', '$null'),
    @('HistoryCheck', 'Assert-WindowsHarnessHistoryGuard -Guard $historyGuard', 'Assert-WindowsHarnessHistoryGuard -Guard $other'),
    @('IsolationRewrite', 'Write-IsolationReceipt $historyGuard $isolation', '$clipboardAfter=$clipboardBefore; Write-IsolationReceipt $historyGuard $isolation'),
    @('IsolationRewrite', 'Write-IsolationReceipt $historyGuard $isolation', '[uint32]$local:clipboardAfter=$clipboardBefore; Write-IsolationReceipt $historyGuard $isolation'),
    @('ClipboardBefore', '$clipboardBefore=[HiddenWin]::GetClipboardSequenceNumber()', '$clipboardBefore=0'),
    @('IsolationChecks', '$clipboardAfter=[HiddenWin]::GetClipboardSequenceNumber()', '$clipboardAfter=$clipboardBefore'),
    @('IsolationChecks', 'Write-IsolationReceipt $historyGuard $isolation', 'Write-IsolationReceipt $null $isolation'),
    @('IsolationChecks', 'Assert-ClipboardSequence $clipboardBefore $clipboardAfter', 'Assert-ClipboardSequence $clipboardBefore $clipboardBefore'),
    @('ClipboardCheck', 'if($clipboardBefore -ne $clipboardAfter)', 'if($false)'),
    @('IsolationRewrite', 'Write-IsolationReceipt $historyGuard $isolation', '[void]([ref]$clipboardBefore); Write-IsolationReceipt $historyGuard $isolation')
)){
    $mutated=$source.Replace($control[1],$control[2])
    if(@(Get-DirectUpdateProblems $mutated) -cnotcontains $control[0]){throw "Direct update admission missed $($control[0]) mutation"}
}
$hostCheck='$env:RUNNER_ENVIRONMENT -ceq ''github-hosted'''
foreach($case in @(
    @('HostedOnly', 'foreach($ephemeral in $true) {}'),
    @('HostedOnly', '[void]([ref]$ephemeral)'),
    @('HostedOnly', '$script:ephemeral++'),
    @('IndirectWrite', 'Set-Variable ephemeral $true'),
    @('IndirectWrite', '(Get-Variable ephemeral).Value=$true'),
    @('IndirectWrite', '(gv ephemeral).Value=$true'),
    @('IndirectWrite', 'set ephemeral $true'),
    @('IndirectWrite', 'New-Variable -Name ephemeral -Value $true -Force'),
    @('IndirectWrite', 'Write-Output $true -OutVariable ephemeral'),
    @('IndirectWrite', 'Write-Output $true -ov ephemeral'),
    @('IndirectWrite', '$p=@{OutVariable="ephemeral"}; Write-Output $false @p'),
    @('IndirectWrite', 'Set-Item variable:ephemeral $true'),
    @('IndirectWrite', 'Invoke-Expression ''$ephemeral = $true'''),
    @('IndirectWrite', '$c = "Set-Variable"; & $c ephemeral $true'),
    @('IndirectWrite', '$ExecutionContext.SessionState.PSVariable.Set("ephemeral", $true)')
)){
    $mutated=$source.Replace($hostCheck,($hostCheck+'; '+$case[1]))
    if(@(Get-DirectUpdateProblems $mutated) -cnotcontains $case[0]){throw "Direct update admission missed $($case[0]) override"}
}
$privateSource=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'direct-update-clipboard-control.cs') -Raw
$hostedSource=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'direct-update-hosted-clipboard-control.cs') -Raw
$privateIssues=@(Get-ClipboardHelperProblems $privateSource)
$hostedIssues=@(Get-ClipboardHelperProblems $hostedSource -Hosted)
if($privateIssues.Count -or $hostedIssues.Count){throw "Clipboard helper baseline admission failed: private=$($privateIssues -join ','); hosted=$($hostedIssues -join ',')"}
$native=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'direct-update-ui.cs') -Raw
if($native -match '\b(?:SendInput|keybd_event|mouse_event|SetForegroundWindow|OpenClipboard|GetClipboardData|SetClipboardData)\s*\('){throw 'UI seam contains a forbidden real-input or clipboard operation'}
$global:LASTEXITCODE=0
