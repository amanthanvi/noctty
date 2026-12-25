#requires -Version 7.3
# Static admission controls for a harness that runs historical signed releases.
# No application, download, trust-store import or real-profile read occurs here.
[CmdletBinding()]
param()
$ErrorActionPreference='Stop'
function Get-DirectUpdateProblems([string] $Text) {
    $tokens=$null; $errors=$null
    $null=[Management.Automation.Language.Parser]::ParseInput($Text,[ref]$tokens,[ref]$errors)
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
        Profile='if\(-not \$isolated\)\{throw'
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
        ClipboardSupported='if\(-not \$fact.Supported -or -not \$fact.IsolatedStation -or -not \$fact.SequenceAdvanced\)\{throw'
    }
    $problems=[Collections.Generic.List[string]]::new()
    foreach($entry in $requirements.GetEnumerator()){if($code -cnotmatch $entry.Value){$problems.Add($entry.Key)}}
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
$privateSource=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'direct-update-clipboard-control.cs') -Raw
$hostedSource=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'direct-update-hosted-clipboard-control.cs') -Raw
$privateIssues=@(Get-ClipboardHelperProblems $privateSource)
$hostedIssues=@(Get-ClipboardHelperProblems $hostedSource -Hosted)
if($privateIssues.Count -or $hostedIssues.Count){throw "Clipboard helper baseline admission failed: private=$($privateIssues -join ','); hosted=$($hostedIssues -join ',')"}
$native=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'direct-update-ui.cs') -Raw
if($native -match '\b(?:SendInput|keybd_event|mouse_event|SetForegroundWindow|OpenClipboard|GetClipboardData|SetClipboardData)\s*\('){throw 'UI seam contains a forbidden real-input or clipboard operation'}
$global:LASTEXITCODE=0
