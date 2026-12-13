#Requires -Version 7.4
<#
.SYNOPSIS
    Builds a Debian package (.deb) from a dotnet publish folder - on Windows, with no WSL, Docker or dpkg.

.DESCRIPTION
    The Linux counterpart of the Inno Setup step in dotnet-release.ps1, which calls it for each "ExtraRuntimes"
    publish whose runtime has a Debian architecture. It can also be run on its own against any publish folder.

    A .deb is an "ar" archive of three members: debian-binary ("2.0"), control.tar.gz (package metadata and the
    maintainer scripts) and data.tar.gz (the files, laid out from /). The tars are written by .NET's
    System.Formats.Tar, which sets Unix modes and root:root ownership exactly - which a copy from Windows cannot,
    so the executable bit is right on the target.

    Settings come from the "Deb" section of release.json (relative paths resolve from its folder):

        Package       package name, lower case, e.g. "blenderinterface-nutrien"      (required)
        Description   one line; "DescriptionLong" adds the extended text
        Maintainer    "Name <email>"                                                  (required)
        Depends       "adduser, dotnet-runtime-10.0", or per architecture:
                      { "amd64": "...", "armhf": "..." }
        Section       default "misc";  Priority  default "optional";  Homepage  optional
        InstallDir    where the publish goes, default "/opt/{package}"
        Executable    the apphost to mark executable, default the project name (no extension)
        ConfigDir     default "/etc/{package}"
        ConfigFiles   publish files MOVED to ConfigDir and listed as conffiles - dpkg then never overwrites a
                      locally edited copy on upgrade, e.g. ["appsettings.json", "appsettings.Template.json"]
        Template      folder of files laid over /, plus DEBIAN\ with the maintainer scripts (postinst, prerm,
                      postrm, preinst). Text files get LF line endings and these tokens replaced, in their
                      contents and in their file names (usr\lib\systemd\system\{package}.service):
                      {package} {version} {installdir} {configdir} {exe}
                      DEBIAN\* scripts are 0755; everything else 0644. Files under etc\ become conffiles.
        Architectures runtime -> Debian architecture; default linux-x64=amd64, linux-arm=armhf, linux-arm64=arm64
        OutputDir     where the .deb is written, default "_Output\deb"; tokens {version} {debversion} {package}
                      {arch} {rid}, e.g. "_Output\{package}_{debversion}\{arch}" for a folder per version and one per
                      architecture inside it. The file keeps its full Debian name either way - repository tools
                      (reprepro, aptly) file it by that name.

    The file is named {package}_{debversion}_{arch}.deb. The Debian version is the SemVer with "-" turned into
    "~" (3.0.0-alpha.0.33 -> 3.0.0~alpha.0.33), so a pre-release sorts BEFORE its release, as SemVer intends.

.EXAMPLE
    dotnet-release-deb.ps1 -Config release.json -PublishDir _Publish\MyApp-linux-x64 -Rid linux-x64 -Version 3.0.0-alpha.0.33
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$Config,
    [Parameter(Mandatory)] [string]$PublishDir,
    [Parameter(Mandatory)] [string]$Rid,
    [Parameter(Mandatory)] [string]$Version,
    [string]$ProjectName
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-Octal([string]$text) { [System.IO.UnixFileMode][Convert]::ToInt32($text, 8) }
$Mode755 = Get-Octal '755'
$Mode644 = Get-Octal '644'

#region settings
$Config  = (Resolve-Path $Config).Path
$baseDir = Split-Path -Parent $Config
$cfgAll  = Get-Content $Config -Raw | ConvertFrom-Json
$deb     = $cfgAll.PSObject.Properties['Deb']?.Value
if (-not $deb) { throw "release.json has no ""Deb"" section." }

function Get-Opt($name, $default) {
    $p = $deb.PSObject.Properties[$name]
    if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { return $p.Value }
    return $default
}
function Resolve-FromBase([string]$path) {
    if ([System.IO.Path]::IsPathRooted($path)) { return $path }
    return Join-Path $baseDir $path
}

