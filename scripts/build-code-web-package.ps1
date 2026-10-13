#requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'CentralLock')]
param(
    [Parameter(Mandatory, ParameterSetName = 'CentralLock')] [string] $CentralRepositoryPath,
    [Parameter(Mandatory, ParameterSetName = 'SourceDelivery')] [string] $SourceDeliveryPath,
    [Parameter(Mandatory)] [string] $OutputDirectory,
    [string] $SelectionPath = (Join-Path $PSScriptRoot '..\catalog\group-selection.json'),
    [string] $ProjectionContractPath = (Join-Path $PSScriptRoot '..\catalog\local-projection-contract.json'),
    [string] $SourceArchivePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'This consumer entry point supports Windows PowerShell 7.4 or later only.' }
Add-Type -AssemblyName System.IO.Compression

function Get-Sha256Bytes {
    param([Parameter(Mandatory)] [byte[]] $Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-Sha256File {
    param([Parameter(Mandatory)] [string] $Path)
    $stream = [System.IO.File]::OpenRead([System.IO.Path]::GetFullPath($Path))
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { return ([System.BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-', '').ToLowerInvariant() }
        finally { $sha.Dispose() }
    }
    finally { $stream.Dispose() }
}

function Invoke-GitBytes {
    param([Parameter(Mandatory)] [string] $RepositoryPath, [Parameter(Mandatory)] [string[]] $Arguments)
    $git = Get-Command git -CommandType Application | Select-Object -First 1
    if ($null -eq $git) { throw 'Git is required to read the immutable central commit.' }
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $process.StartInfo.FileName = $git.Source
    $process.StartInfo.UseShellExecute = $false
    $process.StartInfo.RedirectStandardOutput = $true
    $process.StartInfo.RedirectStandardError = $true
    $process.StartInfo.ArgumentList.Add('-c')
    $process.StartInfo.ArgumentList.Add("safe.directory=$RepositoryPath")
    $process.StartInfo.ArgumentList.Add('-C')
    $process.StartInfo.ArgumentList.Add($RepositoryPath)
    foreach ($argument in $Arguments) { $process.StartInfo.ArgumentList.Add($argument) }
    if (-not $process.Start()) { throw 'Could not start Git.' }
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $buffer = [System.IO.MemoryStream]::new()
    try {
        $process.StandardOutput.BaseStream.CopyTo($buffer)
        $process.WaitForExit()
        $exitCode = $process.ExitCode
        $stderr = $stderrTask.GetAwaiter().GetResult()
    }
    finally {
        $buffer.Dispose()
        $process.Dispose()
    }
    if ($exitCode -ne 0) { throw "Git $($Arguments[0]) failed: $($stderr.Trim())" }
    return ,$buffer.ToArray()
}

function Invoke-GitText {
    param([Parameter(Mandatory)] [string] $RepositoryPath, [Parameter(Mandatory)] [string[]] $Arguments)
    $bytes = Invoke-GitBytes -RepositoryPath $RepositoryPath -Arguments $Arguments
    return [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes).TrimEnd([char]13, [char]10)
}

function Read-JsonBytes {
    param([Parameter(Mandatory)] [byte[]] $Bytes, [Parameter(Mandatory)] [string] $Context)
    try {
        $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($Bytes)
        $document = ConvertFrom-Json -InputObject $text -AsHashtable -ErrorAction Stop
        if ($document -isnot [System.Collections.IDictionary]) { throw 'The JSON root must be an object.' }
        return $document
    }
    catch { throw "$Context is not valid UTF-8 JSON: $($_.Exception.Message)" }
}

function Assert-RequiredProperties {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Document, [Parameter(Mandatory)] [string[]] $Required, [Parameter(Mandatory)] [string] $Context)
    foreach ($name in $Required) {
        if (-not $Document.Contains($name)) { throw "$Context is missing required property '$name'." }
    }
}

function Assert-Properties {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Document, [Parameter(Mandatory)] [string[]] $Allowed, [Parameter(Mandatory)] [string] $Context)
    foreach ($name in $Document.Keys) {
        if ([string]$name -cnotin $Allowed) { throw "$Context has unsupported property '$name'." }
    }
}

function Get-OptionalMapValue {
    param([object] $Map, [string] $Name)
    if ($Map -is [System.Collections.IDictionary] -and $Map.Contains($Name)) { return ,$Map[$Name] }
    return $null
}

function Assert-Sha256 {
    param([object] $Value, [string] $Context)
    if ($Value -isnot [string] -or [string]$Value -cnotmatch '^[0-9a-f]{64}$') { throw "$Context must be a lowercase SHA-256 hash." }
}

function Assert-FullCommit {
    param([object] $Value, [string] $Context)
    if ($Value -isnot [string] -or [string]$Value -cnotmatch '^[0-9a-f]{40}$') { throw "$Context must be a full commit SHA." }
}

function Normalize-GitHubRepositoryUrl {
    param([object] $Value, [string] $Context, [switch] $AllowGitSsh)
    if ($Value -isnot [string]) { throw "$Context must identify a GitHub repository." }
    $candidate = [string]$Value
    if ($AllowGitSsh) {
        $ssh = [System.Text.RegularExpressions.Regex]::Match($candidate, '^git@github\.com:([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?$')
        if ($ssh.Success) { $candidate = "https://github.com/$($ssh.Groups[1].Value)/$($ssh.Groups[2].Value)" }
    }
    $uri = $null
    if (-not [System.Uri]::TryCreate($candidate, [System.UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -cne 'https' -or $uri.Host -cne 'github.com' -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.Port -ne 443) {
        throw "$Context must be a canonical GitHub HTTPS repository URL or its canonical GitHub SSH origin."
    }
    $path = $uri.AbsolutePath.Trim('/')
    if ($path.EndsWith('.git', [System.StringComparison]::OrdinalIgnoreCase)) { $path = $path.Substring(0, $path.Length - 4) }
    $parts = @($path.Split('/'))
    if ($parts.Count -ne 2 -or $parts[0] -notmatch '^[A-Za-z0-9_.-]+$' -or $parts[1] -notmatch '^[A-Za-z0-9_.-]+$') {
        throw "$Context must identify exactly one GitHub owner and repository."
    }
    return [pscustomobject]@{ normalized = "https://github.com/$($parts[0])/$($parts[1])"; owner = $parts[0]; name = $parts[1] }
}

function Assert-SafePortablePath {
    param([object] $Value, [string] $Context)
    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Value)) { throw "$Context must be a non-empty path." }
    $path = [string]$Value
    if ($path.StartsWith('/') -or $path.EndsWith('/') -or $path.Contains('\') -or $path.Contains(':') -or $path.Contains('//') -or $path -match '[<>"|?*\x00-\x1F\x7F-\x9F]') {
        throw "$Context is unsafe: $path"
    }
    if ($path -cne $path.Normalize([System.Text.NormalizationForm]::FormC)) { throw "$Context is not Unicode-normalized: $path" }
    foreach ($segment in $path.Split('/')) {
        if ([string]::IsNullOrWhiteSpace($segment) -or $segment -in @('.', '..')) { throw "$Context is unsafe: $path" }
        if ($segment.EndsWith('.') -or $segment.EndsWith(' ')) { throw "$Context is unsafe: $path" }
        $deviceBaseName = ($segment.Split('.')[0]).TrimEnd([char[]]@('.', ' '))
        if ($deviceBaseName -match '^(?i:CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM(?:[1-9]|\u00B9|\u00B2|\u00B3)|LPT(?:[1-9]|\u00B9|\u00B2|\u00B3))$') {
            throw "$Context is unsafe: $path"
        }
    }
}

function Assert-UniqueIds {
    param([object[]] $Records, [string] $Context)
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($record in $Records) {
        if ($record -isnot [System.Collections.IDictionary] -or -not $record.Contains('id')) { throw "$Context contains a record without an ID." }
        $id = [string]$record.id
        if ([string]::IsNullOrWhiteSpace($id) -or -not $seen.Add($id)) { throw "$Context contains an empty or duplicate ID '$id'." }
    }
}

function Get-UniqueRecord {
    param([object[]] $Records, [string] $Id, [string] $Context)
    $matches = @($Records | Where-Object { $_ -is [System.Collections.IDictionary] -and [string]$_.id -ceq $Id })
    if ($matches.Count -ne 1) { throw "$Context '$Id' must resolve exactly once; found $($matches.Count)." }
    return $matches[0]
}

function Get-InventoryHash {
    param([object[]] $Files, [string] $PathProperty)
    $paths = [string[]]@($Files | ForEach-Object { [string]$_.$PathProperty })
    [System.Array]::Sort($paths, [System.StringComparer]::Ordinal)
    $byPath = @{}
    foreach ($file in $Files) { $byPath[[string]$file.$PathProperty] = [string]$file.sha256 }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($path in $paths) { $lines.Add("$path`t$($byPath[$path])`n") }
    return Get-Sha256Bytes ([System.Text.UTF8Encoding]::new($false).GetBytes([string]::Concat($lines.ToArray())))
}

function Read-ZipEntryBytes {
    param([Parameter(Mandatory)] [System.IO.Compression.ZipArchiveEntry] $Entry)
    $source = $Entry.Open()
    $memory = [System.IO.MemoryStream]::new()
    try { $source.CopyTo($memory); return ,$memory.ToArray() }
    finally { $source.Dispose(); $memory.Dispose() }
}

function Write-DeterministicZip {
    param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [object[]] $Files, [Parameter(Mandatory)] [string] $PrefixProperty)
    $names = [string[]]@($Files | ForEach-Object { [string]$_.$PrefixProperty })
    [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
    $byName = @{}
    foreach ($file in $Files) { $byName[[string]$file.$PrefixProperty] = $file }
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $zip = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($name in $names) {
                $entry = $zip.CreateEntry($name, [System.IO.Compression.CompressionLevel]::Optimal)
                $entry.LastWriteTime = [System.DateTimeOffset]::new(1980, 1, 1, 0, 0, 0, [System.TimeSpan]::Zero)
                $destination = $entry.Open()
                try { $bytes = [byte[]]$byName[$name].bytes; $destination.Write($bytes, 0, $bytes.Length) }
                finally { $destination.Dispose() }
            }
        }
        finally { $zip.Dispose() }
    }
    finally { $stream.Dispose() }
}

function Get-CodeloadSkillFiles {
    param([string] $ArchivePath, [string] $RepositoryName, [string] $Commit, [string] $SourcePath)
    $rootPrefix = "$RepositoryName-$Commit/"
    $skillPrefix = "$SourcePath/"
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
    $files = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    try {
        foreach ($entry in $zip.Entries) {
            $name = [string]$entry.FullName
            if ($name -cne $rootPrefix -and -not $name.StartsWith($rootPrefix, [System.StringComparison]::Ordinal)) {
                throw "Source archive entry is outside its pinned root: $name"
            }
            $relative = if ($name.StartsWith($rootPrefix, [System.StringComparison]::Ordinal)) { $name.Substring($rootPrefix.Length) } else { '' }
            if (-not $relative) { continue }
            $isDirectory = $relative.EndsWith('/')
            $portablePath = if ($isDirectory) { $relative.Substring(0, $relative.Length - 1) } else { $relative }
            Assert-SafePortablePath -Value $portablePath -Context 'Source archive path'
            if (-not $seen.Add($portablePath)) { throw "Source archive contains a duplicate or case-colliding path: $portablePath" }
            $mode = ([int]$entry.ExternalAttributes -shr 16) -band 0xF000
            if ($mode -eq 0xA000) { throw "Source archive contains a symbolic link: $portablePath" }
            if ($isDirectory) { continue }
            if (-not $portablePath.StartsWith($skillPrefix, [System.StringComparison]::Ordinal)) { continue }
            $filePath = $portablePath.Substring($skillPrefix.Length)
            Assert-SafePortablePath -Value $filePath -Context 'Skill package path'
            $bytes = Read-ZipEntryBytes -Entry $entry
            $files.Add([pscustomobject]@{ path = $filePath; repositoryPath = "$SourcePath/$filePath"; bytes = $bytes; byteLength = [long]$bytes.Length; sha256 = Get-Sha256Bytes $bytes })
        }
    }
    finally { $zip.Dispose() }
    $filePaths = @($files | ForEach-Object { [string]$_.path })
    $caseSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($filePath in $filePaths) {
        if (-not $caseSet.Add($filePath)) { throw "Source Skill package contains a duplicate or case-colliding path: $filePath" }
        foreach ($separatorIndex in 0..($filePath.Length - 1)) {
            if ($filePath[$separatorIndex] -eq '/') {
                $parentFile = $filePath.Substring(0, $separatorIndex)
                if ($caseSet.Contains($parentFile)) { throw "Source Skill package file conflicts with a parent path: $filePath" }
            }
        }
        foreach ($otherPath in $filePaths) {
            if ($filePath.Length -lt $otherPath.Length -and $otherPath.StartsWith("$filePath/", [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Source Skill package file conflicts with a child path: $filePath"
            }
        }
    }
    if (@($files | Where-Object { $_.path -ceq 'SKILL.md' }).Count -ne 1) { throw 'The selected source package must contain exactly one SKILL.md.' }
    if ($files.Count -eq 0) { throw 'The selected source package is empty.' }
    $byPath = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($file in $files) { $byPath.Add([string]$file.path, $file) }
    [string[]]$orderedPaths = @($byPath.Keys)
    [System.Array]::Sort($orderedPaths, [System.StringComparer]::Ordinal)
    return @($orderedPaths | ForEach-Object { $byPath[$_] })
}

function Get-CodeloadRootFileBytes {
    param([string] $ArchivePath, [string] $RepositoryName, [string] $Commit, [string] $RelativePath)
    $rootPath = "$RepositoryName-$Commit/$RelativePath"
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        $entries = @($zip.Entries | Where-Object { [string]$_.FullName -ceq $rootPath })
        if ($entries.Count -ne 1) { throw "Source archive must contain exactly one '$RelativePath' file at its pinned root." }
        return ,(Read-ZipEntryBytes -Entry $entries[0])
    }
    finally { $zip.Dispose() }
}

function Get-ValidatedSourceProfileMetadata {
    param([string] $ArchivePath, [string] $RepositoryName, [string] $Commit, [string] $SourceId, [string] $SkillId, [string] $RepositoryUrl)
    $profileBytes = Get-CodeloadRootFileBytes -ArchivePath $ArchivePath -RepositoryName $RepositoryName -Commit $Commit -RelativePath 'catalog/profiles.json'
    $profilesDocument = Read-JsonBytes -Bytes $profileBytes -Context 'Source profiles metadata'
    Assert-RequiredProperties -Document $profilesDocument -Required @('schemaVersion','catalogId','sources','profiles','skills') -Context 'Source profiles metadata'
    if ([int]$profilesDocument.schemaVersion -ne 1) { throw 'Unsupported source profiles metadata schema; expected schemaVersion 1.' }
    if ([string]$profilesDocument.catalogId -cne $SourceId) { throw 'Source profiles metadata catalogId does not match the selected source repository.' }
    Assert-UniqueIds -Records @($profilesDocument.sources) -Context 'Source profile repositories'
    Assert-UniqueIds -Records @($profilesDocument.profiles) -Context 'Source profiles'
    Assert-UniqueIds -Records @($profilesDocument.skills) -Context 'Source profile Skills'
    $profileSource = Get-UniqueRecord -Records @($profilesDocument.sources) -Id $SourceId -Context 'Source profile repository'
    $profileRepository = Normalize-GitHubRepositoryUrl -Value $profileSource.repository -Context 'Source profile repository'
    if ($profileRepository.normalized -cne $RepositoryUrl) { throw 'Source profile repository does not match the selected source repository.' }
    $profileSkill = Get-UniqueRecord -Records @($profilesDocument.skills) -Id $SkillId -Context 'Source profile Skill'
    Assert-RequiredProperties -Document $profileSkill -Required @('id','source','compatibility','dependencies','lifecycle') -Context 'Source profile Skill'
    if ($profileSkill.source -isnot [System.Collections.IDictionary]) { throw 'Source profile Skill source mapping is missing or invalid.' }
    Assert-RequiredProperties -Document $profileSkill.source -Required @('sourceId','path') -Context 'Source profile Skill source mapping'
    if ([string]$profileSkill.source.sourceId -cne $SourceId -or [string]$profileSkill.source.path -cne "skills/$SkillId") {
        throw 'Source profile Skill repository or path does not match the selected package.'
    }
    if ($profileSkill.lifecycle -isnot [System.Collections.IDictionary] -or [string]$profileSkill.lifecycle.status -cne 'active') {
        throw 'Source profile Skill lifecycle must be active.'
    }
    if ($profileSkill.compatibility -isnot [System.Collections.IDictionary]) { throw 'Source profile Skill compatibility metadata is missing or invalid.' }
    $platforms = $profileSkill.compatibility.platforms
    if ($platforms -isnot [System.Collections.IList] -or @($platforms).Count -eq 0 -or @($platforms | Where-Object { [string]$_ -ceq 'windows' }).Count -eq 0) {
        throw 'Source profile Skill must declare Windows platform compatibility.'
    }
    foreach ($propertyName in @('shells','requiredCapabilities','anyOfCapabilities')) {
        $values = Get-OptionalMapValue -Map $profileSkill.compatibility -Name $propertyName
        if ($values -isnot [System.Collections.IList] -or @($values).Count -ne 0) {
            throw "Source profile Skill has unsupported non-empty or missing compatibility '$propertyName'."
        }
    }
    if ($profileSkill.dependencies -isnot [System.Collections.IList] -or @($profileSkill.dependencies).Count -ne 0) {
        throw 'Source profile Skill dependencies must be empty.'
    }
    return [ordered]@{
        catalogId = [string]$profilesDocument.catalogId
        source = $profileSource
        skill = $profileSkill
    }
}

function Read-InstalledFileBytes {
    param([Parameter(Mandatory)] [string] $Path)
    return ,[System.IO.File]::ReadAllBytes($Path)
}

function Invoke-LocalLoaderReadback {
    param([string] $UploadPath, [string] $InstallRoot, [string] $SkillId)
    if (Test-Path -LiteralPath $InstallRoot) { throw 'Local loader install root already exists; refusing to merge existing data.' }
    New-Item -ItemType Directory -Path $InstallRoot | Out-Null
    $zip = [System.IO.Compression.ZipFile]::OpenRead($UploadPath)
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $expectedPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    try {
        foreach ($entry in $zip.Entries) {
            $relative = [string]$entry.FullName
            Assert-SafePortablePath -Value $relative -Context 'Upload artifact path'
            if (-not $seen.Add($relative)) { throw "Upload artifact contains a duplicate or case-colliding path: $relative" }
            if (-not $expectedPaths.Add($relative)) { throw "Upload artifact contains a duplicate path: $relative" }
            $mode = ([int]$entry.ExternalAttributes -shr 16) -band 0xF000
            if ($mode -eq 0xA000) { throw "Upload artifact contains a symbolic link: $relative" }
            $bytes = Read-ZipEntryBytes -Entry $entry
            $destination = Join-Path $InstallRoot ($relative.Replace('/', [System.IO.Path]::DirectorySeparatorChar))
            $parent = Split-Path -Parent $destination
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent | Out-Null }
            $fileStream = [System.IO.File]::Open($destination, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try { $fileStream.Write($bytes, 0, $bytes.Length) } finally { $fileStream.Dispose() }
        }
    }
    finally { $zip.Dispose() }
    $diskFiles = @(Get-ChildItem -LiteralPath $InstallRoot -File -Recurse -Force)
    $actualPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $actualNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $files = [System.Collections.Generic.List[object]]::new()
    foreach ($diskFile in $diskFiles) {
        if (($diskFile.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Local loader install contains a reparse point.' }
        $relative = [System.IO.Path]::GetRelativePath($InstallRoot, $diskFile.FullName).Replace('\', '/')
        Assert-SafePortablePath -Value $relative -Context 'Installed loader path'
        if (-not $expectedPaths.Contains($relative)) { throw "Local loader installed an unexpected or normalized path: $relative" }
        if (-not $actualNames.Add($relative) -or -not $actualPaths.Add($relative)) { throw "Local loader installed a duplicate or case-colliding path: $relative" }
        $bytes = Read-InstalledFileBytes -Path $diskFile.FullName
        $files.Add([pscustomobject]@{ path = $relative; readbackPath = "$SkillId/$relative"; bytes = $bytes; byteLength = [long]$bytes.Length; sha256 = Get-Sha256Bytes $bytes })
    }
    if ($actualPaths.Count -ne $expectedPaths.Count) { throw 'Local loader installed file set differs from the upload artifact.' }
    foreach ($expectedPath in $expectedPaths) {
        if (-not $actualPaths.Contains($expectedPath)) { throw "Local loader omitted an uploaded path: $expectedPath" }
    }
    if ($files.Count -eq 0 -or @($files | Where-Object { $_.path -ceq 'SKILL.md' }).Count -ne 1) { throw 'Local loader readback must contain exactly one SKILL.md.' }
    $byPath = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($file in $files) { $byPath.Add([string]$file.path, $file) }
    [string[]]$orderedPaths = @($byPath.Keys)
    [System.Array]::Sort($orderedPaths, [System.StringComparer]::Ordinal)
    return @($orderedPaths | ForEach-Object { $byPath[$_] })
}

function Remove-OwnedStage {
    param([string] $StagePath, [string] $OutputParent, [string] $OutputLeaf)
    if (-not (Test-Path -LiteralPath $StagePath -PathType Container)) { return }
    $parent = [System.IO.Path]::GetFullPath($OutputParent).TrimEnd([char[]]@('\', '/'))
    $stage = [System.IO.Path]::GetFullPath($StagePath)
    $prefix = $parent + [System.IO.Path]::DirectorySeparatorChar
    if (-not $stage.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) -or -not ([System.IO.Path]::GetFileName($stage)).StartsWith(".$OutputLeaf.", [System.StringComparison]::Ordinal)) {
        throw 'Refusing to remove a staging path outside this invocation.'
    }
    [System.IO.Directory]::Delete($stage, $true)
}

$selectionFullPath = [System.IO.Path]::GetFullPath($SelectionPath)
$contractFullPath = [System.IO.Path]::GetFullPath($ProjectionContractPath)
$centralFullPath = if ($PSCmdlet.ParameterSetName -eq 'CentralLock') { [System.IO.Path]::GetFullPath($CentralRepositoryPath) } else { $null }
$sourceDeliveryFullPath = if ($PSCmdlet.ParameterSetName -eq 'SourceDelivery') { [System.IO.Path]::GetFullPath($SourceDeliveryPath) } else { $null }
if (-not (Test-Path -LiteralPath $selectionFullPath -PathType Leaf)) { throw 'Group selection file is missing.' }
if (-not (Test-Path -LiteralPath $contractFullPath -PathType Leaf)) { throw 'Local projection contract file is missing.' }
if ($PSCmdlet.ParameterSetName -eq 'CentralLock' -and -not (Test-Path -LiteralPath $centralFullPath -PathType Container)) { throw 'Central repository path is missing.' }
if ($PSCmdlet.ParameterSetName -eq 'SourceDelivery' -and -not (Test-Path -LiteralPath $sourceDeliveryFullPath -PathType Leaf)) { throw 'Source delivery file is missing.' }

$selection = Read-JsonBytes -Bytes ([System.IO.File]::ReadAllBytes($selectionFullPath)) -Context 'Group selection'
$contract = Read-JsonBytes -Bytes ([System.IO.File]::ReadAllBytes($contractFullPath)) -Context 'Local projection contract'
Assert-Properties -Document $selection -Allowed @('schemaVersion','consumerId','source','allowlistedSkills','authority','packageOwnership') -Context 'Group selection'
Assert-Properties -Document $contract -Allowed @('schemaVersion','host','skillId','historyAuthority','sourceAuthority','upload','projection','loader','readback') -Context 'Local projection contract'
Assert-RequiredProperties -Document $selection -Required @('schemaVersion','consumerId','source','allowlistedSkills','authority','packageOwnership') -Context 'Group selection'
Assert-RequiredProperties -Document $contract -Required @('schemaVersion','host','skillId','historyAuthority','sourceAuthority','upload','projection','loader','readback') -Context 'Local projection contract'
if ([int]$selection.schemaVersion -ne 1) { throw "Unsupported group selection schemaVersion '$($selection.schemaVersion)'." }
if ([int]$contract.schemaVersion -ne 1) { throw "Unsupported local projection contract schemaVersion '$($contract.schemaVersion)'." }
if ([string]$selection.consumerId -cne 'chatgpt-web-code-collaboration') { throw 'Group selection consumerId does not match this repository.' }
if ([string]$contract.host -cne 'chatgpt-web-work' -or [string]$contract.skillId -cne 'write-copilot-implementation-prompt') { throw 'Local projection contract does not match the Code Collaboration Web consumer.' }
if (([string]$contract.historyAuthority -cne 'git-commit-and-central-lock' -or [string]$contract.sourceAuthority -cne 'central-lock-only') -and ([string]$contract.historyAuthority -cne 'git-commit-and-selection-manifest' -or [string]$contract.sourceAuthority -cne 'central-lock-or-source-delivery')) {
    throw 'Local projection source authority must be central-lock-only or the declared central-lock-or-source-delivery contract.'
}
if ([string]$contract.upload.root -cne '' -or [string]$contract.upload.inventoryPathBasis -cne 'repository-relative-source-path' -or [string]$contract.projection.root -cne 'write-copilot-implementation-prompt' -or [string]$contract.projection.inventoryPathBasis -cne 'skill-relative-path' -or [string]$contract.readback.root -cne 'write-copilot-implementation-prompt' -or [string]$contract.readback.inventoryPathBasis -cne 'skill-relative-path' -or [string]$contract.readback.source -cne 'installed-filesystem') {
    throw 'Local projection inventory roots or path bases do not match the package contract.'
}
if ([string]$contract.loader.kind -cne 'local-filesystem-roundtrip' -or [string]$contract.loader.existingOutput -cne 'refuse') { throw 'Unsupported local loader or existing-output policy.' }
$allowlist = @($selection.allowlistedSkills)
if ($allowlist.Count -ne 1 -or [string]$allowlist[0] -cne 'write-copilot-implementation-prompt') { throw 'The Code Collaboration Web consumer allowlist must contain only write-copilot-implementation-prompt.' }
$skillId = [string]$allowlist[0]
if ([string]$contract.skillId -cne $skillId) { throw 'Local projection Skill ID differs from the consumer allowlist.' }
$sourceId = [string]$selection.source.id
$sourceUrl = Normalize-GitHubRepositoryUrl -Value $selection.source.repository -Context 'Consumer source repository'
$conditionalDependencies = [System.Collections.Generic.List[object]]::new()
$authorityUrl = Normalize-GitHubRepositoryUrl -Value $selection.authority.repository -Context 'Central authority repository'
Assert-FullCommit -Value $selection.authority.commit -Context 'Central authority commit'
if ([string]$selection.authority.catalogPath -cne 'catalog/skills-catalog.json' -or [string]$selection.authority.sourcePinsPath -cne 'catalog/skills-catalog.sources.json' -or [string]$selection.authority.lockPath -cne 'catalog/skills-catalog-lock.json') {
    throw 'Central authority paths do not match the canonical Catalog, source pins, and Lock.'
}
$contractUsesDualAuthority = [string]$contract.sourceAuthority -ceq 'central-lock-or-source-delivery'
$expectedRevisionResolution = if ($contractUsesDualAuthority) { 'central-lock-or-source-delivery' } else { 'central-lock-only' }
if ([string]$selection.packageOwnership.sourcePathPattern -cne 'skills/<skill-id>' -or [bool]$selection.packageOwnership.consumerMayCopySkillPackage -or [string]$selection.packageOwnership.sourceRevisionResolution -cne $expectedRevisionResolution) {
    throw 'Package ownership must keep the canonical Skill source and use a supported immutable source revision authority.'
}
if ($PSCmdlet.ParameterSetName -eq 'SourceDelivery' -and -not $contractUsesDualAuthority) {
    throw 'Source delivery mode requires the central-lock-or-source-delivery projection contract.'
}
if ($PSCmdlet.ParameterSetName -eq 'CentralLock') {
$origin = Invoke-GitText -RepositoryPath $centralFullPath -Arguments @('remote', 'get-url', 'origin')
$originUrl = Normalize-GitHubRepositoryUrl -Value $origin -Context 'Central repository origin' -AllowGitSsh
if ($originUrl.normalized -cne $authorityUrl.normalized) { throw 'The central repository origin does not match the selected authority.' }
$null = Invoke-GitBytes -RepositoryPath $centralFullPath -Arguments @('cat-file', '-e', "$($selection.authority.commit)^{commit}")
$catalogBytes = Invoke-GitBytes -RepositoryPath $centralFullPath -Arguments @('show', "$($selection.authority.commit):$($selection.authority.catalogPath)")
$pinsBytes = Invoke-GitBytes -RepositoryPath $centralFullPath -Arguments @('show', "$($selection.authority.commit):$($selection.authority.sourcePinsPath)")
$lockBytes = Invoke-GitBytes -RepositoryPath $centralFullPath -Arguments @('show', "$($selection.authority.commit):$($selection.authority.lockPath)")
$catalog = Read-JsonBytes -Bytes $catalogBytes -Context 'Central Catalog'
$pins = Read-JsonBytes -Bytes $pinsBytes -Context 'Central source pins'
$lock = Read-JsonBytes -Bytes $lockBytes -Context 'Central Lock'
Assert-RequiredProperties -Document $catalog -Required @('schemaVersion','catalogId','sources','skills') -Context 'Central Catalog'
Assert-RequiredProperties -Document $pins -Required @('schemaVersion','catalogId','sources') -Context 'Central source pins'
Assert-RequiredProperties -Document $lock -Required @('schemaVersion','catalogId','catalogSha256','sources','skills') -Context 'Central Lock'
if ([int]$catalog.schemaVersion -ne 2 -or [int]$lock.schemaVersion -ne 2) { throw 'Unsupported central Catalog or Lock schema; expected schemaVersion 2.' }
if ([int]$pins.schemaVersion -ne 1) { throw 'Unsupported central source pins schema; expected schemaVersion 1.' }
if ([string]$catalog.catalogId -cne [string]$lock.catalogId -or [string]$catalog.catalogId -cne [string]$pins.catalogId) { throw 'Central Catalog, source pins, and Lock catalogId values differ.' }
Assert-Sha256 -Value $lock.catalogSha256 -Context 'Central Lock catalogSha256'
if ((Get-Sha256Bytes $catalogBytes) -cne [string]$lock.catalogSha256) { throw 'Central Catalog raw hash does not match the Lock.' }
Assert-UniqueIds -Records @($catalog.sources) -Context 'Central Catalog sources'
Assert-UniqueIds -Records @($catalog.skills) -Context 'Central Catalog Skills'
Assert-UniqueIds -Records @($pins.sources) -Context 'Central source pins'
Assert-UniqueIds -Records @($lock.sources) -Context 'Central Lock sources'
Assert-UniqueIds -Records @($lock.skills) -Context 'Central Lock Skills'

$catalogSource = Get-UniqueRecord -Records @($catalog.sources) -Id $sourceId -Context 'Central Catalog source'
$sourcePin = Get-UniqueRecord -Records @($pins.sources) -Id $sourceId -Context 'Central source pin'
$sourceLock = Get-UniqueRecord -Records @($lock.sources) -Id $sourceId -Context 'Central Lock source'
if ([string]$catalogSource.repository -cne [string]$selection.source.repository -or [string]$sourceLock.repository -cne [string]$catalogSource.repository) { throw 'Selected source repository does not match central Catalog and Lock.' }
$sourceUrlFromLock = Normalize-GitHubRepositoryUrl -Value $sourceLock.repository -Context 'Central Lock source repository'
if ($sourceUrlFromLock.normalized -cne $sourceUrl.normalized) { throw 'Central Lock resolved a different source repository.' }
Assert-FullCommit -Value $sourcePin.resolvedCommit -Context 'Central source pin'
Assert-FullCommit -Value $sourceLock.resolvedCommit -Context 'Central Lock source'
if ([string]$sourcePin.resolvedCommit -cne [string]$sourceLock.resolvedCommit) { throw 'Central source pin and Lock commit differ.' }
Assert-Sha256 -Value $sourceLock.archiveSha256 -Context 'Central Lock source archive hash'

$catalogSkill = Get-UniqueRecord -Records @($catalog.skills) -Id $skillId -Context 'Central Catalog Skill'
$lockSkill = Get-UniqueRecord -Records @($lock.skills) -Id $skillId -Context 'Central Lock Skill'
if ([string]$catalogSkill.source.sourceId -cne $sourceId -or [string]$lockSkill.sourceId -cne $sourceId) { throw 'Selected Skill resolves to a different source ID.' }
$catalogSkillSourcePath = Get-OptionalMapValue -Map $catalogSkill.source -Name 'sourcePath'
if (-not $catalogSkillSourcePath) { $catalogSkillSourcePath = Get-OptionalMapValue -Map $catalogSkill.source -Name 'path' }
$catalogSkillTargetPath = Get-OptionalMapValue -Map $catalogSkill.source -Name 'targetPath'
if ([string]$catalogSkillSourcePath -and [string]$catalogSkillSourcePath -cne [string]$lockSkill.sourcePath) { throw 'Selected Skill source paths differ between Catalog and Lock.' }
if ([string]$catalogSkillTargetPath -and [string]$catalogSkillTargetPath -cne [string]$lockSkill.targetPath) { throw 'Selected Skill target paths differ between Catalog and Lock.' }
$sourcePath = [string]$lockSkill.sourcePath
Assert-SafePortablePath -Value $sourcePath -Context 'Central Lock Skill source path'
if ($sourcePath -cne "skills/$skillId") { throw 'Selected Skill source path is not the canonical source root.' }
Assert-Sha256 -Value $lockSkill.contentSha256 -Context 'Central Lock Skill content hash'

foreach ($dependency in @($catalogSkill.dependencies)) {
    $dependencyId = [string]$dependency.skillId
    if ([string]::IsNullOrWhiteSpace($dependencyId)) { throw 'Selected Skill contains a dependency with no stable ID.' }
    $dependencyCatalog = Get-UniqueRecord -Records @($catalog.skills) -Id $dependencyId -Context 'Dependency Catalog Skill'
    $dependencyLock = Get-UniqueRecord -Records @($lock.skills) -Id $dependencyId -Context 'Dependency Lock Skill'
    $dependencyCatalogPath = Get-OptionalMapValue -Map $dependencyCatalog.source -Name 'sourcePath'
    if (-not $dependencyCatalogPath) { $dependencyCatalogPath = Get-OptionalMapValue -Map $dependencyCatalog.source -Name 'path' }
    if ([string]$dependencyCatalog.source.sourceId -cne [string]$dependencyLock.sourceId -or ([string]$dependencyCatalogPath -and [string]$dependencyCatalogPath -cne [string]$dependencyLock.sourcePath)) {
        throw "Dependency '$dependencyId' source mapping differs between Catalog and Lock."
    }
    if ([string]$dependency.type -ceq 'hard') { throw "Hard dependency '$dependencyId' is outside the one-Skill consumer allowlist." }
    if ([string]$dependency.type -ceq 'conditional') {
        if ([string]::IsNullOrWhiteSpace([string]$dependency.condition.capability) -or [string]::IsNullOrWhiteSpace([string]$dependency.fallback.capability)) {
            throw "Conditional dependency '$dependencyId' is missing its condition or fallback capability."
        }
        $conditionalDependencies.Add([ordered]@{ skillId = $dependencyId; condition = $dependency.condition; fallback = $dependency.fallback; packaged = $false })
    }
    elseif ([string]$dependency.type -cne 'recommended') { throw "Unsupported dependency type '$($dependency.type)' for '$dependencyId'." }
}

$repository = $sourceUrlFromLock
$sourceRepositoryForManifest = [string]$sourceLock.repository
$sourceCommit = [string]$sourceLock.resolvedCommit
$expectedSourceArchiveHash = [string]$sourceLock.archiveSha256
$expectedSourceContentHash = [string]$lockSkill.contentSha256
$sourceVersion = [string]$sourceLock.resolvedVersion
$sourceMetadata = $null
}
else {
    $delivery = Read-JsonBytes -Bytes ([System.IO.File]::ReadAllBytes($sourceDeliveryFullPath)) -Context 'Source delivery'
    Assert-Properties -Document $delivery -Allowed @('schemaVersion','repository','commit','skillId','sourcePath','archiveSha256','contentSha256') -Context 'Source delivery'
    Assert-RequiredProperties -Document $delivery -Required @('schemaVersion','repository','commit','skillId','sourcePath','archiveSha256','contentSha256') -Context 'Source delivery'
    if ([int]$delivery.schemaVersion -ne 1) { throw "Unsupported source delivery schemaVersion '$($delivery.schemaVersion)'." }
    $deliveryRepository = Normalize-GitHubRepositoryUrl -Value $delivery.repository -Context 'Source delivery repository'
    if ($deliveryRepository.normalized -cne $sourceUrl.normalized) { throw 'Source delivery repository does not match the selected source repository.' }
    if ([string]$delivery.skillId -cne $skillId) { throw 'Source delivery Skill ID does not match the consumer allowlist.' }
    Assert-FullCommit -Value $delivery.commit -Context 'Source delivery commit'
    $sourceCommit = [string]$delivery.commit
    $sourcePath = [string]$delivery.sourcePath
    Assert-SafePortablePath -Value $sourcePath -Context 'Source delivery Skill path'
    if ($sourcePath -cne "skills/$skillId") { throw 'Source delivery path is not the canonical selected Skill path.' }
    Assert-Sha256 -Value $delivery.archiveSha256 -Context 'Source delivery archive hash'
    Assert-Sha256 -Value $delivery.contentSha256 -Context 'Source delivery content hash'
    $expectedSourceArchiveHash = [string]$delivery.archiveSha256
    $expectedSourceContentHash = [string]$delivery.contentSha256
    $repository = $sourceUrl
    $sourceRepositoryForManifest = [string]$delivery.repository
    $sourceVersion = $null
    $sourceMetadata = $null
}
$archiveUrl = "https://codeload.github.com/$($repository.owner)/$($repository.name)/zip/$sourceCommit"
$outputFullPath = [System.IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $outputFullPath) { throw 'Output directory already exists; refusing to overwrite existing or private data.' }
$outputParent = Split-Path -Parent $outputFullPath
$outputLeaf = Split-Path -Leaf $outputFullPath
if ([string]::IsNullOrWhiteSpace($outputParent) -or [string]::IsNullOrWhiteSpace($outputLeaf)) { throw 'Output directory must have a parent and a final directory name.' }
New-Item -ItemType Directory -Path $outputParent -Force | Out-Null
$stagePath = Join-Path $outputParent (".$outputLeaf." + [guid]::NewGuid().ToString('N') + '.partial')
New-Item -ItemType Directory -Path $stagePath | Out-Null

try {
    $archiveFullPath = if ([string]::IsNullOrWhiteSpace($SourceArchivePath)) { Join-Path $stagePath 'source.codeload.zip' } else { [System.IO.Path]::GetFullPath($SourceArchivePath) }
    if ([string]::IsNullOrWhiteSpace($SourceArchivePath)) { Invoke-WebRequest -Uri $archiveUrl -OutFile $archiveFullPath }
    if (-not (Test-Path -LiteralPath $archiveFullPath -PathType Leaf)) { throw 'Pinned source codeload archive is missing.' }
    $archiveHash = Get-Sha256File $archiveFullPath
    if ($archiveHash -cne $expectedSourceArchiveHash) { throw 'Source archive hash does not match the selected immutable source authority.' }
    $sourceFiles = @(Get-CodeloadSkillFiles -ArchivePath $archiveFullPath -RepositoryName $repository.name -Commit $sourceCommit -SourcePath $sourcePath)
    $sourceInventory = @($sourceFiles | ForEach-Object { [ordered]@{ path = [string]$_.repositoryPath; bytes = [long]$_.byteLength; sha256 = [string]$_.sha256 } })
    $sourceContentHash = Get-InventoryHash -Files $sourceInventory -PathProperty 'path'
    if ($sourceContentHash -cne $expectedSourceContentHash) { throw 'Source content hash does not match the selected immutable source authority.' }
    if ($PSCmdlet.ParameterSetName -eq 'SourceDelivery') {
        $sourceMetadata = Get-ValidatedSourceProfileMetadata -ArchivePath $archiveFullPath -RepositoryName $repository.name -Commit $sourceCommit -SourceId $sourceId -SkillId $skillId -RepositoryUrl $sourceUrl.normalized
    }
    if ([string]::IsNullOrWhiteSpace($SourceArchivePath)) { [System.IO.File]::Delete($archiveFullPath) }

    $uploadFiles = @($sourceFiles | ForEach-Object { [pscustomobject]@{ path = [string]$_.path; bytes = [byte[]]$_.bytes; byteLength = [long]$_.byteLength; sha256 = [string]$_.sha256 } })
    $uploadPath = Join-Path $stagePath 'upload.zip'
    Write-DeterministicZip -Path $uploadPath -Files $uploadFiles -PrefixProperty 'path'
    $projectionInventory = @($sourceFiles | ForEach-Object { [ordered]@{ path = "$skillId/$($_.path)"; bytes = [long]$_.byteLength; sha256 = [string]$_.sha256 } })
    $projectionHash = Get-InventoryHash -Files $projectionInventory -PathProperty 'path'

    $installRoot = Join-Path $stagePath 'loader-install'
    $readbackFiles = @(Invoke-LocalLoaderReadback -UploadPath $uploadPath -InstallRoot $installRoot -SkillId $skillId)
    $expected = @{}
    foreach ($file in $sourceFiles) { $expected[[string]$file.path] = $file }
    if ($readbackFiles.Count -ne $sourceFiles.Count) { throw 'Local loader readback inventory has a different file count from the source.' }
    foreach ($file in $readbackFiles) {
        $sourceFile = $expected[[string]$file.path]
        if ($null -eq $sourceFile -or [long]$file.byteLength -ne [long]$sourceFile.byteLength -or [string]$file.sha256 -cne [string]$sourceFile.sha256) {
            throw "Local loader readback content differs from the source package: $($file.path)"
        }
    }
    $readbackInventory = @($readbackFiles | ForEach-Object { [ordered]@{ path = [string]$_.readbackPath; bytes = [long]$_.byteLength; sha256 = [string]$_.sha256 } })
    $readbackHash = Get-InventoryHash -Files $readbackInventory -PathProperty 'path'
    if ($projectionHash -cne $readbackHash) { throw 'Projection and local loader readback inventory hashes differ.' }
    $readbackPath = Join-Path $stagePath 'readback.zip'
    $readbackZipFiles = @($readbackFiles | ForEach-Object { [pscustomobject]@{ path = [string]$_.readbackPath; bytes = [byte[]]$_.bytes; byteLength = [long]$_.byteLength; sha256 = [string]$_.sha256 } })
    Write-DeterministicZip -Path $readbackPath -Files $readbackZipFiles -PrefixProperty 'path'
    [System.IO.Directory]::Delete($installRoot, $true)

    $manifest = [ordered]@{
        schemaVersion = 1
        consumerId = [string]$selection.consumerId
        selectionMode = if ($PSCmdlet.ParameterSetName -eq 'SourceDelivery') { 'source-delivery' } else { 'central-lock' }
        allowlistedSkills = @($skillId)
    }
    if ($PSCmdlet.ParameterSetName -eq 'CentralLock') {
        $manifest['centralAuthority'] = [ordered]@{
            repository = [string]$selection.authority.repository
            commit = [string]$selection.authority.commit
            catalogId = [string]$catalog.catalogId
            catalogSha256 = Get-Sha256Bytes $catalogBytes
            sourcePinsSha256 = Get-Sha256Bytes $pinsBytes
            lockSha256 = Get-Sha256Bytes $lockBytes
        }
    }
    $manifest['source'] = [ordered]@{
        id = $sourceId
        repository = $sourceRepositoryForManifest
        commit = $sourceCommit
        path = $sourcePath
        archiveUrl = $archiveUrl
        archiveSha256 = $archiveHash
        contentSha256 = $sourceContentHash
        inventory = $sourceInventory
    }
    if ($PSCmdlet.ParameterSetName -eq 'CentralLock') { $manifest['source']['version'] = $sourceVersion }
    if ($null -ne $sourceMetadata) { $manifest['sourceMetadata'] = $sourceMetadata }
    $manifest['projection'] = [ordered]@{
            contractPath = 'catalog/local-projection-contract.json'
            contractSha256 = Get-Sha256File $contractFullPath
            host = [string]$contract.host
            root = [string]$contract.projection.root
            uploadRoot = [string]$contract.upload.root
            inventorySha256 = $projectionHash
            sourceContentSha256 = $sourceContentHash
            inventory = $projectionInventory
            uploadArtifact = 'upload.zip'
            uploadArtifactSha256 = Get-Sha256File $uploadPath
    }
    $manifest['loaderReadback'] = [ordered]@{
            kind = [string]$contract.loader.kind
            status = 'passed'
            readbackRoot = "$skillId/"
            inventorySha256 = $readbackHash
            inventory = $readbackInventory
            artifact = 'readback.zip'
            artifactSha256 = Get-Sha256File $readbackPath
    }
    $manifest['liveWebUploadExportVerified'] = $false
    $manifest['conditionalDependencies'] = @($conditionalDependencies.ToArray())
    $manifest['outputPolicy'] = [ordered]@{ existingDirectory = 'refused'; failure = 'no-final-output'; successfulInstallRoot = 'temporary-and-removed' }
    $manifestJson = ($manifest | ConvertTo-Json -Depth 20) + "`n"
    [System.IO.File]::WriteAllText((Join-Path $stagePath 'package-manifest.json'), $manifestJson, [System.Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $outputFullPath) { throw 'Output directory appeared during packaging; refusing to overwrite it.' }
    [System.IO.Directory]::Move($stagePath, $outputFullPath)
    Write-Output $manifestJson
}
finally {
    Remove-OwnedStage -StagePath $stagePath -OutputParent $outputParent -OutputLeaf $outputLeaf
}
