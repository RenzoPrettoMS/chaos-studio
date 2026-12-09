# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

BeforeDiscovery {
    $entryPoints = @(
        'create-workspace/scripts/Invoke-CreateWorkspace.ps1'
        'setup-scenario/scripts/Invoke-SetupScenario.ps1'
        'run-scenario/scripts/Invoke-RunScenario.ps1'
        'start-chaos/scripts/Invoke-StartChaos.ps1'
        'chaos-impact/scripts/Invoke-ChaosImpact.ps1'
        'chaos-impact/scripts/Get-DiagnosticSettings.ps1'
        'chaos-impact/scripts/Get-MonitorSignals.ps1'
        'chaos-study/scripts/Invoke-ChaosStudy.ps1'
        'chaos-study-design/scripts/Invoke-ChaosStudyDesign.ps1'
        'chaos-study-scope/scripts/Invoke-ChaosStudyScope.ps1'
        'chaos-study-run/scripts/Invoke-ChaosStudyRun.ps1'
        'chaos-study-report/scripts/Invoke-ChaosStudyReport.ps1'
        'chaos-study-history/scripts/Invoke-ChaosStudyHistory.ps1'
    )
    $cases = foreach ($layout in 'plugin', 'imported', 'extended') {
        foreach ($entry in $entryPoints) { @{ Layout = $layout; Entry = $entry } }
    }
}

BeforeAll {
    Set-StrictMode -Version Latest
    $pluginRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..' '..'))
    $script:SourceSkills = Join-Path $pluginRoot 'skills'
    $script:Helpers = [ordered]@{
        'Ensure-AzLogin.ps1' = 'Ensure-AzLogin'
        'Invoke-AzChaos.ps1' = 'Invoke-AzChaos'
        'Invoke-AzRest.ps1' = 'Invoke-AzRest'
        'New-RunReport.ps1' = 'New-RunReport'
        'Rbac.ps1' = 'Grant-Reader'
        'Render.ps1' = 'Write-Card'
        'State.ps1' = 'Read-State'
        'Validate-AndFix.ps1' = 'Invoke-ValidateAndFix'
        'Wait-AzureLro.ps1' = 'Wait-AzureLro'
    }
    $script:Roots = @{
        plugin = Join-Path $TestDrive 'plugin' 'skills'
        imported = Join-Path $TestDrive 'runtime-content' 'skills' 'plugins' 'chaos-studio_startchaos' 'live'
        extended = Join-Path $TestDrive 'runtime-content' 'skills' 'extended' 'live'
    }
    foreach ($root in $script:Roots.Values) {
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        # Match the importer: copy each skill directory and its content, nothing
        # from the plugin root, and preserve sibling names.
        foreach ($skill in Get-ChildItem -LiteralPath $script:SourceSkills -Directory) {
            Copy-Item -LiteralPath $skill.FullName -Destination $root -Recurse
        }
    }
    Copy-Item -LiteralPath (Join-Path $pluginRoot 'scripts') -Destination (Split-Path $script:Roots.plugin) -Recurse
    Copy-Item -LiteralPath (Join-Path $pluginRoot 'plugin.json') -Destination (Split-Path $script:Roots.plugin)

    function Invoke-DependencyProbe {
        param([string]$Path, [string[]]$Commands)

        $shell = [powershell]::Create()
        try {
            # Fresh runspaces prevent an already-loaded function from masking
            # a missing file. Never invoke a workflow or an Azure helper.
            $null = $shell.AddScript({
                param($probe, $names)
                $ErrorActionPreference = 'Stop'
                function az { throw 'Azure CLI must not be invoked by packaging tests' }
                . $probe
                foreach ($name in $names) {
                    $command = Get-Command $name -CommandType Function -ErrorAction Stop
                    [pscustomobject]@{ name = $name; file = $command.ScriptBlock.File }
                }
            }).AddArgument($Path).AddArgument($Commands)
            $result = @($shell.Invoke())
            if ($shell.HadErrors) { throw ($shell.Streams.Error | Out-String) }
            return $result
        } finally {
            $shell.Dispose()
        }
    }

    function New-DependencyProbe {
        param([string]$Path)

        $tokens = $null
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
        if ($errors.Count) { throw ($errors | Out-String) }

        # Execute actual dependency expressions, not reimplemented path math.
        # Exclude parameter binding and all workflow code, including dry runs.
        $assignments = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left.Extent.Text -in @('$sharedDir', '$libDir', '$sharedLib', '$skillsRoot',
                '$designScript', '$scopeScript', '$runScript', '$reportScript')
        }, $true))
        $imports = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.CommandAst] -and
            $node.InvocationOperator -eq [Management.Automation.Language.TokenKind]::Dot -and
            $node.Extent.Text -notmatch '\$using:'
        }, $true))
        $statements = @($assignments) + @($imports)
        $body = ($statements | Sort-Object { $_.Extent.StartOffset } | ForEach-Object { $_.Extent.Text }) -join "`n"
        $probe = Join-Path (Split-Path $Path) 'PackagingDependencyProbe.ps1'
        Set-Content -LiteralPath $probe -Value $body
        return $probe
    }
}