$package = Get-Opt 'Package' $null
if (-not $package -or $package -cnotmatch '^[a-z0-9][a-z0-9+.-]+$') { throw "Deb.Package '$package' is not a valid Debian package name (lower case, digits, + . -)." }
$maintainer = Get-Opt 'Maintainer' $null
if (-not $maintainer) { throw 'Deb.Maintainer is required ("Name <email>").' }

$archMap = @{ 'linux-x64' = 'amd64'; 'linux-arm' = 'armhf'; 'linux-arm64' = 'arm64' }
$archCfg = Get-Opt 'Architectures' $null
if ($archCfg) { foreach ($p in $archCfg.PSObject.Properties) { $archMap[$p.Name] = $p.Value } }
$arch = $archMap[$Rid]
if (-not $arch) { throw "No Debian architecture for runtime '$Rid' (add it to Deb.Architectures)." }

if (-not $ProjectName) {
    $proj = $cfgAll.PSObject.Properties['Project']?.Value
    $ProjectName = if ($proj) { [System.IO.Path]::GetFileNameWithoutExtension($proj) } else { $package }
}

$installDir  = (Get-Opt 'InstallDir' '/opt/{package}').Replace('{package}', $package).TrimEnd('/')
$configDir   = (Get-Opt 'ConfigDir' '/etc/{package}').Replace('{package}', $package).TrimEnd('/')
$exe         = Get-Opt 'Executable' $ProjectName
$configFiles = @(Get-Opt 'ConfigFiles' @())

$dependsCfg = Get-Opt 'Depends' ''
$depends = if ($dependsCfg -is [string]) { $dependsCfg } else { $dependsCfg.PSObject.Properties[$arch]?.Value ?? '' }

# SemVer -> Debian: build metadata dropped, pre-release "-" -> "~" (sorts before the release)
$debVersion = ($Version -split '\+')[0] -replace '-', '~'
if ($debVersion -notmatch '^[0-9]') { throw "Version '$Version' does not start with a digit." }

$outputDir = Resolve-FromBase ((Get-Opt 'OutputDir' '_Output\deb').Replace('{debversion}', $debVersion).Replace('{version}', $Version).Replace('{package}', $package).Replace('{arch}', $arch).Replace('{rid}', $Rid))
$PublishDir = (Resolve-Path $PublishDir).Path

$tokens = [ordered]@{ '{package}' = $package; '{version}' = $Version; '{installdir}' = $installDir; '{configdir}' = $configDir; '{exe}' = $exe }
#endregion

#region the package's files: @{ Path = "/opt/x/file"; Bytes = byte[]; Mode = UnixFileMode }
$files = [System.Collections.Generic.List[object]]::new()
$conffiles = [System.Collections.Generic.List[string]]::new()
$utf8 = [System.Text.UTF8Encoding]::new($false)

function Add-PackageFile([string]$path, [byte[]]$bytes, [System.IO.UnixFileMode]$mode) {
    if ($files | Where-Object Path -eq $path) { throw "Two files map to $path." }
    $files.Add([pscustomobject]@{ Path = $path; Bytes = $bytes; Mode = $mode })
}

function Test-Text([byte[]]$bytes) {
    $n = [Math]::Min($bytes.Length, 8000)
    for ($i = 0; $i -lt $n; $i++) { if ($bytes[$i] -eq 0) { return $false } }
    return $true
}

# Template text: LF endings, no BOM, tokens replaced
function Convert-TemplateText([byte[]]$bytes) {
    $text = $utf8.GetString($bytes).TrimStart([char]0xFEFF).Replace("`r`n", "`n")
    foreach ($t in $tokens.GetEnumerator()) { $text = $text.Replace($t.Key, $t.Value) }
    return $utf8.GetBytes($text)
}

