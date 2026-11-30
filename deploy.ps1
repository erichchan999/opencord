# opencord - deploy to the machine that hosts opencord, from Windows.
#
#   .\deploy.ps1                deploy the latest main from GitHub
#   .\deploy.ps1 -Ref <commit>  deploy another pushed commit or branch, such as an older one to roll back
#   .\deploy.ps1 -Force         restart without waiting for running requests to finish
#   .\deploy.ps1 -Status        show what the host is running
#   .\deploy.ps1 -Logs          follow the host's logs (Ctrl+C to stop following)
#
# The host is named in .deploy-target (not committed), one line: user@host,
# with :folder after it when the clone is not ~/opencord. The host needs an
# SSH key login, Docker, a git clone of this repo and its own secrets/. It
# fetches from GitHub, so only pushed commits can be deployed. The work
# happens there, in deploy.sh.
param([string]$Ref = 'main', [switch]$Force, [switch]$Status, [switch]$Logs)

# Native tools (git, ssh) write progress to stderr; Windows PowerShell 5.1
# would turn that into errors under 'Stop'. Exit codes are checked instead.
$ErrorActionPreference = 'Continue'
$here = $PSScriptRoot

$targetFile = Join-Path $here '.deploy-target'
if (-not (Test-Path $targetFile)) {
    throw 'Missing .deploy-target. Put the host in it as user@host, such as pi@192.168.1.50, with :folder after it if the clone is not ~/opencord.'
}
$target = Get-Content $targetFile | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') } | Select-Object -First 1
$sshHost, $folder = "$target" -split ':', 2
if (-not $folder) { $folder = 'opencord' }
# Both go into a command line on the host, so keep them to plain characters.
if ($sshHost -notmatch '^[\w.@-]+$' -or $folder -notmatch '^[\w./~-]+$') {
    throw ".deploy-target should be user@host or user@host:folder, not '$target'."
}

function Invoke-Host($command) {
    & ssh -o BatchMode=yes $sshHost $command
}

if ($Status) { Invoke-Host "cd $folder && ./start.sh --status"; exit $LASTEXITCODE }
if ($Logs) { & ssh -t $sshHost "cd $folder && ./start.sh --logs"; exit $LASTEXITCODE }

# Work out the commit, and make sure the host can fetch it from GitHub.
& git -C $here fetch -q origin
if ($LASTEXITCODE -ne 0) { throw 'git fetch failed.' }
$sha = & git -C $here rev-parse -q --verify "origin/$Ref^{commit}" 2>$null
if ($sha) {
    $mine = & git -C $here rev-parse -q --verify "refs/heads/$Ref^{commit}" 2>$null
    if ($mine) {
        $unpushed = & git -C $here rev-list --count "$sha..$mine"
        if ([int]$unpushed -gt 0) { throw "Your $Ref has $unpushed commit(s) that are not on GitHub yet. Push first (git push), then deploy." }
        $current = & git -C $here branch --show-current
        if ($current -eq $Ref -and (& git -C $here status --porcelain)) {
            throw "You have uncommitted changes on $Ref. Commit and push them, or stash them, so what you deploy is what you tested."
        }
    }
} else {
    $sha = & git -C $here rev-parse -q --verify "$Ref^{commit}" 2>$null
    if (-not $sha) { throw "Unknown branch or commit: $Ref" }
    if (-not (& git -C $here branch -r --contains $sha)) { throw "$Ref is not on GitHub yet. Push it first: the host fetches from there." }
}

Write-Host "Deploying $(& git -C $here log -1 --format='%h %s' $sha) to $sshHost"
# deploy.sh comes from the commit being deployed, or from main for a commit
# older than deploy.sh itself.
$flags = if ($Force) { ' --force' } else { '' }
Invoke-Host "cd $folder && git fetch -q origin && { git show ${sha}:deploy.sh 2>/dev/null || git show origin/main:deploy.sh; } | sh -s -- $sha$flags"
if ($LASTEXITCODE -ne 0) {
    Write-Host 'Deploy failed. See above for what the host is running now.' -ForegroundColor Red
    exit 1
}
