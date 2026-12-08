param(
    [ValidatePattern('^v?\d+\.\d+\.\d+$')]
    [string]$Version = '',
    [switch]$Latest,
    [switch]$VerifyProvenance,
    [switch]$VerifyReleaseAttestation,
    [int]$StartupSeconds = 6,
    [string]$WorkDirectory = (Join-Path $env:TEMP 'sims4-translator-release-verify')
)

$ErrorActionPreference = 'Stop'

$Repo = 'huuhungn/sims4-translator'
# Releases up to v2.3.6 were built while the repository was anhtahaylove/sims4-translator. Their attestations
# stayed with that owner when the repository moved, so only releases published before the move are checked
# against that signer. The publish date comes from GitHub and cannot be set by whoever creates a release.
$LegacySignerOwner = 'anhtahaylove'
$LegacyPublishedBefore = [datetimeoffset]'2026-06-08T00:00:00Z'
$AppName = 'The Sims 4 Translator Plus'
$Headers = @{
    'User-Agent' = 'sims4-translator-release-verifier'
}

if ($Version -and $Latest) {
    throw 'Use either -Version or -Latest, not both.'
}
if (-not $Version -and -not $Latest) {
    $Latest = $true
}

function Invoke-Step {
    param(
        [string]$Name,
        [scriptblock]$Command
    )

    Write-Host "==> $Name"
    & $Command
}

function Assert-Command {
    param(
        [string]$Name,
        [string]$InstallHint
    )

    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "$Name is required for provenance verification. $InstallHint"
    }
}

function Get-Release {
    if ($Latest) {
        return Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers $Headers
    }

    $CleanVersion = $Version.TrimStart('v')
    return Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/tags/v$CleanVersion" -Headers $Headers
}

function Get-AssetUrl {
    param(
        [object]$Release,
        [string]$Name
    )

    $Asset = $Release.assets | Where-Object { $_.name -eq $Name } | Select-Object -First 1
    if (-not $Asset) {
        throw "Release asset not found: $Name"
    }
    return $Asset.browser_download_url
}

$Release = Get-Release
$ReleaseVersion = $Release.tag_name.TrimStart('v')
$ZipName = "The-Sims-4-Translator-Plus-v$ReleaseVersion-windows.zip"
$ChecksumName = "$ZipName.sha256"
$SigstoreName = "$ZipName.sigstore.json"
$RunDir = Join-Path $WorkDirectory "v$ReleaseVersion"
$ExtractDir = Join-Path $RunDir 'app'
$DownloadZip = Join-Path $RunDir $ZipName
$DownloadChecksum = Join-Path $RunDir $ChecksumName
$DownloadSigstore = Join-Path $RunDir $SigstoreName

