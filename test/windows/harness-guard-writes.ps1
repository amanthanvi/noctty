using namespace System.Management.Automation.Language

# Count direct writes to isolation variables, including typed and scoped
# targets. Neither harness needs commands that assign variables indirectly.
function Get-HarnessGuardWrites($Root, [string[]] $Names) {
    $writes = @{}
    foreach ($name in $Names) { $writes[$name] = [Collections.Generic.List[Ast]]::new() }
    $writes.Indirect = $false
    # The only computed command targets are two callbacks, 7-Zip and
    # paths assembled for the harness libraries and OpenSSH tools.
    $targets = @(
        '$Start', '$Predicate', '$seven',
        '(Join-Path $PSScriptRoot ''hidden-win11-lib.ps1'')',
        '(Join-Path $PSScriptRoot ''..\..\scripts\signing-trust.ps1'')',
        '(Join-Path $PSScriptRoot ''hidden-win11-local-lib.ps1'')',
        '(Join-Path $PSScriptRoot ''..\..\scripts\windows-harness-history.ps1'')',
        '(Join-Path $openssh ''ssh-keygen.exe'')',
        '(Join-Path $openssh ''ssh.exe'')'
    )
    $nodes = $Root.FindAll({
        param($n)
        if ($n -is [CommandAst]) {
            $command = $n.GetCommandName()
            if (-not $command) { return $n.CommandElements[0].Extent.Text -notin $targets }
            # Get-Variable returns a writable PSVariable, even with a bare name.
            return $command -match '(?:^|\\)(?:(?:Get|Set|New|Remove|Clear)-Variable|gv|set|sv|nv|rv|clv|Invoke-Expression|iex|Set-Item|si)$'
        }
        if ($n -is [VariableExpressionAst]) {
            return $n.Splatted -or $n.VariablePath.UserPath -match '^(?:(?:global:|local:|script:)?ExecutionContext$|variable:)'
        }
        if ($n -is [StringConstantExpressionAst] -or $n -is [ExpandableStringExpressionAst]) {
            return $n.Value -match '^(?:Microsoft\.PowerShell\.Core\\)?Variable:'
        }
        $n -is [AssignmentStatementAst] -or $n -is [ForEachStatementAst] -or
            ($n -is [ConvertExpressionAst] -and $n.Type.TypeName.FullName -eq 'ref') -or
            ($n -is [UnaryExpressionAst] -and $n.TokenKind -in 'PlusPlus','MinusMinus','PostfixPlusPlus','PostfixMinusMinus') -or
            ($n -is [CommandParameterAst] -and $n.ParameterName -match '^(?:[oewip]v$|(?:Out|Error|Warning|Information|Pipeline)V)')
    }, $true)
    foreach ($node in $nodes) {
        $target = if ($node -is [AssignmentStatementAst]) { $node.Left }
                  elseif ($node -is [ForEachStatementAst]) { $node.Variable }
                  elseif ($node -is [ConvertExpressionAst] -or $node -is [UnaryExpressionAst]) { $node.Child }
                  else { $writes.Indirect = $true; continue }
        foreach ($variable in $target.FindAll({ param($v) $v -is [VariableExpressionAst] }, $true)) {
            $path = $variable.VariablePath
            $name = ($path.UserPath -split ':')[-1]
            if ($path.IsVariable -and $name -in $Names) { $writes[$name].Add($node) }
        }
    }
    return $writes
}
