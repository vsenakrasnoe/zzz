<#
.SYNOPSIS
    Pushes src/, scripts/, .github/, and .gitignore to https://github.com/vsenakrasnoe/zzz
    in a single atomic commit using the GitHub REST Git Data API (no git installation required).

.DESCRIPTION
    Requires a GitHub Personal Access Token (PAT):
      - Classic PAT: scopes `repo` + `workflow`
      - Fine-grained PAT: repository `vsenakrasnoe/zzz` with Contents (Read & Write) + Workflows (Read & Write)

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\push_to_github.ps1 -TriggerWorkflows
#>

param(
    [string]$Owner = "vsenakrasnoe",
    [string]$Repo = "zzz",
    [string]$Branch = "",
    [string]$CommitMessage = "feat: TTCustomMod Stage 4 complete (Modules 1-5, build/sync fixes)",
    [string]$Token = $env:GITHUB_TOKEN,
    [switch]$TriggerWorkflows
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if ([string]::IsNullOrWhiteSpace($Token)) {
    $sec = Read-Host -Prompt "Enter GitHub Personal Access Token (needs repo + workflow scopes)" -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
        $Token = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

if ([string]::IsNullOrWhiteSpace($Token)) {
    throw "GitHub token is required."
}

$projectRoot = Split-Path -Parent $PSScriptRoot
$apiBase = "https://api.github.com/repos/$Owner/$Repo"
$headers = @{
    "Authorization"        = "Bearer $Token"
    "Accept"               = "application/vnd.github+json"
    "X-GitHub-Api-Version" = "2022-11-28"
    "User-Agent"           = "TTCustomMod-PushScript/1.0"
}

function Invoke-GH {
    param(
        [string]$Method,
        [string]$Uri,
        [object]$Body = $null
    )
    $params = @{
        Method      = $Method
        Uri         = $Uri
        Headers     = $headers
        ContentType = "application/json; charset=utf-8"
    }
    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Depth 10 -Compress
        $params["Body"] = [System.Text.Encoding]::UTF8.GetBytes($json)
    }
    return Invoke-RestMethod @params
}

Write-Host "Checking repository $Owner/$Repo ..." -ForegroundColor Cyan
$repoInfo = Invoke-GH -Method "GET" -Uri $apiBase
if ([string]::IsNullOrWhiteSpace($Branch)) {
    $Branch = $repoInfo.default_branch
    if ([string]::IsNullOrWhiteSpace($Branch)) { $Branch = "main" }
}
Write-Host "Target branch: $Branch" -ForegroundColor Cyan

# Resolve current branch HEAD commit & tree
$refInfo = Invoke-GH -Method "GET" -Uri "$apiBase/git/ref/heads/$Branch"
$baseCommitSha = $refInfo.object.sha
$baseCommit = Invoke-GH -Method "GET" -Uri "$apiBase/git/commits/$baseCommitSha"
$baseTreeSha = $baseCommit.tree.sha
Write-Host "Base commit: $($baseCommitSha.Substring(0, 10))"

# Collect files to upload (strictly src/, scripts/, .github/, .gitignore)
$filesToPush = New-Object System.Collections.Generic.List[string]
foreach ($dir in @("src", "scripts", ".github")) {
    $fullDir = Join-Path $projectRoot $dir
    if (Test-Path $fullDir) {
        Get-ChildItem -Path $fullDir -Recurse -File | ForEach-Object {
            $rel = $_.FullName.Substring($projectRoot.Length + 1).Replace('\', '/')
            # Skip generated embedded DB and any stray build/temp files
            if ($rel -eq "src/core/sb_embedded_db_data.cpp") { return }
            if ($rel -match '\.(exe|o|obj|dylib|bin|wav|mp4)$') { return }
            if ($rel -match '^\.github/workflows/.*\.txt$') { return }
            $filesToPush.Add($rel)
        }
    }
}
if (Test-Path (Join-Path $projectRoot ".gitignore")) {
    $filesToPush.Add(".gitignore")
}

Write-Host "Uploading $($filesToPush.Count) files as Git blobs..." -ForegroundColor Cyan
$treeEntries = New-Object System.Collections.Generic.List[object]

foreach ($relPath in ($filesToPush | Sort-Object)) {
    $absPath = Join-Path $projectRoot ($relPath.Replace('/', '\'))
    $bytes = [System.IO.File]::ReadAllBytes($absPath)
    $b64 = [Convert]::ToBase64String($bytes)

    $blob = Invoke-GH -Method "POST" -Uri "$apiBase/git/blobs" -Body @{
        content  = $b64
        encoding = "base64"
    }

    $mode = if ($relPath -match '\.py$|\.sh$') { "100755" } else { "100644" }
    $treeEntries.Add(@{
        path = $relPath
        mode = $mode
        type = "blob"
        sha  = $blob.sha
    })
    Write-Host "  + $relPath"
}

# Remove legacy .txt workflow placeholders if they exist remotely
$existingTree = Invoke-GH -Method "GET" -Uri "$apiBase/git/trees/${baseTreeSha}?recursive=1"
foreach ($item in $existingTree.tree) {
    if ($item.path -in @(".github/workflows/build.txt", ".github/workflows/sync-db.txt")) {
        $treeEntries.Add(@{
            path = $item.path
            mode = "100644"
            type = "blob"
            sha  = $null
        })
        Write-Host "  - $($item.path) (cleanup)" -ForegroundColor Yellow
    }
}

Write-Host "Creating Git tree & commit..." -ForegroundColor Cyan
$newTree = Invoke-GH -Method "POST" -Uri "$apiBase/git/trees" -Body @{
    base_tree = $baseTreeSha
    tree      = $treeEntries.ToArray()
}

$newCommit = Invoke-GH -Method "POST" -Uri "$apiBase/git/commits" -Body @{
    message = $CommitMessage
    tree    = $newTree.sha
    parents = @($baseCommitSha)
}

$null = Invoke-GH -Method "PATCH" -Uri "$apiBase/git/refs/heads/$Branch" -Body @{
    sha   = $newCommit.sha
    force = $false
}

Write-Host "PUSH SUCCESS! Commit: $($newCommit.sha)" -ForegroundColor Green
Write-Host "Repository: https://github.com/$Owner/$Repo/commit/$($newCommit.sha)" -ForegroundColor Green

if ($TriggerWorkflows) {
    foreach ($wf in @("sync-db.yml", "build.yml")) {
        try {
            $null = Invoke-GH -Method "POST" -Uri "$apiBase/actions/workflows/$wf/dispatches" -Body @{
                ref = $Branch
            }
            Write-Host "Triggered workflow: $wf" -ForegroundColor Green
        } catch {
            Write-Warning "Could not trigger $wf automatically: $($_.Exception.Message)"
        }
    }
}

Write-Host "Actions URL: https://github.com/$Owner/$Repo/actions" -ForegroundColor Cyan
