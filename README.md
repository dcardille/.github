# Reusable GitHub Actions Workflows

Reusable workflows and build scripts for my .NET projects.

## Contents

| Path | Purpose |
|---|---|
| `.github/workflows/dotnet-release.yml` | Main reusable workflow: build, package and release a .NET project |
| `.github/workflows/dotnet-build.yml` | Just build, no release (future) |
| `.github/workflows/dotnet-test.yml` | Run tests (future) |
| `scripts/dotnet-release.ps1` | The release/build tool, also used locally (`release.json` driven) |
| `scripts/dotnet-release-deb.ps1` | Debian package builder used by the tool |

## Usage in your project

```yaml
# .github/workflows/release.yml
name: Release

on:
  push:
    tags:
      - '*.*.*'

permissions:
  contents: write   # needed to create the release if the repository default is read-only

jobs:
  release:
    uses: dcardille/.github/.github/workflows/dotnet-release.yml@main
```

The workflow picks one of two modes.

### Mode 1: the repository has a `release.json` (recommended)

The build is done by `scripts/dotnet-release.ps1 -FromTag`, the same tool used locally, so CI and a
local release produce the same thing. Project, runtimes, single-file, self-contained, Debian packages
and the version check all come from `release.json`; the workflow inputs `project-path`, `runtime`,
`self-contained` and `ready-to-run` are ignored (put extra switches such as `-p:DebugType=embedded` or
`-p:PublishReadyToRun=true` in `PublishArgs`).

- `-FromTag` builds the version of the tag that was pushed (`v1.2.3` becomes `1.2.3`): no commit, tag or push.
  The release run on your machine pushes the tag, and the tag starts this workflow.
- The tag must match `TagPrefix` in `release.json` (default `v`).
- Release assets: a zip of the main runtime, the `.deb` files, and a zip for every extra runtime that has no `.deb`.
- A single job covers every runtime, so do not call the workflow once per runtime in this mode.
- Installer and Docker sections of `release.json` are not part of the CI run (`Installer` needs Inno Setup, Docker is opt-in).

### Mode 2: no `release.json`

The original behavior: one runtime per call, driven by the inputs below.

```yaml
jobs:
  release-windows:
    uses: dcardille/.github/.github/workflows/dotnet-release.yml@main
    with:
      project-path: 'src/MyApp/MyApp.csproj'
      runtime: 'win-x64'
      self-contained: false
  release-linux:
    uses: dcardille/.github/.github/workflows/dotnet-release.yml@main
    with:
      runtime: 'linux-x64'
```

## Parameters

| Parameter | Description | Default | Mode |
|---|---|---|---|
| `project-path` | Path to the `.csproj` file | `**/*.csproj` | 2 only |
| `dotnet-version` | .NET SDK version | `10.0.x` | both |
| `runtime` | Target runtime (win-x64, linux-x64, ...) | `win-x64` | 2 only |
| `self-contained` | Build as self-contained | `false` | 2 only |
| `ready-to-run` | Enable ReadyToRun compilation | `false` | 2 only |
| `create-release` | Create a GitHub release | `true` | both |
| `tools-ref` | Branch or tag of this repository to take `scripts/` from | `main` | 1 only |

## Requirements

Your .NET projects should:

- use MinVer for versioning (add the MinVer NuGet package)
- use semantic version tags (e.g. `1.2.0`, `v2.0.0`)
- have a `.csproj` file
- in mode 1, have a `release.json` in the repository root

This repository must be readable by the calling repository (public, or shared through the
organization/user setting for reusable workflows), because mode 1 checks it out to fetch `scripts/`.

## Versioning workflow

1. Make changes and commit.
2. Run `dotnet-release.ps1` locally (it computes the next version, builds, tags and pushes), or tag by hand: `git tag 1.2.0` and `git push origin 1.2.0`.
3. GitHub Actions builds the tag and creates the release.

## License

MIT
