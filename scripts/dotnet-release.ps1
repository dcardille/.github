#Requires -Version 7.0
<#
.SYNOPSIS
    Generic build / release tool for .NET projects versioned with MinVer.

    Release mode (default):
        compute the next version from the latest git tag -> commit -> pre-build steps ->
        clean -> publish (MinVerVersionOverride) -> verify the exe version ->
        functional tests (optional) -> installer (optional) -> tag -> push
    Build mode (-BuildOnly):
        pre-build steps -> clean -> publish -> functional tests (optional) -> installer, with the version MinVer derives from git
        (e.g. 3.0.1-alpha.0.5) - no commit, no tag, no push.

    Nothing is tagged or pushed unless the build, the functional tests (and installer) succeeded.

.DESCRIPTION
    Settings come from a release.json file (searched in the current folder, then the git root),
    and any parameter given on the command line overrides the file. Without a release.json the
    tool behaves like the original release.ps1: -ProjectPath is required and the publish is a
    framework-dependent single-file build into publish\<tag>.

    Relative paths and pre-build commands resolve from the folder that holds release.json.

    release.json keys (all optional except Project):
        Project         path to the .csproj to publish (NOT a .sln)
        Runtime         runtime identifier, default "win-x64"
        ExtraRuntimes   more runtime identifiers published by the same run, e.g. ["linux-x64", "linux-arm"],
                        each to OutputDir with {rid} replaced (or OutputDir + "-<rid>" if {rid} is omitted).
                        Same version and settings; not tested and not in the installer, which is built
                        from the "Runtime" publish only.
        SelfContained   true = include the .NET runtime (no runtime needed on the target), default false
        SingleFile      true = single-file exe, default true
        TagPrefix       git tag prefix, default "v" (match MinVerTagPrefix)
        FirstVersion    version used when no tag exists yet, default "1.0.0"
        OutputDir       publish folder, default "publish\{tag}"; tokens: {tag} {version} {project} {rid}
        ExeName         exe to verify, default <project name>.exe
        PublishArgs     extra arguments for dotnet publish, e.g. ["-p:DebugType=none"]
        PreBuild        commands run before the publish, e.g. building a dependency
        Installer       { "Script": "Installer\\Setup.iss", "Defines": { "Name": "Value" }, "Compiler": "path\\ISCC.exe" }
        Deb             a Debian package for each linux-* runtime in ExtraRuntimes, built by dotnet-release-deb.ps1
                        (beside this script - see its help for the keys): the Linux counterpart of Installer.
                        { "Package": "my-app", "Maintainer": "Name <email>", "Depends": "dotnet-runtime-10.0",
                          "ConfigFiles": ["appsettings.json"], "Template": "Installer\\deb", "OutputDir": "_Output\\deb" }
        Docker          container image, built ONLY when -Docker is passed:
                        { "Dockerfile": "Dockerfile", "Context": ".", "Image": "my-app",
                          "Tags": ["{version}", "latest"], "Platform": "linux/amd64",
                          "BuildArgs": { "NAME": "value" },
                          "Save": "publish\\my-app-{version}.tar.gz",
                          "Command": "docker" }
                        "Command" selects the engine - "podman" works, same arguments.
                        The Dockerfile receives the version as the VERSION build arg (feed it to
                        MinVerVersionOverride). "Save" writes a docker save tar for air-gapped
                        sites - a .gz suffix compresses it.
        Test            functional tests run against the build just published, before the installer:
                        { "Command": "..\\MyApp-FunctionalTests\\run.cmd",
                          "Arguments": [ "release", "exe", "{exe}" ],
                          "BuildOnlyArguments": [ "exe", "{exe}" ],
                          "Results": "..\\MyApp-FunctionalTests\\.work\\results\\*.zip",
                          "CopyResultsTo": "_Output" }
                        Tokens: {exe} {publishDir} {version} {tag}. A non-zero exit stops the release -
                        nothing is tagged or pushed. "Results" + "CopyResultsTo" keep the newest results
                        package written by the run with the release output. Without "BuildOnlyArguments"
                        the tests are skipped for -BuildOnly.
        CommitAll       true = "git add -A" and commit everything before tagging (default true, as before)
        Remote          git remote to push to, default "origin"

.PARAMETER ProjectPath
    Path to the .csproj to publish (NOT the .sln - publishing a solution with -o produces
    NETSDK1194 warnings and unreliable output). Overrides "Project" in release.json.

