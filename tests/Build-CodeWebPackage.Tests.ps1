Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Describe 'Code Collaboration Web package and local loader contract' {
    BeforeAll {
        $script:ConsumerRoot = Split-Path -Parent $PSScriptRoot
        $script:BuilderPath = Join-Path $script:ConsumerRoot 'scripts/build-code-web-package.ps1'
        $script:PwshPath = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source

        function Write-TestJson {
            param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [object] $Value)
            $parent = Split-Path -Parent $Path
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
            $json = (($Value | ConvertTo-Json -Depth 20) -replace "`r`n", "`n") + "`n"
            [System.IO.File]::WriteAllText($Path, $json, [System.Text.UTF8Encoding]::new($false))
        }

        function Get-TestSha256 {
            param([Parameter(Mandatory)] [byte[]] $Bytes)
            return ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::HashData($Bytes))).Replace('-', '').ToLowerInvariant()
        }

        function Invoke-TestGit {
            param([Parameter(Mandatory)] [string] $RepositoryPath, [Parameter(Mandatory)] [string[]] $Arguments)
            $git = (Get-Command git -CommandType Application | Select-Object -First 1).Source
            $process = [System.Diagnostics.Process]::new()
            $process.StartInfo = [System.Diagnostics.ProcessStartInfo]::new()
            $process.StartInfo.FileName = $git
            $process.StartInfo.UseShellExecute = $false
            $process.StartInfo.RedirectStandardOutput = $true
            $process.StartInfo.RedirectStandardError = $true
            $process.StartInfo.ArgumentList.Add('-c')
            $process.StartInfo.ArgumentList.Add("safe.directory=$RepositoryPath")
            $process.StartInfo.ArgumentList.Add('-C')
            $process.StartInfo.ArgumentList.Add($RepositoryPath)
            foreach ($argument in $Arguments) { $process.StartInfo.ArgumentList.Add($argument) }
            if (-not $process.Start()) { throw 'Could not start Git for a fixture.' }
            $stdoutTask = $process.StandardOutput.ReadToEndAsync()
            $stderrTask = $process.StandardError.ReadToEndAsync()
            $process.WaitForExit()
            $exitCode = $process.ExitCode
            $stdout = $stdoutTask.GetAwaiter().GetResult()
            $stderr = $stderrTask.GetAwaiter().GetResult()
            $process.Dispose()
            if ($exitCode -ne 0) { throw "Git fixture command failed: $stderr" }
            return [pscustomobject]@{ exitCode = $exitCode; stdout = $stdout; stderr = $stderr }
        }

        function Get-BuilderFunctionDefinitions {
            param([Parameter(Mandatory)] [string[]] $Names)
            $source = Get-Content -Raw -LiteralPath $script:BuilderPath
            $definitions = [System.Collections.Generic.List[string]]::new()
            foreach ($name in $Names) {
                $pattern = "(?ms)^function $([System.Text.RegularExpressions.Regex]::Escape($name)) \{.*?^\}"
                $match = [System.Text.RegularExpressions.Regex]::Match($source, $pattern)
                if (-not $match.Success) { throw "Builder function '$name' was not found." }
                $definitions.Add($match.Value)
            }
            return [string]::Join([Environment]::NewLine, $definitions.ToArray())
        }

        function Read-TestZipEntry {
            param([Parameter(Mandatory)] [System.IO.Compression.ZipArchiveEntry] $Entry)
            $stream = $Entry.Open()
            try {
                $memory = [System.IO.MemoryStream]::new()
                $stream.CopyTo($memory)
                return ,$memory.ToArray()
            }
            finally { $stream.Dispose() }
        }

        function Get-TestZipInventory {
            param([Parameter(Mandatory)] [string] $Path)
            Add-Type -AssemblyName System.IO.Compression
            $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
            try {
                return @($zip.Entries | ForEach-Object {
                    $bytes = Read-TestZipEntry -Entry $_
                    [pscustomobject]@{ path = [string]$_.FullName; bytes = [long]$bytes.Length; sha256 = Get-TestSha256 $bytes }
                })
            }
            finally { $zip.Dispose() }
        }

        function New-CodeFixture {
            param(
                [switch] $StaleContentHash,
                [switch] $MissingDependency,
                [switch] $DuplicateSkillId,
                [switch] $WrongSource,
                [switch] $WrongArchiveHash,
                [switch] $UnknownSchema,
                [switch] $MissingSkillMarkdown,
                [string[]] $ExtraArchivePaths = @(),
                [string[]] $DuplicateArchivePaths = @(),
                [switch] $AddSymlink,
                [switch] $SshCentralOrigin,
                [switch] $WrongCentralOrigin
            )

            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            $consumer = Join-Path $root 'consumer'
            $central = Join-Path $root 'central'
            $sourceArchive = Join-Path $root 'source.zip'
            $sourceCommit = '0b18e7f02d90e03c3b7b7b3268a5c18a206a761d'
            $sourceId = 'code-collaboration'
            $skillId = 'write-copilot-implementation-prompt'
            $sourcePath = "skills/$skillId"
            $targetPath = ".agents/skills/$skillId"
            $sourceRepository = 'https://github.com/SyuanTsai/Skill-Code-Collaboration.git'
            $centralRepository = 'https://github.com/SyuanTsai/SyuanTsai-AI-Instructions.git'
            $repositoryName = 'Skill-Code-Collaboration'
            $files = [ordered]@{
                'SKILL.md' = [System.Text.Encoding]::UTF8.GetBytes("---`nname: write-copilot-implementation-prompt`ndescription: Fixture prompt Skill`n---`n`n# Fixture Skill`n")
                'agents/openai.yaml' = [System.Text.Encoding]::UTF8.GetBytes("interface:`n  display_name: Fixture`n")
                'assets/icon.svg' = [System.Text.Encoding]::UTF8.GetBytes('<svg xmlns="http://www.w3.org/2000/svg"/>')
            }
            foreach ($path in $ExtraArchivePaths) { $files[$path] = [System.Text.Encoding]::UTF8.GetBytes("Fixture bytes for $path`n") }
            Add-Type -AssemblyName System.IO.Compression
            $file = [System.IO.File]::Open($sourceArchive, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try {
                $zip = [System.IO.Compression.ZipArchive]::new($file, [System.IO.Compression.ZipArchiveMode]::Create, $true)
                try {
                    foreach ($path in $files.Keys) {
                        if ($MissingSkillMarkdown -and [string]$path -ceq 'SKILL.md') { continue }
                        $entry = $zip.CreateEntry("$repositoryName-$sourceCommit/$sourcePath/$path", [System.IO.Compression.CompressionLevel]::Optimal)
                        $entry.LastWriteTime = [DateTimeOffset]::new(2026, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
                        $stream = $entry.Open()
                        try { $stream.Write($files[$path], 0, $files[$path].Length) } finally { $stream.Dispose() }
                    }
                    foreach ($path in $DuplicateArchivePaths) {
                        $entry = $zip.CreateEntry("$repositoryName-$sourceCommit/$sourcePath/$path")
                        $stream = $entry.Open()
                        try { $bytes = [System.Text.Encoding]::UTF8.GetBytes('duplicate entry fixture'); $stream.Write($bytes, 0, $bytes.Length) }
                        finally { $stream.Dispose() }
                    }
                    if ($AddSymlink) {
                        $entry = $zip.CreateEntry("$repositoryName-$sourceCommit/$sourcePath/linked-file")
                        $entry.ExternalAttributes = (0xA000 -shl 16)
                        $stream = $entry.Open()
                        try { $bytes = [System.Text.Encoding]::UTF8.GetBytes('link target'); $stream.Write($bytes, 0, $bytes.Length) }
                        finally { $stream.Dispose() }
                    }
                }
                finally { $zip.Dispose() }
            }
            finally { $file.Dispose() }

            $sourceInventory = @($files.Keys | Where-Object { -not ($MissingSkillMarkdown -and [string]$_ -ceq 'SKILL.md') } | ForEach-Object {
                [pscustomobject]@{ path = [string]$_; sha256 = Get-TestSha256 $files[$_] }
            })
            $paths = [string[]]@($sourceInventory | ForEach-Object { [string]$_.path })
            [System.Array]::Sort($paths, [System.StringComparer]::Ordinal)
            $hashByPath = @{}
            foreach ($item in $sourceInventory) { $hashByPath[[string]$item.path] = [string]$item.sha256 }
            $inventoryText = [string]::Concat(@($paths | ForEach-Object { "$sourcePath/$_`t$($hashByPath[$_])`n" }))
            $contentHash = Get-TestSha256 ([System.Text.Encoding]::UTF8.GetBytes($inventoryText))
            if ($StaleContentHash) { $contentHash = '0' * 64 }
            $archiveHash = (Get-FileHash -LiteralPath $sourceArchive -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($WrongArchiveHash) { $archiveHash = '0' * 64 }

            $dependencyList = @()
            if ($MissingDependency) {
                $dependencyList = @([ordered]@{
                    skillId = 'configure-code-collaboration'
                    type = 'hard'
                    condition = $null
                    fallback = $null
                })
            }
            $workSkill = [ordered]@{
                id = $skillId
                group = $sourceId
                source = [ordered]@{ sourceId = $sourceId; sourcePath = $sourcePath; targetPath = $targetPath }
                profiles = @('code-collaboration')
                compatibility = [ordered]@{ platforms = @('any'); shells = @(); requiredCapabilities = @(); anyOfCapabilities = @() }
                dependencies = $dependencyList
                lifecycle = [ordered]@{ status = 'active'; aliases = @() }
            }
            $catalogRepository = if ($WrongSource) { 'https://github.com/example/Elsewhere.git' } else { $sourceRepository }
            $catalogSkills = @($workSkill)
            if ($DuplicateSkillId) { $catalogSkills += $workSkill }
            $schema = if ($UnknownSchema) { 99 } else { 2 }
            $catalog = [ordered]@{
                schemaVersion = 2
                catalogId = 'syuantsai-agent-skills'
                sources = @([ordered]@{ id = $sourceId; repository = $catalogRepository })
                profiles = @([ordered]@{ id = 'code-collaboration'; description = 'Fixture'; default = $false; includes = @($skillId); excludes = @() })
                skills = $catalogSkills
            }
            $pins = [ordered]@{
                schemaVersion = 1
                catalogId = 'syuantsai-agent-skills'
                sources = @([ordered]@{ id = $sourceId; requestedRef = 'main'; requestedRefType = 'branch'; resolvedCommit = $sourceCommit; resolvedVersion = 'main@0b18e7f0' })
            }
            $catalogPath = Join-Path $central 'catalog/skills-catalog.json'
            $pinsPath = Join-Path $central 'catalog/skills-catalog.sources.json'
            $lockPath = Join-Path $central 'catalog/skills-catalog-lock.json'
            Write-TestJson $catalogPath $catalog
            Write-TestJson $pinsPath $pins
            $catalogHash = (Get-FileHash -LiteralPath $catalogPath -Algorithm SHA256).Hash.ToLowerInvariant()
            $lockSkills = @([ordered]@{ id = $skillId; sourceId = $sourceId; sourcePath = $sourcePath; contentSha256 = $contentHash; targetPath = $targetPath })
            if ($DuplicateSkillId) { $lockSkills += $lockSkills[0] }
            $lock = [ordered]@{
                schemaVersion = $schema
                catalogId = 'syuantsai-agent-skills'
                catalogSha256 = $catalogHash
                sources = @([ordered]@{ id = $sourceId; repository = $(if ($WrongSource) { $catalogRepository } else { $sourceRepository }); requestedRef = 'main'; requestedRefType = 'branch'; resolvedCommit = $sourceCommit; resolvedVersion = 'main@0b18e7f0'; archiveSha256 = $archiveHash })
                skills = $lockSkills
            }
            Write-TestJson $lockPath $lock

            New-Item -ItemType Directory -Path $central -Force | Out-Null
            $null = Invoke-TestGit $central @('init', '--quiet', '--initial-branch=main')
            $null = Invoke-TestGit $central @('config', 'user.name', 'Fixture')
            $null = Invoke-TestGit $central @('config', 'user.email', 'fixture@example.test')
            $centralOrigin = if ($WrongCentralOrigin) { 'git@github.com:example/Elsewhere.git' } elseif ($SshCentralOrigin) { 'git@github.com:SyuanTsai/SyuanTsai-AI-Instructions.git' } else { $centralRepository }
            $null = Invoke-TestGit $central @('remote', 'add', 'origin', $centralOrigin)
            $null = Invoke-TestGit $central @('add', '--', 'catalog/skills-catalog.json', 'catalog/skills-catalog.sources.json', 'catalog/skills-catalog-lock.json')
            $null = Invoke-TestGit $central @('commit', '--quiet', '-m', 'fixture merged Lock')
            $centralCommit = ([string](Invoke-TestGit $central @('rev-parse', 'HEAD')).stdout).Trim()

            $selection = [ordered]@{
                schemaVersion = 1
                consumerId = 'chatgpt-web-code-collaboration'
                source = [ordered]@{ id = $sourceId; repository = $sourceRepository }
                allowlistedSkills = @($skillId)
                authority = [ordered]@{
                    repository = $centralRepository
                    commit = $centralCommit
                    catalogPath = 'catalog/skills-catalog.json'
                    sourcePinsPath = 'catalog/skills-catalog.sources.json'
                    lockPath = 'catalog/skills-catalog-lock.json'
                }
                packageOwnership = [ordered]@{ sourcePathPattern = 'skills/<skill-id>'; consumerMayCopySkillPackage = $false; sourceRevisionResolution = 'central-lock-only' }
            }
            $contract = [ordered]@{
                schemaVersion = 1
                host = 'chatgpt-web-work'
                skillId = $skillId
                historyAuthority = 'git-commit-and-central-lock'
                sourceAuthority = 'central-lock-only'
                upload = [ordered]@{ root = ''; inventoryPathBasis = 'repository-relative-source-path' }
                projection = [ordered]@{ root = $skillId; inventoryPathBasis = 'skill-relative-path' }
                loader = [ordered]@{ kind = 'local-filesystem-roundtrip'; existingOutput = 'refuse' }
                readback = [ordered]@{ root = $skillId; inventoryPathBasis = 'skill-relative-path'; source = 'installed-filesystem' }
            }
            Write-TestJson (Join-Path $consumer 'catalog/group-selection.json') $selection
            Write-TestJson (Join-Path $consumer 'catalog/local-projection-contract.json') $contract
            return [pscustomobject]@{ root = $root; consumer = $consumer; central = $central; archive = $sourceArchive; centralCommit = $centralCommit; sourceCommit = $sourceCommit; sourcePath = $sourcePath; skillId = $skillId; contentHash = $contentHash }
        }

        function Invoke-CodeBuilder {
            param([Parameter(Mandatory)] [object] $Fixture, [Parameter(Mandatory)] [string] $OutputDirectory)
            $builderPath = $script:BuilderPath
            if (Test-Path -LiteralPath $script:BuilderPath -PathType Leaf) {
                $builderPath = Join-Path $Fixture.consumer 'scripts/build-code-web-package.ps1'
                New-Item -ItemType Directory -Path (Split-Path -Parent $builderPath) -Force | Out-Null
                Copy-Item -LiteralPath $script:BuilderPath -Destination $builderPath -Force
            }
            $arguments = @('-NoLogo', '-NoProfile', '-File', $builderPath, '-CentralRepositoryPath', $Fixture.central, '-OutputDirectory', $OutputDirectory, '-SourceArchivePath', $Fixture.archive)
            $output = @(& $script:PwshPath @arguments 2>&1)
            return [pscustomobject]@{ exitCode = $LASTEXITCODE; output = ($output -join "`n") }
        }
    }

    # Scenario: A fixed central Lock and matching source archive are built twice, then installed and read back locally.
    # Purpose: Bind the upload and disk-readback inventories to one immutable source and ensure deterministic artifacts.
    It 'UnitT10_Builds a deterministic one-Skill package and local disk readback' {
        $fixture = New-CodeFixture
        $firstPath = Join-Path $fixture.root 'output-first'
        $secondPath = Join-Path $fixture.root 'output-second'
        $first = Invoke-CodeBuilder $fixture $firstPath
        $second = Invoke-CodeBuilder $fixture $secondPath
        $first.exitCode | Should -Be 0 -Because $first.output
        $second.exitCode | Should -Be 0 -Because $second.output
        $manifest = Get-Content -Raw -LiteralPath (Join-Path $firstPath 'package-manifest.json') | ConvertFrom-Json
        $manifest.centralAuthority.commit | Should -Be $fixture.centralCommit
        $manifest.source.commit | Should -Be $fixture.sourceCommit
        $manifest.source.contentSha256 | Should -Be $fixture.contentHash
        $manifest.allowlistedSkills | Should -HaveCount 1
        $manifest.allowlistedSkills[0] | Should -Be $fixture.skillId
        $manifest.projection.inventorySha256 | Should -Be $manifest.loaderReadback.inventorySha256
        $manifest.loaderReadback.status | Should -Be 'passed'
        $manifest.liveWebUploadExportVerified | Should -BeFalse
        (Get-FileHash -LiteralPath (Join-Path $firstPath 'upload.zip') -Algorithm SHA256).Hash | Should -Be (Get-FileHash -LiteralPath (Join-Path $secondPath 'upload.zip') -Algorithm SHA256).Hash
        (Get-FileHash -LiteralPath (Join-Path $firstPath 'readback.zip') -Algorithm SHA256).Hash | Should -Be (Get-FileHash -LiteralPath (Join-Path $secondPath 'readback.zip') -Algorithm SHA256).Hash

        $upload = @(Get-TestZipInventory -Path (Join-Path $firstPath 'upload.zip'))
        $uploadPaths = @($upload | ForEach-Object path | Sort-Object -CaseSensitive)
        $expectedUploadPaths = @($manifest.projection.inventory | ForEach-Object { ([string]$_.path).Substring($fixture.skillId.Length + 1) } | Sort-Object -CaseSensitive)
        $uploadPaths | Should -Be $expectedUploadPaths
        foreach ($item in $manifest.projection.inventory) {
            $relative = ([string]$item.path).Substring($fixture.skillId.Length + 1)
            $matched = @($upload | Where-Object { $_.path -ceq $relative })
            $matched | Should -HaveCount 1
            $matched[0].bytes | Should -Be $item.bytes
            $matched[0].sha256 | Should -Be $item.sha256
        }

        $readback = @(Get-TestZipInventory -Path (Join-Path $firstPath 'readback.zip'))
        $readbackPaths = @($readback | ForEach-Object path | Sort-Object -CaseSensitive)
        $expectedReadbackPaths = @($manifest.loaderReadback.inventory | ForEach-Object path | Sort-Object -CaseSensitive)
        $readbackPaths | Should -Be $expectedReadbackPaths
        foreach ($item in $manifest.loaderReadback.inventory) {
            $matched = @($readback | Where-Object { $_.path -ceq $item.path })
            $matched | Should -HaveCount 1
            $matched[0].bytes | Should -Be $item.bytes
            $matched[0].sha256 | Should -Be $item.sha256
        }
    }

    # Scenario: The selected source content differs from the content hash in the merged Lock.
    # Purpose: Stop stale or substituted package bytes before publishing a final output directory.
    It 'UnitT20_Fails closed on a stale source content hash' {
        $fixture = New-CodeFixture -StaleContentHash
        $output = Join-Path $fixture.root 'output'
        $result = Invoke-CodeBuilder $fixture $output
        $result.exitCode | Should -Not -Be 0
        $result.output | Should -Match 'content hash'
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    # Scenario: The source archive bytes differ from the archive hash in the merged Lock.
    # Purpose: Bind package selection to the immutable source archive rather than a mutable branch.
    It 'UnitT30_Fails closed on a stale source archive hash' {
        $fixture = New-CodeFixture -WrongArchiveHash
        $output = Join-Path $fixture.root 'output'
        $result = Invoke-CodeBuilder $fixture $output
        $result.exitCode | Should -Not -Be 0
        $result.output | Should -Match 'archive hash'
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    # Scenario: Catalog or Lock maps the selected source ID to a different repository.
    # Purpose: Prevent packaging bytes from a repository outside the explicit consumer selection.
    It 'UnitT40_Fails closed when the selected source repository differs' {
        $fixture = New-CodeFixture -WrongSource
        $output = Join-Path $fixture.root 'output'
        $result = Invoke-CodeBuilder $fixture $output
        $result.exitCode | Should -Not -Be 0
        $result.output | Should -Match 'repository'
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    # Scenario: Duplicate stable Skill IDs appear in the selected Catalog or Lock.
    # Purpose: Reject ambiguous first-wins or last-wins source selection.
    It 'UnitT50_Fails closed on a duplicate stable Skill ID' {
        $fixture = New-CodeFixture -DuplicateSkillId
        $output = Join-Path $fixture.root 'output'
        $result = Invoke-CodeBuilder $fixture $output
        $result.exitCode | Should -Not -Be 0
        $result.output | Should -Match 'uniquely|duplicate'
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    # Scenario: The selected Skill declares a dependency absent from the central Catalog and Lock.
    # Purpose: Fail closed on an incomplete dependency graph instead of silently packaging an unusable Skill.
    It 'UnitT60_Fails closed when a required dependency is missing' {
        $fixture = New-CodeFixture -MissingDependency
        $output = Join-Path $fixture.root 'output'
        $result = Invoke-CodeBuilder $fixture $output
        $result.exitCode | Should -Not -Be 0
        $result.output | Should -Match 'dependency'
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    # Scenario: A source archive contains Windows aliases, device paths, or traversal segments.
    # Purpose: Reject paths that normalize, target a device, or escape the selected Skill root.
    It 'UnitT70_Rejects unsafe Windows and traversal archive paths' {
        foreach ($unsafePath in @('foo.', 'foo ', 'AUX.txt', 'bad?.txt', '../escape.md')) {
            $fixture = New-CodeFixture -ExtraArchivePaths @($unsafePath)
            $output = Join-Path $fixture.root 'output'
            $result = Invoke-CodeBuilder $fixture $output
            $result.exitCode | Should -Not -Be 0 -Because $unsafePath
            $result.output | Should -Match 'unsafe|path'
            Test-Path -LiteralPath $output | Should -BeFalse
        }
    }

    # Scenario: A source archive repeats an entry with a case-insensitive collision or marks a file as a symlink.
    # Purpose: Keep ZIP extraction deterministic and prevent path replacement or link traversal.
    It 'UnitT80_Fails closed on case-colliding and symbolic-link source entries' {
        $cases = @(
            [pscustomobject]@{ fixture = New-CodeFixture -DuplicateArchivePaths @('skill.md'); expected = 'duplicate|case-colliding' },
            [pscustomobject]@{ fixture = New-CodeFixture -AddSymlink; expected = 'symbolic link|symlink' }
        )
        foreach ($case in $cases) {
            $output = Join-Path $case.fixture.root 'output'
            $result = Invoke-CodeBuilder $case.fixture $output
            $result.exitCode | Should -Not -Be 0
            $result.output | Should -Match $case.expected
            Test-Path -LiteralPath $output | Should -BeFalse
        }
    }

    # Scenario: The source archive omits its required SKILL.md entry.
    # Purpose: Refuse to emit a projection that cannot be loaded as an Agent Skill.
    It 'UnitT90_Fails closed when the source package omits SKILL.md' {
        $fixture = New-CodeFixture -MissingSkillMarkdown
        $output = Join-Path $fixture.root 'output'
        $result = Invoke-CodeBuilder $fixture $output
        $result.exitCode | Should -Not -Be 0
        $result.output | Should -Match 'SKILL.md'
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    # Scenario: The output directory already contains a user file before packaging starts.
    # Purpose: Preserve existing bytes and refuse replacement rather than merging package artifacts.
    It 'UnitT100_Refuses to overwrite an existing output directory' {
        $fixture = New-CodeFixture
        $output = Join-Path $fixture.root 'output'
        New-Item -ItemType Directory -Path $output | Out-Null
        $marker = Join-Path $output 'private.txt'
        [System.IO.File]::WriteAllText($marker, 'keep-existing')
        $result = Invoke-CodeBuilder $fixture $output
        $result.exitCode | Should -Not -Be 0
        $result.output | Should -Match 'existing|overwrite|refus'
        Get-Content -Raw -LiteralPath $marker | Should -Be 'keep-existing'
        @(Get-ChildItem -LiteralPath $output -Force).Name | Should -Be @('private.txt')
    }

    # Scenario: The central checkout uses the canonical GitHub SSH form while selection records HTTPS.
    # Purpose: Accept equivalent canonical central origins without weakening repository identity checks.
    It 'UnitT120_Accepts the canonical SSH form of the selected central repository' {
        $fixture = New-CodeFixture -SshCentralOrigin
        $result = Invoke-CodeBuilder $fixture (Join-Path $fixture.root 'output')
        $result.exitCode | Should -Be 0 -Because $result.output
    }

    # Scenario: The central checkout origin points at a different GitHub repository.
    # Purpose: Refuse to read same-shaped files from a repository outside the immutable authority.
    It 'UnitT130_Rejects a different central repository origin' {
        $fixture = New-CodeFixture -WrongCentralOrigin
        $output = Join-Path $fixture.root 'output'
        $result = Invoke-CodeBuilder $fixture $output
        $result.exitCode | Should -Not -Be 0
        $result.output | Should -Match 'origin|repository|authority'
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    # Scenario: The central Lock declares a schema version this builder does not understand.
    # Purpose: Stop on unknown central data instead of guessing a compatible interpretation.
    It 'UnitT140_Rejects an unknown central Lock schema' {
        $fixture = New-CodeFixture -UnknownSchema
        $output = Join-Path $fixture.root 'output'
        $result = Invoke-CodeBuilder $fixture $output
        $result.exitCode | Should -Not -Be 0
        $result.output | Should -Match 'Unsupported central.*schema'
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    # Scenario: Installed bytes change after extraction but before the loader reads them back.
    # Purpose: Prove manifest hashes and the readback ZIP are formed from the installed disk files.
    It 'UnitT110_Uses installed file bytes for readback inventory and ZIP' {
        $definitions = Get-BuilderFunctionDefinitions -Names @(
            'Get-Sha256Bytes',
            'Assert-SafePortablePath',
            'Read-ZipEntryBytes',
            'Read-InstalledFileBytes',
            'Invoke-LocalLoaderReadback',
            'Write-DeterministicZip'
        )
        . ([scriptblock]::Create($definitions))
        $uploadPath = Join-Path $TestDrive ("code-upload-$([guid]::NewGuid().ToString('N')).zip")
        $installRoot = Join-Path $TestDrive ("code-install-$([guid]::NewGuid().ToString('N'))")
        $stream = [System.IO.File]::Open($uploadPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $zip = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $true)
            try {
                foreach ($entryData in @(
                    [pscustomobject]@{ path = 'SKILL.md'; content = 'Original Skill bytes' },
                    [pscustomobject]@{ path = 'agents/openai.yaml'; content = 'Original interface bytes' }
                )) {
                    $entry = $zip.CreateEntry($entryData.path)
                    $entryStream = $entry.Open()
                    try { $bytes = [System.Text.Encoding]::UTF8.GetBytes($entryData.content); $entryStream.Write($bytes, 0, $bytes.Length) }
                    finally { $entryStream.Dispose() }
                }
            }
            finally { $zip.Dispose() }
        }
        finally { $stream.Dispose() }

        Mock Read-InstalledFileBytes {
            param([string] $Path)
            if ([System.IO.Path]::GetFileName($Path) -ceq 'SKILL.md') {
                [System.IO.File]::WriteAllText($Path, 'Changed on installed filesystem', [System.Text.UTF8Encoding]::new($false))
            }
            return [System.IO.File]::ReadAllBytes($Path)
        }

        $readback = @(Invoke-LocalLoaderReadback -UploadPath $uploadPath -InstallRoot $installRoot -SkillId 'write-copilot-implementation-prompt')
        $diskFiles = @(Get-ChildItem -LiteralPath $installRoot -File -Recurse)
        $diskPaths = @($diskFiles | ForEach-Object { [System.IO.Path]::GetRelativePath($installRoot, $_.FullName).Replace('\', '/') } | Sort-Object -CaseSensitive)
        $readbackPaths = @($readback | ForEach-Object path | Sort-Object -CaseSensitive)
        $readbackPaths | Should -Be $diskPaths
        $readback.Count | Should -Be $diskFiles.Count
        foreach ($diskFile in $diskFiles) {
            $relative = [System.IO.Path]::GetRelativePath($installRoot, $diskFile.FullName).Replace('\', '/')
            $item = @($readback | Where-Object { $_.path -ceq $relative })
            $item | Should -HaveCount 1
            $bytes = [System.IO.File]::ReadAllBytes($diskFile.FullName)
            $item[0].byteLength | Should -Be $bytes.Length
            $item[0].sha256 | Should -Be (Get-TestSha256 $bytes)
            [Convert]::ToBase64String([byte[]]$item[0].bytes) | Should -Be ([Convert]::ToBase64String($bytes))
        }
        $skill = @($readback | Where-Object { $_.path -ceq 'SKILL.md' })[0]
        [System.Text.Encoding]::UTF8.GetString([byte[]]$skill.bytes) | Should -Be 'Changed on installed filesystem'
        Should -Invoke Read-InstalledFileBytes -Times 2 -Exactly

        $readbackZipPath = Join-Path $TestDrive ("code-readback-$([guid]::NewGuid().ToString('N')).zip")
        $zipFiles = @($readback | ForEach-Object { [pscustomobject]@{ path = [string]$_.readbackPath; bytes = [byte[]]$_.bytes; byteLength = [long]$_.byteLength; sha256 = [string]$_.sha256 } })
        Write-DeterministicZip -Path $readbackZipPath -Files $zipFiles -PrefixProperty 'path'
        $zipInventory = @(Get-TestZipInventory -Path $readbackZipPath)
        $zipPaths = @($zipInventory | ForEach-Object path | Sort-Object -CaseSensitive)
        $expectedZipPaths = @($readback | ForEach-Object readbackPath | Sort-Object -CaseSensitive)
        $zipPaths | Should -Be $expectedZipPaths
        foreach ($item in $readback) {
            $zipItem = @($zipInventory | Where-Object { $_.path -ceq $item.readbackPath })
            $zipItem | Should -HaveCount 1
            $zipItem[0].bytes | Should -Be $item.byteLength
            $zipItem[0].sha256 | Should -Be $item.sha256
        }
    }

    # Scenario: The same Unicode package is read under cultures with different collation rules.
    # Purpose: Keep the readback inventory order stable in the generated manifest.
    It 'UnitT111_Returns loader readback files in ordinal order across cultures' {
        $definitions = Get-BuilderFunctionDefinitions -Names @(
            'Get-Sha256Bytes', 'Assert-SafePortablePath', 'Read-ZipEntryBytes',
            'Read-InstalledFileBytes', 'Invoke-LocalLoaderReadback', 'Write-DeterministicZip'
        )
        . ([scriptblock]::Create($definitions))
        $files = @(
            [pscustomobject]@{ path = 'SKILL.md'; bytes = [System.Text.Encoding]::UTF8.GetBytes('skill') }
            [pscustomobject]@{ path = 'ä.txt'; bytes = [System.Text.Encoding]::UTF8.GetBytes('umlaut') }
            [pscustomobject]@{ path = 'z.txt'; bytes = [System.Text.Encoding]::UTF8.GetBytes('zed') }
        )
        $originalCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            foreach ($cultureName in @('en-US', 'sv-SE')) {
                [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($cultureName)
                $archivePath = Join-Path $TestDrive ("code-loader-$cultureName-$([guid]::NewGuid().ToString('N')).zip")
                $installRoot = Join-Path $TestDrive ("code-install-$cultureName-$([guid]::NewGuid().ToString('N'))")
                Write-DeterministicZip -Path $archivePath -Files $files -PrefixProperty 'path'
                $readback = @(Invoke-LocalLoaderReadback -UploadPath $archivePath -InstallRoot $installRoot -SkillId 'write-copilot-implementation-prompt')
                @($readback | ForEach-Object path) | Should -Be @('SKILL.md', 'z.txt', 'ä.txt')
            }
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $originalCulture }
    }

    # Scenario: A pinned source archive contains Unicode paths and is read under two Windows cultures.
    # Purpose: Keep the source inventory order stable in the package manifest.
    It 'UnitT112_Returns source files in ordinal order across cultures' {
        $definitions = Get-BuilderFunctionDefinitions -Names @(
            'Get-Sha256Bytes', 'Assert-SafePortablePath', 'Read-ZipEntryBytes', 'Get-CodeloadSkillFiles'
        )
        . ([scriptblock]::Create($definitions))
        $archivePath = Join-Path $TestDrive ("code-source-$([guid]::NewGuid().ToString('N')).zip")
        $stream = [System.IO.File]::Open($archivePath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $archive = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $true)
            try {
                foreach ($name in @('ä.txt', 'z.txt', 'SKILL.md')) {
                    $entry = $archive.CreateEntry("Fixture-abc/skills/test/$name")
                    $destination = $entry.Open()
                    try { $bytes = [System.Text.Encoding]::UTF8.GetBytes($name); $destination.Write($bytes, 0, $bytes.Length) }
                    finally { $destination.Dispose() }
                }
            }
            finally { $archive.Dispose() }
        }
        finally { $stream.Dispose() }
        $originalCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            foreach ($cultureName in @('en-US', 'sv-SE')) {
                [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($cultureName)
                $sourceFiles = @(Get-CodeloadSkillFiles -ArchivePath $archivePath -RepositoryName 'Fixture' -Commit 'abc' -SourcePath 'skills/test')
                @($sourceFiles | ForEach-Object path) | Should -Be @('SKILL.md', 'z.txt', 'ä.txt')
            }
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $originalCulture }
    }
}
