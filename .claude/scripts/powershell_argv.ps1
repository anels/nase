# Parse only: report the words of every command PowerShell finds in one text, and what
# else in it can write or run something (`effects`).
# Stdin: the text as one JSON string. Stdout: base64 of UTF-8 JSON. Nothing is invoked.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$text = [string](ConvertFrom-Json -InputObject ([Console]::In.ReadToEnd()))
$errors = $null
$tokens = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
$nodes = $ast.FindAll({ $true }, $true)
function Get-Word($element) {
    switch ($element.GetType().Name) {
        'StringConstantExpressionAst' { return @{ kind = 'constant'; value = $element.Value; text = $element.Extent.Text } }
        'ConstantExpressionAst' { return @{ kind = 'constant'; value = $element.Extent.Text; text = $element.Extent.Text } }
        'ExpandableStringExpressionAst' {
            $kind = 'constant'
            if ($element.NestedExpressions.Count) { $kind = 'expandable' }
            return @{ kind = $kind; value = $element.Value; text = $element.Extent.Text }
        }
        'CommandParameterAst' {
            $argument = $element.Argument
            if ($null -eq $argument) { return @{ kind = 'constant'; value = $element.Extent.Text; text = $element.Extent.Text } }
            $head = '-' + $element.ParameterName + ':'
            $tail = Get-Word $argument
            $adjacent = $argument.Extent.StartOffset -eq ($element.Extent.StartOffset + $head.Length)
            if ($adjacent -and $tail.kind -ne 'other') {
                # PowerShell passes `-name:` and a joined string as one argument.
                return @{ kind = $tail.kind; value = $head + $tail.value; text = $element.Extent.Text }
            }
            return @(@{ kind = 'constant'; value = $head; text = $head }, $tail)
        }
        default {
            $block = $element.GetType().Name -eq 'ScriptBlockExpressionAst'
            return @{ kind = 'other'; value = $null; text = $element.Extent.Text; block = $block }
        }
    }
}
# Any other type runs its constructor: `[IO.StreamWriter]'a.txt'` empties the file.
$plainTypes = 'array', 'bool', 'byte', 'char', 'datetime', 'decimal', 'double', 'float', 'guid',
    'hashtable', 'int', 'int32', 'int64', 'ipaddress', 'long', 'object', 'ordered', 'pscustomobject',
    'psobject', 'regex', 'single', 'string', 'switch', 'timespan', 'uint32', 'uint64', 'uri', 'version', 'xml'
function Test-PlainType($type) { $plainTypes -contains ($type.FullName -replace '(\[\])+$') }
function Test-PropertyTarget($target) {
    switch ($target.GetType().Name) {
        'MemberExpressionAst' { return $true }
        'ArrayLiteralAst' { return [bool]@($target.Elements | Where-Object { Test-PropertyTarget $_ }).Count }
        'ParenExpressionAst' { return Test-PropertyTarget $target.Pipeline }
        'PipelineAst' { return [bool]@($target.PipelineElements | Where-Object { Test-PropertyTarget $_ }).Count }
        'CommandExpressionAst' { return Test-PropertyTarget $target.Expression }
        { $_ -in 'ConvertExpressionAst', 'AttributedExpressionAst' } { return Test-PropertyTarget $target.Child }
        default { return $false }
    }
}
function Get-Effect($node) {
    switch ($node.GetType().Name) {
        'InvokeMemberExpressionAst' { return 'call' }
        'FileRedirectionAst' {
            $to = $node.Location
            $isNull = $to.GetType().Name -eq 'VariableExpressionAst' -and $to.VariablePath.UserPath -eq 'null'
            if (-not $isNull) { return 'file' }
        }
        'VariableExpressionAst' {
            # `${C:/a.txt} = 1` writes that file, and `$alias:x = 1` sets an alias.
            $path = $node.VariablePath
            if ($path.IsDriveQualified -and $path.DriveName -notin 'env', 'variable') { return 'drive' }
        }
        'AssignmentStatementAst' { if (Test-PropertyTarget $node.Left) { return 'property' } }
        'UnaryExpressionAst' {
            if ("$($node.TokenKind)" -match 'PlusPlus|MinusMinus' -and (Test-PropertyTarget $node.Child)) { return 'property' }
        }
        'TypeConstraintAst' {
            $caught = $node.Parent.GetType().Name -eq 'CatchClauseAst'
            if (-not $caught -and -not (Test-PlainType $node.TypeName)) { return 'cast' }
        }
        'BinaryExpressionAst' {
            if ("$($node.Operator)" -eq 'As') {
                $type = $node.Right
                if ($type.GetType().Name -ne 'TypeExpressionAst' -or -not (Test-PlainType $type.TypeName)) { return 'cast' }
            }
        }
    }
}
$effects = New-Object System.Collections.ArrayList
$commands = New-Object System.Collections.ArrayList
foreach ($node in $nodes) {
    $effect = Get-Effect $node
    if ($effect -and $effects -notcontains $effect) { [void]$effects.Add($effect) }
    if ($node -isnot [System.Management.Automation.Language.CommandAst]) { continue }
    $words = New-Object System.Collections.ArrayList
    foreach ($element in $node.CommandElements) {
        foreach ($word in @(Get-Word $element)) { [void]$words.Add($word) }
    }
    [void]$commands.Add(@{ words = $words.ToArray() })
}
$result = @{ errors = @($errors).Count; commands = $commands.ToArray(); effects = $effects.ToArray() }
$json = ConvertTo-Json -InputObject $result -Depth 6 -Compress
[Console]::Out.Write([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)))