.PARAMETER Config
    Path to a release.json. Default: .\release.json, then <git root>\release.json.

.PARAMETER BuildOnly
    Build (and package) without committing, tagging or pushing. The version comes from MinVer.

.PARAMETER FromTag
    CI mode: build and package the version already tagged at HEAD (e.g. v1.2.3 -> 1.2.3) exactly as a
    release would - version check, installer, Debian packages - but without committing, tagging, pushing
    or asking. Use it in a workflow that is triggered by the tag the release run pushed. A detached HEAD
    is fine. Fails if HEAD carries no tag matching the prefix.

.PARAMETER CommitMessage
    Commit message. Defaults to "Prepare release <version>" once the next version is computed.

.PARAMETER Bump
    Which part of the version to bump: patch (default), minor, or major.
    Ignored if -VersionOverride is supplied.

.PARAMETER VersionOverride
    Skip auto-bump entirely and use this exact version, e.g. "2.0.0".
    Use this to jump versions arbitrarily (e.g. 1.x.y -> 2.4.0) instead of
    the normal +1 bump rules. Must be plain Major.Minor.Patch (no prefix,
    no prerelease suffix).

.PARAMETER Rid
    Runtime identifier for the publish. Overrides "Runtime" in release.json (default win-x64).

.PARAMETER TagPrefix
    Prefix used on git tags. Defaults to "v" (matches MinVer's default).

.PARAMETER SkipPush
    If set, commits and tags locally but does not push.

.PARAMETER SkipInstaller
    Do not build the installer even if release.json defines one.

.PARAMETER SkipDeb
    Do not build the Debian packages even if release.json defines a "Deb" section.

.PARAMETER SkipTests
    Do not run the functional tests even if release.json defines a "Test" section.

.PARAMETER Docker
    Also build (and optionally save) the container image described by the "Docker" section
    of release.json. Opt-in: without this switch no docker command is ever run, so the
    section can sit in release.json harmlessly. The image is built after the installer and
    before the tag, so a failed image build stops the release.

.PARAMETER DryRun
    Show what would happen (version, tag, publish command, installer) and stop.

.PARAMETER Yes
    Do not ask for confirmation before committing / tagging / pushing.

.EXAMPLE
    dotnet-release.ps1                                   # release using .\release.json (patch bump)

.EXAMPLE
    dotnet-release.ps1 -Bump minor -SkipPush             # minor release, keep the tag local

.EXAMPLE
    dotnet-release.ps1 -BuildOnly                        # test build + installer, no git changes

.EXAMPLE
    dotnet-release.ps1 -FromTag                          # CI: package the tag that is checked out

.EXAMPLE
    dotnet-release.ps1 -ProjectPath .\BackupBookmarks\BackupBookmarks.csproj   # no release.json needed

.EXAMPLE
    dotnet-release.ps1 -VersionOverride 2.0.0 -DryRun    # show the plan for a 2.0.0 release

.EXAMPLE
    dotnet-release.ps1 -BuildOnly -Docker                # test build: installer + image, no git changes

.EXAMPLE
    dotnet-release.ps1 -Docker -SkipInstaller            # release the image only
#>

[CmdletBinding()]
param(
    [string]$ProjectPath,
    [string]$Config,
    [switch]$BuildOnly,
    [switch]$FromTag,
    [string]$CommitMessage,
    [ValidateSet('patch', 'minor', 'major')]
    [string]$Bump = 'patch',
    [string]$VersionOverride,
    [string]$Rid,
    [string]$TagPrefix,
    [switch]$SkipPush,
    [switch]$SkipInstaller,
    [switch]$SkipDeb,
    [switch]$SkipTests,
    [switch]$Docker,
    [switch]$DryRun,
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'
# git/dotnet/iscc exit codes are checked explicitly (Invoke-Native), so some git queries may "fail" harmlessly
$PSNativeCommandUseErrorActionPreference = $false

if ($BuildOnly -and $FromTag) { throw '-BuildOnly and -FromTag cannot be combined.' }
# true only for a real release run: commit, tag, push and ask first
$release = -not ($BuildOnly -or $FromTag)

#region helpers
function Write-Step([string]$Text) { Write-Host "`n=== $Text" -ForegroundColor Cyan }

function Invoke-Native {
    # run an external program; throw on a non-zero exit code (also on PowerShell 7.0 - 7.2)
    param([string]$FilePath, [string[]]$Arguments)
    Write-Host "> $FilePath $($Arguments -join ' ')" -ForegroundColor DarkGray
    & $FilePath @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$FilePath failed with exit code $LASTEXITCODE" }
}

function Get-Setting {
    # command-line value wins, then release.json, then the default
    param($CommandLine, $FromConfig, $Default)
    if ($null -ne $CommandLine -and "$CommandLine" -ne '') { return $CommandLine }
    if ($null -ne $FromConfig) { return $FromConfig }
    return $Default
}

function Get-LatestTag {
    param([string]$Prefix)

    $pattern = "$Prefix*.*.*"
    $tags = git tag --list $pattern --sort=-v:refname

    if (-not $tags) {
        return $null
    }

    return ($tags | Select-Object -First 1)
}

function Get-NextVersion {
    param(
        [string]$LatestTag,
        [string]$Prefix,
        [string]$BumpPart,
        [string]$First
    )

    if (-not $LatestTag) {
        return $First
    }

    $versionText = $LatestTag.Substring($Prefix.Length)
    # strip any prerelease/metadata suffix like -beta.1 or +sha
    $core = ($versionText -split '[-+]')[0]
    $parts = $core -split '\.'

    [int]$major = $parts[0]
    [int]$minor = $parts[1]
    [int]$patch = $parts[2]

    switch ($BumpPart) {
        'major' { $major++; $minor = 0; $patch = 0 }
        'minor' { $minor++; $patch = 0 }
        'patch' { $patch++ }
    }

    return "$major.$minor.$patch"
}

function Find-InnoCompiler([string]$Configured) {
    if ($Configured) { return $Configured }
    $onPath = Get-Command iscc.exe -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    foreach ($p in @("${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "$env:ProgramFiles\Inno Setup 6\ISCC.exe")) {
        if (Test-Path $p) { return $p }
    }
    throw "Inno Setup compiler (ISCC.exe) not found - install Inno Setup 6, add it to PATH, or set Installer.Compiler in release.json."
}
#endregion

#region locate the repository and the settings
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw "git is not on PATH." }
if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) { throw "dotnet is not on PATH." }

$repoRoot = (git rev-parse --show-toplevel 2>$null)
if (-not $repoRoot) { throw "Not inside a git repository (MinVer needs one)." }
$repoRoot = (Resolve-Path $repoRoot).Path

if (-not $Config) {
    foreach ($candidate in @((Join-Path (Get-Location) 'release.json'), (Join-Path $repoRoot 'release.json'))) {
        if (Test-Path $candidate) { $Config = $candidate; break }
    }
}
$cfg = [pscustomobject]@{}
if ($Config) {
    if (-not (Test-Path $Config)) { throw "Config file not found: $Config" }
    $cfg = Get-Content $Config -Raw | ConvertFrom-Json
    Write-Host "Settings: $Config" -ForegroundColor DarkGray
}
# paths in release.json are relative to the folder of release.json
$baseDir = if ($Config) { Split-Path -Parent (Resolve-Path $Config) } else { (Get-Location).Path }

$ProjectPath   = Get-Setting $ProjectPath $cfg.Project $null
if (-not $ProjectPath) { throw "No project: pass -ProjectPath or set ""Project"" in release.json." }
if (-not [System.IO.Path]::IsPathRooted($ProjectPath)) { $ProjectPath = Join-Path $baseDir $ProjectPath }
if (-not (Test-Path $ProjectPath)) { throw "Project file not found: $ProjectPath" }
if ($ProjectPath -like '*.sln' -or $ProjectPath -like '*.slnx') {
    throw "Pass a .csproj, not a solution (publishing a solution with -o produces NETSDK1194 and unreliable output)."
}
$ProjectPath   = (Resolve-Path $ProjectPath).Path
$projectName   = [System.IO.Path]::GetFileNameWithoutExtension($ProjectPath)

$Rid           = Get-Setting $Rid $cfg.Runtime 'win-x64'
$TagPrefix     = Get-Setting $TagPrefix $cfg.TagPrefix 'v'
$selfContained = [bool](Get-Setting $null $cfg.SelfContained $false)
$singleFile    = [bool](Get-Setting $null $cfg.SingleFile $true)
$firstVersion  = Get-Setting $null $cfg.FirstVersion '1.0.0'
$outputSpec    = Get-Setting $null $cfg.OutputDir 'publish\{tag}'
$exeName       = Get-Setting $null $cfg.ExeName "$projectName.exe"
$commitAll     = [bool](Get-Setting $null $cfg.CommitAll $true)
$remote        = Get-Setting $null $cfg.Remote 'origin'
$publishExtra  = @(@($cfg.PublishArgs) | Where-Object { $_ })
$extraRids     = @(@($cfg.ExtraRuntimes) | Where-Object { $_ -and $_ -ne $Rid })
$preBuild      = @(@($cfg.PreBuild) | Where-Object { $_ })
$installer     = if ($SkipInstaller) { $null } else { $cfg.Installer }
$debCfg        = if ($SkipDeb) { $null } else { $cfg.Deb }
$debScript     = Join-Path $PSScriptRoot 'dotnet-release-deb.ps1'
$testCfg       = if ($SkipTests) { $null } else { $cfg.Test }

# Docker is opt-in: a "Docker" section alone never triggers a build, only -Docker does.
# Asking for it without a section is a mistake worth reporting rather than silently skipping.
$dockerCfg     = $null
if ($Docker) {
    if (-not $cfg.Docker) { throw "-Docker was given but release.json has no ""Docker"" section." }
    $dockerCfg = $cfg.Docker
}
#endregion

#region version and tag
# work from the folder of release.json (or the current folder) - relative paths and pre-build commands resolve from here
Push-Location $baseDir
try {
    $latestTag = Get-LatestTag -Prefix $TagPrefix

    if ($BuildOnly) {
        $nextVersion = $null          # MinVer decides (e.g. 3.0.1-alpha.0.5)
        $newTag = $null
        Write-Host "Latest tag: $($latestTag ?? '(none)')" -ForegroundColor Cyan
        Write-Host "Build only - version from MinVer, no commit/tag/push" -ForegroundColor Cyan
    }
    elseif ($FromTag) {
        $headTag = @(git tag --points-at HEAD --list "$TagPrefix*.*.*" --sort=-v:refname) | Select-Object -First 1
        if (-not $headTag) { throw "-FromTag: HEAD has no tag matching '$TagPrefix*.*.*' (is the tag checked out, with fetch-depth: 0?)." }
        $nextVersion = $headTag.Substring($TagPrefix.Length)
        $newTag = $headTag
        Write-Host "Tag at HEAD: $headTag -> version $nextVersion (no commit/tag/push)" -ForegroundColor Cyan
    }
    else {
        if ($VersionOverride) {
            if ($VersionOverride -notmatch '^\d+\.\d+\.\d+$') {
                throw "VersionOverride must be plain Major.Minor.Patch, e.g. 2.0.0 (got '$VersionOverride')."
            }
            $nextVersion = $VersionOverride
            Write-Host "Latest tag: $($latestTag ?? '(none)')" -ForegroundColor Cyan
            Write-Host "Next version (override): $nextVersion" -ForegroundColor Cyan
        } else {
            $nextVersion = Get-NextVersion -LatestTag $latestTag -Prefix $TagPrefix -BumpPart $Bump -First $firstVersion
            Write-Host "Latest tag: $($latestTag ?? '(none)')" -ForegroundColor Cyan
            Write-Host "Next version: $nextVersion" -ForegroundColor Cyan
        }

        $newTag = "$TagPrefix$nextVersion"
        if (git tag --list $newTag) { throw "Tag $newTag already exists." }
        if (-not (git symbolic-ref -q HEAD)) { throw "HEAD is detached - check out a branch before releasing." }

        if (-not $CommitMessage) {
            $CommitMessage = "Prepare release $nextVersion"
        }
    }

    $tokenTag = $newTag ?? 'build'
    function Resolve-OutputDir([string]$targetRid) {
        $resolved = $outputSpec.Replace('{tag}', $tokenTag).Replace('{version}', ($nextVersion ?? 'build')).Replace('{project}', $projectName)
        if ($resolved.Contains('{rid}')) {
            $resolved = $resolved.Replace('{rid}', $targetRid)
        }
        elseif ($targetRid -ne $Rid) {
            $resolved = "$resolved-$targetRid"
        }
        if (-not [System.IO.Path]::IsPathRooted($resolved)) { $resolved = Join-Path $baseDir $resolved }
        return $resolved
    }

    $outputDir = Resolve-OutputDir $Rid

    $publishArgs = @('publish', $ProjectPath, '-c', 'Release', '-r', $Rid,
                     '--self-contained', $selfContained.ToString().ToLower(), '-o', $outputDir)
    if ($singleFile) { $publishArgs += '-p:PublishSingleFile=true' }
    if ($nextVersion) { $publishArgs += "-p:MinVerVersionOverride=$nextVersion" }
    $publishArgs += $publishExtra

    # The same publish for each extra runtime
    $extraPublishes = @(foreach ($r in $extraRids) {
        $dir = Resolve-OutputDir $r
        $a = @('publish', $ProjectPath, '-c', 'Release', '-r', $r,
               '--self-contained', $selfContained.ToString().ToLower(), '-o', $dir)
        if ($singleFile) { $a += '-p:PublishSingleFile=true' }
        if ($nextVersion) { $a += "-p:MinVerVersionOverride=$nextVersion" }
        $a += $publishExtra
        [pscustomobject]@{ Rid = $r; Dir = $dir; Args = $a }
    })
    $debPublishes = if ($debCfg) { @($extraPublishes | Where-Object Rid -like 'linux-*') } else { @() }
    if ($debCfg -and -not $debPublishes) { Write-Warning 'release.json has a "Deb" section but no linux-* runtime in ExtraRuntimes - no package will be built.' }
    if ($debPublishes -and -not (Test-Path $debScript)) { throw "Deb needs $debScript, which is missing." }
    #endregion

    #region plan / confirmation
    Write-Step 'Plan'
    $dirty = git status --porcelain
    Write-Host "Project      : $ProjectPath"
    Write-Host "Publish      : $Rid, self-contained=$selfContained, single-file=$singleFile -> $outputDir"
    foreach ($x in $extraPublishes) { Write-Host "Also publish : $($x.Rid) -> $($x.Dir)" }
    if ($preBuild.Count) { Write-Host "Pre-build    : $($preBuild -join ' | ')" }
    if ($testCfg) {
        $planTestArgs = if ($BuildOnly) { $testCfg.BuildOnlyArguments } else { $testCfg.Arguments }
        if ($null -ne $planTestArgs) { Write-Host "Tests        : $($testCfg.Command) $(@($planTestArgs) -join ' ')" }
        else { Write-Host "Tests        : skipped for -BuildOnly (no BuildOnlyArguments)" }
    }
    if ($installer) { Write-Host "Installer    : $($installer.Script)" }
    foreach ($x in $debPublishes) {
        $planDebOut = (Get-Setting $null $debCfg.OutputDir '_Output\deb').Replace('{rid}', $x.Rid).Replace('{tag}', $tokenTag).Replace('{version}', ($nextVersion ?? '<MinVer>'))
        Write-Host "Deb          : $($debCfg.Package) $($x.Rid) -> $planDebOut"
    }
    if ($dockerCfg) {
        # Resolve the same tokens region 6b will, so the plan shows the real tags.
        # In -BuildOnly the version is MinVer's and is not known until after the publish.
        $planVer   = $nextVersion ?? '<MinVer>'
        $planTag   = $newTag ?? "$TagPrefix$planVer"
        $planImage = Get-Setting $null $dockerCfg.Image $projectName.ToLower()
        $planTags  = @(@($dockerCfg.Tags) | Where-Object { $_ })
        if (-not $planTags) { $planTags = @('{version}') }
        $planTags  = $planTags | ForEach-Object { "${planImage}:$($_.Replace('{version}', $planVer).Replace('{tag}', $planTag))" }
        $planSave  = if ($dockerCfg.Save) { ' -> ' + $dockerCfg.Save.Replace('{version}', $planVer).Replace('{tag}', $planTag) } else { '' }
        Write-Host "Docker       : $($planTags -join ', ')$planSave"
    }
    if ($release) {
        if ($dirty -and $commitAll) { Write-Host "Commit       : all changes ($(@($dirty).Count) files) - '$CommitMessage'" -ForegroundColor Yellow }
        elseif ($dirty) { Write-Warning "Uncommitted changes will NOT be committed (CommitAll=false) - the release would be built from files that are not in the tag." }
        Write-Host "Tag          : $newTag$(if ($SkipPush) { ' (local only)' } else { " -> push to $remote" })"
    }
    Write-Host "> dotnet $($publishArgs -join ' ')" -ForegroundColor DarkGray

    if ($DryRun) { Write-Host "`nDry run - nothing changed." -ForegroundColor Yellow; return }

    if ($release -and -not $Yes) {
        $answer = Read-Host "`nCommit, build, tag$(if (-not $SkipPush) { ' and push' }) $newTag? (y/N)"
        if ($answer -notmatch '^(y|yes)$') { Write-Host 'Cancelled.' -ForegroundColor Yellow; return }
    }
    #endregion

    #region 1. commit
    if ($release -and $commitAll) {
        Write-Step 'Commit'
        Invoke-Native git @('add', '-A')
        $staged = git diff --cached --name-only
        if ($staged) {
            Invoke-Native git @('commit', '-m', $CommitMessage)
            Write-Host "Committed: $CommitMessage" -ForegroundColor Green
        } else {
            Write-Host "Nothing to commit, continuing with build/tag." -ForegroundColor Yellow
        }
    }
    #endregion

    #region 2. pre-build steps (e.g. a dependency that must be published first)
    foreach ($cmd in $preBuild) {
        Write-Step "Pre-build: $cmd"
        Invoke-Expression $cmd
        if ($LASTEXITCODE -ne 0) { throw "Pre-build step failed with exit code ${LASTEXITCODE}: $cmd" }
    }
    #endregion

    #region 3. clean to avoid stale MinVer/version caching from incremental build
    Write-Step 'Clean'
    $projectDir = Split-Path -Parent $ProjectPath
    # artifacts\ is where Directory.Build.props (UseArtifactsOutput) sends bin/obj/publish
foreach ($dir in @((Join-Path $projectDir 'bin'), (Join-Path $projectDir 'obj'), (Join-Path $repoRoot 'artifacts'), $outputDir) + @($extraPublishes | ForEach-Object Dir)) {
        Write-Host "Removing $dir"
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }
    #endregion

    #region 4. publish
    Write-Step "Publish to $outputDir"
    Invoke-Native dotnet $publishArgs
    #endregion

    #region 5. verify the version actually landed
    $exePath = Join-Path $outputDir $exeName
    $productVersion = $null
    if (Test-Path $exePath) {
        $productVersion = (Get-Item $exePath).VersionInfo.ProductVersion
        Write-Host "Built $exeName -> ProductVersion: $productVersion" -ForegroundColor Green

        if ($nextVersion -and $productVersion -notlike "$nextVersion*") {
            throw "Version mismatch! Expected $nextVersion but got $productVersion. Is MinVer referenced by $projectName? Nothing was tagged."
        }
    } else {
        Write-Warning "Could not find expected output exe at $exePath to verify version (set ExeName in release.json)."
    }
    #endregion

    #region 5a. extra runtimes (only with "ExtraRuntimes") - after the version check, so a mismatch stops first
    foreach ($x in $extraPublishes) {
        Write-Step "Publish $($x.Rid) to $($x.Dir)"
        Invoke-Native dotnet $x.Args
    }
    #endregion

    #region 5b. functional tests against the build just published (only with a "Test" section)
    if ($testCfg) {
        $testArgsSpec = if ($BuildOnly) { $testCfg.BuildOnlyArguments } else { $testCfg.Arguments }

        if ($null -eq $testArgsSpec) {
            Write-Warning "release.json Test has no BuildOnlyArguments - functional tests skipped for -BuildOnly."
        }
        else {
            Write-Step 'Functional tests'
            $testCommand = $testCfg.Command
            if (-not [System.IO.Path]::IsPathRooted($testCommand)) { $testCommand = Join-Path $baseDir $testCommand }
            if (-not (Test-Path $testCommand)) { throw "Test command not found: $testCommand" }

            $testVersion = $nextVersion ?? $productVersion ?? ''
            $testArgs = @(@($testArgsSpec) | ForEach-Object {
                "$_".Replace('{exe}', $exePath).Replace('{publishDir}', $outputDir).Replace('{version}', $testVersion).Replace('{tag}', ($newTag ?? ''))
            })

            # The newest results package written by this run (if the test tool produces one)
            $testStart = Get-Date
            function Get-TestResults {
                if (-not $testCfg.Results) { return $null }
                $pattern = $testCfg.Results
                if (-not [System.IO.Path]::IsPathRooted($pattern)) { $pattern = Join-Path $baseDir $pattern }
                Get-ChildItem -Path $pattern -File -ErrorAction SilentlyContinue |
                    Where-Object LastWriteTime -ge $testStart | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            }

            try {
                Invoke-Native $testCommand $testArgs
            }
            catch {
                $failed = Get-TestResults
                throw "Functional tests failed - nothing was tagged or pushed.$(if ($failed) { " Results: $($failed.FullName)" })"
            }
            Write-Host "Functional tests passed." -ForegroundColor Green

            # Keep the test record with the release output
            $results = Get-TestResults
            if ($results -and $testCfg.CopyResultsTo) {
                $copyTo = $testCfg.CopyResultsTo
                if (-not [System.IO.Path]::IsPathRooted($copyTo)) { $copyTo = Join-Path $baseDir $copyTo }
                if (-not (Test-Path $copyTo)) { New-Item -ItemType Directory -Force -Path $copyTo | Out-Null }
                Copy-Item $results.FullName $copyTo
                Write-Host "Test results -> $(Join-Path $copyTo $results.Name)" -ForegroundColor Green
            }
        }
    }
    #endregion

    #region 6. installer
    if ($installer) {
        Write-Step 'Installer'
        $iscc = Find-InnoCompiler $installer.Compiler
        $issPath = $installer.Script
        if (-not [System.IO.Path]::IsPathRooted($issPath)) { $issPath = Join-Path $baseDir $issPath }
        # the script can use {#PublishDir} to find the published files (see the example .iss)
        $isccArgs = @('/Q', "/DPublishDir=$outputDir")
        if ($installer.Defines) {
            foreach ($d in $installer.Defines.PSObject.Properties) { $isccArgs += "/D$($d.Name)=$($d.Value)" }
        }
        $isccArgs += $issPath
        Invoke-Native $iscc $isccArgs
        Write-Host "Installer built (see the script's OutputDir)." -ForegroundColor Green
    }
    #endregion

    #region 6a. Debian packages (only with a "Deb" section) - the Linux counterpart of the installer
    $builtDebs = @{}    # rid -> .deb paths, for the CI manifest
    foreach ($x in $debPublishes) {
        Write-Step "Deb $($x.Rid)"
        # The version going on the tag, or in -BuildOnly what MinVer put on the exe
        $debFile = & $debScript -Config (Resolve-Path $Config).Path -PublishDir $x.Dir -Rid $x.Rid -Version ($nextVersion ?? $productVersion) -ProjectName $projectName | Select-Object -Last 1
        $builtDebs[$x.Rid] = @($debFile)
    }
    #endregion

    #region 6b. docker image (only with -Docker)
    if ($dockerCfg) {
        Write-Step 'Docker'
        # "Command" lets a Docker-CLI-compatible engine stand in, e.g. podman (no Docker
        # Desktop licence question, and no GUI). build/save/load take the same arguments.
        $engine = Get-Setting $null $dockerCfg.Command 'docker'
        if (-not (Get-Command $engine -ErrorAction SilentlyContinue)) { throw "$engine is not on PATH." }

        # The version stamped on the image: the one we are about to tag, or in -BuildOnly
        # whatever MinVer put on the exe we just published.
        $imageVersion = $nextVersion ?? $productVersion ?? 'build'

        $dockerfile = Get-Setting $null $dockerCfg.Dockerfile 'Dockerfile'
        if (-not [System.IO.Path]::IsPathRooted($dockerfile)) { $dockerfile = Join-Path $baseDir $dockerfile }
        if (-not (Test-Path $dockerfile)) { throw "Dockerfile not found: $dockerfile" }

        $context = Get-Setting $null $dockerCfg.Context $baseDir
        if (-not [System.IO.Path]::IsPathRooted($context)) { $context = Join-Path $baseDir $context }

        $image = Get-Setting $null $dockerCfg.Image $projectName.ToLower()
        $tags  = @(@($dockerCfg.Tags) | Where-Object { $_ })
        if (-not $tags) { $tags = @('{version}') }

        # VERSION is how the Dockerfile feeds MinVerVersionOverride - the build context does not
        # need the git history, so .git can stay out of it (and out of the layer cache).
        $buildArgs = @('build', '-f', $dockerfile, '--build-arg', "VERSION=$imageVersion")
        if ($dockerCfg.Platform) { $buildArgs += @('--platform', $dockerCfg.Platform) }
        if ($dockerCfg.BuildArgs) {
            foreach ($a in $dockerCfg.BuildArgs.PSObject.Properties) { $buildArgs += @('--build-arg', "$($a.Name)=$($a.Value)") }
        }

        $resolvedTags = @()
        foreach ($t in $tags) {
            $resolved = $t.Replace('{version}', $imageVersion).Replace('{tag}', ($newTag ?? "$TagPrefix$imageVersion"))
            $resolvedTags += "${image}:${resolved}"
            $buildArgs += @('-t', "${image}:${resolved}")
        }
        $buildArgs += $context

        Invoke-Native $engine $buildArgs
        Write-Host "Built image(s): $($resolvedTags -join ', ')" -ForegroundColor Green

        # Air-gapped sites load a tar instead of pulling from a registry.
        if ($dockerCfg.Save) {
            $savePath = $dockerCfg.Save.Replace('{version}', $imageVersion).Replace('{tag}', ($newTag ?? "$TagPrefix$imageVersion"))
            if (-not [System.IO.Path]::IsPathRooted($savePath)) { $savePath = Join-Path $baseDir $savePath }
            $saveDir = Split-Path -Parent $savePath
            if ($saveDir -and -not (Test-Path $saveDir)) { New-Item -ItemType Directory -Force -Path $saveDir | Out-Null }

            if ($savePath -like '*.gz') {
                # docker save writes the tar to stdout; compress it on the way out, no temp file
                Write-Host "> $engine save $($resolvedTags[0]) | gzip > $savePath" -ForegroundColor DarkGray
                $raw = [System.IO.File]::Create($savePath)
                try {
                    $gz = New-Object System.IO.Compression.GZipStream($raw, [System.IO.Compression.CompressionLevel]::Optimal)
                    try {
                        $psi = [System.Diagnostics.ProcessStartInfo]::new($engine)
                        'save', $resolvedTags[0] | ForEach-Object { $psi.ArgumentList.Add($_) }
                        $psi.RedirectStandardOutput = $true
                        $psi.UseShellExecute = $false
                        $proc = [System.Diagnostics.Process]::Start($psi)
                        $proc.StandardOutput.BaseStream.CopyTo($gz)
                        $proc.WaitForExit()
                        if ($proc.ExitCode -ne 0) { throw "$engine save failed with exit code $($proc.ExitCode)" }
                    } finally { $gz.Dispose() }
                } finally { $raw.Dispose() }
            }
            else {
                Invoke-Native $engine @('save', '-o', $savePath, $resolvedTags[0])
            }
            Write-Host "Saved image -> $savePath ($([math]::Round((Get-Item $savePath).Length / 1MB, 1)) MB)" -ForegroundColor Green
        }
    }
    #endregion

    #region 7. tag and push - only after everything built
    if ($release) {
        Write-Step 'Tag'
        Invoke-Native git @('tag', $newTag)
        Write-Host "Tagged: $newTag" -ForegroundColor Green

        if (-not $SkipPush) {
            Invoke-Native git @('push', $remote, 'HEAD')
            Invoke-Native git @('push', $remote, $newTag)
            Write-Host "Pushed commit and tag $newTag." -ForegroundColor Green
        } else {
            Write-Host "Skipped push (-SkipPush set). Push later with: git push $remote HEAD; git push $remote $newTag" -ForegroundColor Yellow
        }
    }
    #endregion

    #region 8. CI hand-off: what was built, for the workflow's packaging step
    if ($env:GITHUB_OUTPUT) {
        $manifest = [ordered]@{
            name    = $projectName
            version = [string]($nextVersion ?? $productVersion)
            tag     = [string]$newTag
            builds  = @(
                [ordered]@{ rid = $Rid; dir = $outputDir; debs = @() }
                foreach ($x in $extraPublishes) { [ordered]@{ rid = $x.Rid; dir = $x.Dir; debs = @($builtDebs[$x.Rid]) } }
            )
        }
        "manifest=$($manifest | ConvertTo-Json -Depth 5 -Compress)" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    }
    #endregion

    Write-Step "Done: $projectName $($productVersion ?? $nextVersion ?? '')"
}
finally {
    Pop-Location
}
