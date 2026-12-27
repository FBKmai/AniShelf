# Run only after pushing the desired commit to the current private branch.
# This never pushes, changes visibility, changes budgets or requests signing secrets.
[CmdletBinding()]
param(
    [ValidateSet('Duo', 'Compat', 'Both')][string]$Channel = 'Duo',
    [switch]$CheckOnly
)
$ErrorActionPreference = 'Stop'
Push-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)
try {
    $repo = gh repo view --json nameWithOwner,isPrivate | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or !$repo.isPrivate -or $repo.nameWithOwner -ne 'FBKmai/AniShelf') {
        throw 'Expected the private FBKmai/AniShelf repository. Check gh authentication and git origin.'
    }
    $branch = git branch --show-current
    if (!$branch -or $LASTEXITCODE -ne 0) { throw 'Check out a branch first.' }
    $commit = git rev-parse HEAD
    $remote = gh api "repos/$($repo.nameWithOwner)/git/ref/heads/$branch" --jq '.object.sha'
    if ($LASTEXITCODE -ne 0 -or $commit -ne $remote) { throw 'Push the local branch before starting a build.' }
    git diff --quiet HEAD --
    if ($LASTEXITCODE -ne 0) { throw 'There are uncommitted changes to tracked files.' }
    Write-Host "Private build: $branch @ $commit ($Channel)"
    if ($CheckOnly) { return }
    $url = gh workflow run ios.yml --ref $branch -f "channel=$Channel"
    if ($LASTEXITCODE -ne 0 -or "$url" -notmatch '/actions/runs/(\d+)') {
        throw 'Could not identify a dispatched build. Check gh run list before trying again.'
    }
    $run = $Matches[1]
    Write-Host $url
    gh run watch $run --interval 20 --exit-status
    if ($LASTEXITCODE -ne 0) {
        gh run view $run
        throw 'Build did not succeed. See job annotations above. No files downloaded.'
    }
    $built = gh run view $run --json headSha --jq '.headSha'
    if ($LASTEXITCODE -ne 0 -or $built -ne $commit) { throw 'Unexpected workflow commit.' }
    $channels = if ($Channel -eq 'Both') { 'Duo'; 'Compat' } else { $Channel }
    foreach ($target in $channels) {
        $base = "AniShelf-$target-Unsigned"
        $destination = Join-Path (Get-Location).Path "artifacts/$target/build-$run"
        gh run download $run -n $base -D $destination
        if ($LASTEXITCODE -ne 0) { throw "Artifact download failed: $base" }
        $ipa = Join-Path $destination "$base.ipa"
        $expected = (Get-Content -LiteralPath "$ipa.sha256" -Raw).Trim().Split(' ')[0]
        if ($expected -notmatch '^[a-fA-F0-9]{64}$' -or (Get-FileHash -LiteralPath $ipa -Algorithm SHA256).Hash -ne $expected) {
            throw "Invalid IPA checksum: $ipa"
        }
        Write-Host "Verified unsigned IPA: $ipa"
    }
} finally {
    Pop-Location
}
