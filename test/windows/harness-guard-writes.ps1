using namespace System.Management.Automation.Language

# Count direct writes to isolation variables, including typed and scoped
# targets. Neither harness needs commands that assign variables indirectly.
function Get-HarnessGuardWrites($Root, [string[]] $Names) {
    $writes = @{}
    foreach ($name in $Names) { $writes[$name] = [Collections.Generic.List[Ast]]::new() }
    $writes.Indirect = $false
    $nodes = $Root.FindAll({
        param($n)
        $n -is [AssignmentStatementAst] -or $n -is [ForEachStatementAst] -or
            ($n -is [ConvertExpressionAst] -and $n.Type.TypeName.FullName -eq 'ref') -or
            ($n -is [UnaryExpressionAst] -and $n.TokenKind -in 'PlusPlus','MinusMinus','PostfixPlusPlus','PostfixMinusMinus') -or
            ($n -is [CommandAst] -and $n.GetCommandName() -match '(?:^|\\)(?:(?:Set|New|Remove|Clear)-Variable|sv|nv|rv|clv)$') -or
            ($n -is [CommandParameterAst] -and $n.ParameterName -match '^(?:[oewip]v$|(?:Out|Error|Warning|Information|Pipeline)V)')
    }, $true)
    foreach ($node in $nodes) {
        if ($node -is [CommandAst] -or $node -is [CommandParameterAst]) {
            $writes.Indirect = $true
            continue
        }
        $target = if ($node -is [AssignmentStatementAst]) { $node.Left }
                  elseif ($node -is [ForEachStatementAst]) { $node.Variable }
                  else { $node.Child }
        foreach ($variable in $target.FindAll({ param($v) $v -is [VariableExpressionAst] }, $true)) {
            $path = $variable.VariablePath
            $name = ($path.UserPath -split ':')[-1]
            if ($path.IsVariable -and $name -in $Names) { $writes[$name].Add($node) }
        }
    }
    return $writes
}