if (Test-Path $RunDir) {
    Remove-Item -LiteralPath $RunDir -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $RunDir | Out-Null

Invoke-Step "Download $ZipName and checksum" {
    Invoke-WebRequest -Uri (Get-AssetUrl $Release $ZipName) -OutFile $DownloadZip -Headers $Headers
    Invoke-WebRequest -Uri (Get-AssetUrl $Release $ChecksumName) -OutFile $DownloadChecksum -Headers $Headers
    if ($VerifyProvenance) {
        Invoke-WebRequest -Uri (Get-AssetUrl $Release $SigstoreName) -OutFile $DownloadSigstore -Headers $Headers
    }
}

Invoke-Step 'Verify SHA256 checksum' {
    $ExpectedText = Get-Content -LiteralPath $DownloadChecksum -Raw
    $ExpectedHash = [regex]::Match($ExpectedText, '[A-Fa-f0-9]{64}').Value.ToUpperInvariant()
    if (-not $ExpectedHash) {
        throw "Checksum file does not contain a SHA256 hash: $DownloadChecksum"
    }

    $ActualHash = (Get-FileHash -LiteralPath $DownloadZip -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($ActualHash -ne $ExpectedHash) {
        throw "Checksum mismatch. Expected $ExpectedHash, got $ActualHash"
    }
    Write-Host "SHA256 OK: $ActualHash"
}

if ($VerifyReleaseAttestation) {
    Invoke-Step 'Verify immutable GitHub release attestation' {
        Assert-Command 'gh' 'Install GitHub CLI from https://cli.github.com/ and try again.'

        $Tag = "v$ReleaseVersion"
        & gh release verify $Tag --repo $Repo
        if ($LASTEXITCODE -ne 0) {
            throw "GitHub immutable release attestation verification failed. Releases published before the repository moved to $Repo (v2.3.6 and older) cannot be checked this way; use -VerifyProvenance instead."
        }

        & gh release verify-asset $Tag $DownloadZip --repo $Repo
        if ($LASTEXITCODE -ne 0) {
            throw 'GitHub immutable release asset verification failed.'
        }
    }
}

if ($VerifyProvenance) {
    Invoke-Step 'Verify GitHub attestation and cosign signature' {
        Assert-Command 'gh' 'Install GitHub CLI from https://cli.github.com/ and try again.'
        Assert-Command 'cosign' 'Install cosign from https://docs.sigstore.dev/cosign/system_config/installation/ and try again.'

        $IsLegacyRelease = ([datetimeoffset]$Release.published_at) -lt $LegacyPublishedBefore
        if ($IsLegacyRelease) {
            $SignerRepo = "$LegacySignerOwner/sims4-translator"
            & gh attestation verify $DownloadZip --owner $LegacySignerOwner --signer-workflow "$SignerRepo/.github/workflows/release-build.yml"
        } else {
            $SignerRepo = $Repo
            & gh attestation verify $DownloadZip --repo $Repo --signer-workflow "$SignerRepo/.github/workflows/release-build.yml"
        }
        if ($LASTEXITCODE -ne 0) {
            throw "GitHub artifact attestation verification failed (expected signer: $SignerRepo)."
        }

        $IdentityRegex = "^https://github\.com/$([regex]::Escape($SignerRepo))/\.github/workflows/release-build\.yml@refs/tags/v$([regex]::Escape($ReleaseVersion))$"
        & cosign verify-blob `
            --bundle $DownloadSigstore `
            --certificate-identity-regexp $IdentityRegex `
            --certificate-oidc-issuer 'https://token.actions.githubusercontent.com' `
            $DownloadZip
        if ($LASTEXITCODE -ne 0) {
            throw 'cosign keyless signature verification failed.'
        }
    }
}

Invoke-Step 'Extract release ZIP' {
    Expand-Archive -LiteralPath $DownloadZip -DestinationPath $ExtractDir -Force
}

Invoke-Step 'Verify release layout' {
    $ExePath = Join-Path $ExtractDir "$AppName.exe"
    $LanguagesPath = Join-Path $ExtractDir 'prefs\languages.xml'
    $FontPath = Join-Path $ExtractDir 'fonts\RobotoRegular.ttf'
    $BundledConfig = Join-Path $ExtractDir 'prefs\config.xml'

    foreach ($Path in @($ExePath, $LanguagesPath, $FontPath)) {
        if (-not (Test-Path -LiteralPath $Path)) {
            throw "Missing expected file: $Path"
        }
    }
    if (Test-Path -LiteralPath $BundledConfig) {
        throw 'Release ZIP must not include prefs\config.xml.'
    }
}

Invoke-Step 'Smoke start app' {
    $ExePath = Join-Path $ExtractDir "$AppName.exe"
    $UserConfig = Join-Path $RunDir 'user-config'
    $SmokeCwd = Join-Path $RunDir 'cwd'
    New-Item -ItemType Directory -Force -Path $UserConfig | Out-Null
    New-Item -ItemType Directory -Force -Path $SmokeCwd | Out-Null

    $OldConfigDir = $env:SIMS4_TRANSLATOR_CONFIG_DIR
    $env:SIMS4_TRANSLATOR_CONFIG_DIR = $UserConfig
    try {
        $Process = Start-Process -FilePath $ExePath -WorkingDirectory $SmokeCwd -WindowStyle Hidden -PassThru
        Start-Sleep -Seconds $StartupSeconds
        if ($Process.HasExited) {
            throw "Release app exited early with code $($Process.ExitCode)."
        }
        Stop-Process -Id $Process.Id -Force
    } finally {
        $env:SIMS4_TRANSLATOR_CONFIG_DIR = $OldConfigDir
    }

    $ConfigPath = Join-Path $UserConfig 'config.xml'
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "App did not create a user config file: $ConfigPath"
    }
}

Write-Host "Release verification passed: $($Release.tag_name)"
Write-Host "Verified files are in: $RunDir"