# 1. the publish folder -> InstallDir (ConfigFiles -> ConfigDir)
foreach ($f in Get-ChildItem $PublishDir -Recurse -File) {
    $rel = [System.IO.Path]::GetRelativePath($PublishDir, $f.FullName).Replace('\', '/')
    $bytes = [System.IO.File]::ReadAllBytes($f.FullName)

    if ($configFiles -contains $rel) {
        $target = "$configDir/$rel"
        Add-PackageFile $target $bytes $Mode644
        $conffiles.Add($target)
        continue
    }

    $mode = if ($rel -eq $exe -or $rel -like '*.so' -or $rel -like '*.sh') { $Mode755 } else { $Mode644 }
    Add-PackageFile "$installDir/$rel" $bytes $mode
}
foreach ($c in $configFiles) {
    if (-not ($conffiles -contains "$configDir/$c")) { throw "ConfigFiles names '$c', which is not in $PublishDir." }
}
if (-not ($files | Where-Object Path -eq "$installDir/$exe")) { throw "The executable '$exe' is not in $PublishDir (set Deb.Executable)." }

# 2. the template: files laid over /, DEBIAN\ scripts to the control tar
$controlExtra = [ordered]@{}
$templateCfg = Get-Opt 'Template' $null
if ($templateCfg) {
    $template = Resolve-FromBase $templateCfg
    if (-not (Test-Path $template)) { throw "Deb.Template folder not found: $template" }
    foreach ($f in Get-ChildItem $template -Recurse -File) {
        $rel = [System.IO.Path]::GetRelativePath($template, $f.FullName).Replace('\', '/')
        foreach ($t in $tokens.GetEnumerator()) { $rel = $rel.Replace($t.Key, $t.Value) }   # e.g. {package}.service
        $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
        if (Test-Text $bytes) { $bytes = Convert-TemplateText $bytes }

        if ($rel -like 'DEBIAN/*') {
            $name = $rel.Substring(7)
            if ($name -in 'control', 'conffiles', 'md5sums') { throw "Template DEBIAN\$name is generated - remove it." }
            $controlExtra[$name] = $bytes
            continue
        }

        Add-PackageFile "/$rel" $bytes $Mode644
        if ($rel -like 'etc/*') { $conffiles.Add("/$rel") }
    }
}
#endregion

#region tar.gz writer
$mtime = [DateTimeOffset]::UtcNow

function New-TarGz([object[]]$entries, [bool]$withDirs) {
    $ms = [System.IO.MemoryStream]::new()
    $gz = [System.IO.Compression.GZipStream]::new($ms, [System.IO.Compression.CompressionLevel]::Optimal, $true)
    $tar = [System.Formats.Tar.TarWriter]::new($gz, [System.Formats.Tar.TarEntryFormat]::Gnu, $false)
    try {
        $write = {
            param($type, $name, $mode, $bytes)
            $e = [System.Formats.Tar.GnuTarEntry]::new($type, $name)
            $e.Mode = $mode; $e.Uid = 0; $e.Gid = 0; $e.UserName = 'root'; $e.GroupName = 'root'
            $e.ModificationTime = $mtime
            if ($null -ne $bytes) { $e.DataStream = [System.IO.MemoryStream]::new($bytes) }
            $tar.WriteEntry($e)
        }

        if ($withDirs) {
            # every parent folder, root first, so dpkg creates them root:root 0755
            $dirs = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
            foreach ($en in $entries) {
                $d = [System.IO.Path]::GetDirectoryName($en.Path).Replace('\', '/')
                while ($d -and $d -ne '/') { [void]$dirs.Add($d); $d = [System.IO.Path]::GetDirectoryName($d).Replace('\', '/') }
            }
            & $write ([System.Formats.Tar.TarEntryType]::Directory) './' $Mode755 $null
            foreach ($d in $dirs) { & $write ([System.Formats.Tar.TarEntryType]::Directory) ".$d/" $Mode755 $null }
        }

        foreach ($en in ($entries | Sort-Object Path -CaseSensitive)) {
            & $write ([System.Formats.Tar.TarEntryType]::RegularFile) ".$($en.Path)" $en.Mode $en.Bytes
        }
    }
    finally { $tar.Dispose(); $gz.Dispose() }
    return , $ms.ToArray()
}
#endregion

#region control
$totalBytes = 0L
foreach ($f in $files) { $totalBytes += $f.Bytes.Length }
$installedKb = [Math]::Ceiling($totalBytes / 1024)

$description = Get-Opt 'Description' $package
$long = Get-Opt 'DescriptionLong' ''
$descText = $description
if ($long) {
    # extended lines start with a space; a blank line is " ."
    $descText += "`n" + (($long -split "`r?`n" | ForEach-Object { if ($_.Trim()) { " $_" } else { ' .' } }) -join "`n")
}

$control = [ordered]@{
    'Package'        = $package
    'Version'        = $debVersion
    'Architecture'   = $arch
    'Maintainer'     = $maintainer
    'Installed-Size' = $installedKb
    'Depends'        = $depends
    'Section'        = Get-Opt 'Section' 'misc'
    'Priority'       = Get-Opt 'Priority' 'optional'
    'Homepage'       = Get-Opt 'Homepage' ''
    'Description'    = $descText
}
$controlText = ($control.GetEnumerator() | Where-Object { "$($_.Value)" -ne '' } | ForEach-Object { "$($_.Key): $($_.Value)" }) -join "`n"

$md5 = [System.Security.Cryptography.MD5]::Create()
$md5Text = ($files | Sort-Object Path -CaseSensitive | ForEach-Object {
    ([Convert]::ToHexString($md5.ComputeHash($_.Bytes))).ToLower() + '  ' + $_.Path.TrimStart('/')
}) -join "`n"

$controlEntries = [System.Collections.Generic.List[object]]::new()
$controlEntries.Add([pscustomobject]@{ Path = '/control'; Bytes = $utf8.GetBytes("$controlText`n"); Mode = $Mode644 })
$controlEntries.Add([pscustomobject]@{ Path = '/md5sums'; Bytes = $utf8.GetBytes("$md5Text`n"); Mode = $Mode644 })
if ($conffiles.Count) {
    $controlEntries.Add([pscustomobject]@{ Path = '/conffiles'; Bytes = $utf8.GetBytes((($conffiles | Sort-Object -CaseSensitive) -join "`n") + "`n"); Mode = $Mode644 })
}
foreach ($k in $controlExtra.Keys) {
    $mode = if ($k -in 'preinst', 'postinst', 'prerm', 'postrm', 'config') { $Mode755 } else { $Mode644 }
    $controlEntries.Add([pscustomobject]@{ Path = "/$k"; Bytes = $controlExtra[$k]; Mode = $mode })
}
#endregion

#region ar archive
$controlTar = New-TarGz $controlEntries.ToArray() $false
$dataTar    = New-TarGz $files.ToArray() $true

if (-not (Test-Path $outputDir)) { New-Item -ItemType Directory -Force -Path $outputDir | Out-Null }
$debPath = Join-Path $outputDir "${package}_${debVersion}_${arch}.deb"

$ascii = [System.Text.Encoding]::ASCII
$out = [System.IO.File]::Create($debPath)
try {
    $out.Write($ascii.GetBytes("!<arch>`n"))
    $epoch = $mtime.ToUnixTimeSeconds()
    foreach ($m in @(
        @{ Name = 'debian-binary';  Bytes = $ascii.GetBytes("2.0`n") },
        @{ Name = 'control.tar.gz'; Bytes = $controlTar },
        @{ Name = 'data.tar.gz';    Bytes = $dataTar })) {
        # 60-byte header: name 16, mtime 12, uid 6, gid 6, mode 8, size 10, "`\n"
        $header = $m.Name.PadRight(16) + "$epoch".PadRight(12) + '0'.PadRight(6) + '0'.PadRight(6) + '100644'.PadRight(8) + "$($m.Bytes.Length)".PadRight(10) + '`' + "`n"
        $out.Write($ascii.GetBytes($header))
        $out.Write($m.Bytes)
        if ($m.Bytes.Length % 2) { $out.WriteByte(10) }
    }
}
finally { $out.Dispose() }
#endregion

Write-Host "Built $debPath ($([math]::Round((Get-Item $debPath).Length / 1MB, 1)) MB; $($files.Count) files, $($conffiles.Count) conffiles; Depends: $(if ($depends) { $depends } else { '(none)' }))" -ForegroundColor Green
$debPath