Describe 'Skill-local package dependencies' {
    It 'copies exactly the 12 skill directories and all their files, without plugin-root files' {
        $source = @(Get-ChildItem -LiteralPath $script:SourceSkills -Directory | Sort-Object Name)
        $source.Count | Should -Be 12
        foreach ($root in @($script:Roots.imported, $script:Roots.extended)) {
            $imported = @(Get-ChildItem -LiteralPath $root -Directory | Sort-Object Name)
            $imported.Name | Should -Be $source.Name
            Test-Path (Join-Path (Split-Path $root) 'scripts') | Should -BeFalse
            Test-Path (Join-Path (Split-Path $root) 'plugin.json') | Should -BeFalse
            foreach ($file in Get-ChildItem -LiteralPath $script:SourceSkills -File -Recurse) {
                $relative = [IO.Path]::GetRelativePath($script:SourceSkills, $file.FullName)
                (Get-FileHash (Join-Path $root $relative)).Hash |
                    Should -Be (Get-FileHash -LiteralPath $file.FullName).Hash
            }
        }
    }

    It 'loads actual dependencies for <Entry> in the <Layout> layout without running a workflow' -ForEach $cases {
        $root = $script:Roots[$Layout]
        $path = Join-Path $root $Entry
        $probe = New-DependencyProbe -Path $path
        try {
            $isStudy = $Entry -like 'chaos-study*'
            $commands = if ($isStudy -or $Entry -like 'start-chaos/*') {
                @('Ensure-AzLogin', 'Read-State', 'Write-Card')
            } elseif ($Entry -like 'chaos-impact/*') {
                @('Invoke-AzRest')
            } else {
                @('Read-State', 'Write-Card', 'Invoke-AzChaos')
            }
            $result = @(Invoke-DependencyProbe -Path $probe -Commands $commands)
            $result.Count | Should -Be @($commands).Count
            $expectedDir = [IO.Path]::GetFullPath((Join-Path $root 'start-chaos' 'scripts' 'shared'))
            foreach ($command in $result) {
                (Split-Path $command.file) | Should -Be $expectedDir
            }
        } finally {
            Remove-Item -LiteralPath $probe -Force
        }
    }

    It 'loads all nine canonical helpers and their transitive imports in every layout' {
        foreach ($root in $script:Roots.Values) {
            $shared = Join-Path $root 'start-chaos' 'scripts' 'shared'
            @(Get-ChildItem -LiteralPath $shared -File).Count | Should -Be 9
            foreach ($helper in $script:Helpers.Keys) {
                $path = Join-Path $shared $helper
                $result = @(Invoke-DependencyProbe -Path $path -Commands @($script:Helpers[$helper]))
                [IO.Path]::GetFullPath($result[0].file) | Should -Be ([IO.Path]::GetFullPath($path))
            }
        }
    }

    It 'keeps legacy plugin-root helper entry points bound to the same implementations' {
        foreach ($helper in $script:Helpers.Keys) {
            $path = Join-Path (Split-Path $script:Roots.plugin) 'scripts' $helper
            $result = @(Invoke-DependencyProbe -Path $path -Commands @($script:Helpers[$helper]))
            $result[0].file | Should -Be (Join-Path $script:Roots.plugin 'start-chaos' 'scripts' 'shared' $helper)
        }
    }

    It 'fails visibly if an installed start-chaos bundle is incomplete' {
        $helper = Join-Path $script:Roots.imported 'start-chaos' 'scripts' 'shared' 'State.ps1'
        $saved = "$helper.saved"
        Move-Item -LiteralPath $helper -Destination $saved
        try {
            $common = Join-Path $script:Roots.imported 'chaos-study' 'scripts' 'lib' 'Common.ps1'
            { Invoke-DependencyProbe -Path $common -Commands @('Ensure-AzLogin') } |
                Should -Throw '*required shared helper missing*'
            $entry = Join-Path $script:Roots.imported 'create-workspace' 'scripts' 'Invoke-CreateWorkspace.ps1'
            $probe = New-DependencyProbe -Path $entry
            try {
                { Invoke-DependencyProbe -Path $probe -Commands @('Read-State') } |
                    Should -Throw '*State.ps1*'
            } finally {
                Remove-Item -LiteralPath $probe -Force
            }
        } finally {
            Move-Item -LiteralPath $saved -Destination $helper
        }
    }

    It 'preserves standalone study-suite loading when start-chaos is not installed' {
        $root = Join-Path $TestDrive 'standalone'
        New-Item -ItemType Directory -Path $root | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:SourceSkills 'chaos-study') -Destination $root -Recurse
        $common = Join-Path $root 'chaos-study' 'scripts' 'lib' 'Common.ps1'
        @(Invoke-DependencyProbe -Path $common -Commands @('Get-ChaosStudySkillRoot', 'Write-Card')).Count |
            Should -Be 2
    }
}
