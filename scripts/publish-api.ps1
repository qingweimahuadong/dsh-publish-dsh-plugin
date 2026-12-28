<#
.SYNOPSIS
  通过 GitHub REST API 发布 DSH 插件：建仓库、设置 topics、提交代码、发 Release、提市场 PR。

.DESCRIPTION
  与 publish.ps1 的区别：本脚本**完全不使用 git**，全部通过 `gh api` 完成，
  因此可以在 DSH 的工具沙箱里直接运行（沙箱禁止 git push 所需的凭据管道）。

  首次发布：
    .\publish-api.ps1 -PluginDir <插件目录> -Category vision `
      -DescriptionEn "One sentence ending with a period." `
      -DescriptionZh "一句话中文" `
      -Topics dsh,dsh-plugin,deepseek-harness

  版本更新（仓库已存在）：
    .\publish-api.ps1 -AllowUpdate ...

  只预览：
    .\publish-api.ps1 -DryRun

  前置：gh 已安装并 `gh auth login` 过（token 需要 repo 权限）。

.PARAMETER PluginDir
  插件目录；默认当前目录。

.PARAMETER RepoName
  GitHub 仓库名；默认取 package.json 的 name。

.PARAMETER Category
  市场分类：agi ui usage theme model identity session memory tools wsl browser
  vision voice docs skill workflow git notify dev security remote market fun

.PARAMETER DescriptionEn
  市场英文一句话描述：句号结尾，不能含「冒号+空格」。

.PARAMETER DescriptionZh
  市场中文一句话描述；缺省用英文。

.PARAMETER Topics
  GitHub topics，逗号分隔；目标 15–20 个，覆盖功能/对象/场景/平台。脚本会补齐 5 个核心生态词，少于 12 个时警告，超过 20 个截断。

.PARAMETER ReleaseNotes
  Release 说明；缺省自动生成。

.PARAMETER Tarball
  已有的 tarball 路径；缺省用 pnpm/npm 现场打包。

.PARAMETER SkipMarket
  只发 GitHub，不提市场 PR。

.PARAMETER AllowUpdate
  仓库已存在时允许追加提交（版本更新）。

.PARAMETER DryRun
  只打印将要执行的步骤，不联网、不写任何东西。
#>
[CmdletBinding()]
param(
    [string]$PluginDir = (Get-Location).Path,
    [string]$RepoName = '',
    [string]$Category = 'tools',
    [string]$DescriptionEn = '',
    [string]$DescriptionZh = '',
    [string[]]$Topics = @('dsh', 'dsh-plugin', 'deepseek-harness', 'deepseek', 'deepseek-plugin', 'plugin'),
    [string]$ReleaseNotes = '',
    [string]$ReleaseNotesFile = '',
    [string]$Tarball = '',
    [switch]$SkipMarket,
    [switch]$AllowUpdate,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$pluginArg = $PluginDir

# -File 调用时逗号不会拆成数组，这里统一按逗号再拆一次。
$topicList = @()
foreach ($entry in $Topics) {
    foreach ($part in ([string]$entry -split ',')) {
        $trimmed = $part.Trim()
        if ($trimmed -ne '' -and $topicList -notcontains $trimmed) { $topicList += $trimmed }
    }
}

# Skill rule: topics are the main discovery surface. Keep the core ecosystem
# tags, warn on a thin list, and respect GitHub's hard limit of 20.
foreach ($core in @('dsh', 'dsh-plugin', 'deepseek-harness', 'deepseek', 'deepseek-plugin')) {
    if ($topicList -notcontains $core) { $topicList += $core }
}
if ($topicList.Count -gt 20) {
    $topicList = @($topicList | Select-Object -First 20)
    Write-Host "   WARNING: GitHub 最多 20 个 topics，已截断到 20 个。补词前先删无关词。" -ForegroundColor Yellow
}
if ($topicList.Count -lt 12) {
    Write-Host "   WARNING: Topics 只有 $($topicList.Count) 个。目标 15–20 个：覆盖功能、对象、场景/收益、平台，别只写 dsh 生态默认词。" -ForegroundColor Yellow
}

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "== $Text ==" -ForegroundColor Cyan
}

function Write-Warn([string]$Text) {
    Write-Host "   $Text" -ForegroundColor Yellow
}

function Fail([string]$Message) {
    Write-Host ''
    Write-Host "ERROR: $Message" -ForegroundColor Red
    exit 1
}

function Test-Native([string]$Command, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'SilentlyContinue'
    try {
        & $Command @Arguments *> $null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    } finally {
        $ErrorActionPreference = $previous
    }
}

# 调 gh 并返回完整输出；失败即退出。$Json=false 时只打印前 400 字符，避免刷屏。
function Invoke-Gh([string]$Label, [string[]]$Arguments, [switch]$Quiet) {
    Write-Host "-> $Label"
    if ($DryRun) {
        Write-Host ("   [dry-run] gh " + ($Arguments -join ' ')) -ForegroundColor DarkGray
        return ''
    }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'SilentlyContinue'
    try {
        $output = & gh @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    $text = ($output | Out-String).Trim()
    if (-not $Quiet -and $text -ne '') {
        Write-Host ('   ' + $text.Substring(0, [Math]::Min(400, $text.Length))) -ForegroundColor DarkGray
    }
    if ($code -ne 0) { Fail "$Label 失败（exit $code）`n$text" }
    return $text
}

function Write-JsonFile([string]$Name, $Value) {
    $path = Join-Path $script:TempDir $Name
    [System.IO.File]::WriteAllText($path, ($Value | ConvertTo-Json -Depth 8 -Compress), (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

function Quote-Yaml([string]$Value) {
    return "'" + ($Value -replace "'", "''") + "'"
}

# ── 0. 检查 ──────────────────────────────────────────────────────────────────

Write-Step '检查插件目录'

$PluginDir = (Resolve-Path -LiteralPath $pluginArg).Path
$manifestPath = Join-Path $PluginDir 'package.json'
if (-not (Test-Path -LiteralPath $manifestPath)) { Fail "找不到 $manifestPath" }
$manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
$packageName = [string]$manifest.name
$version = [string]$manifest.version
if ([string]::IsNullOrWhiteSpace($packageName)) { Fail 'package.json 缺少 name' }
if ([string]::IsNullOrWhiteSpace($version)) { Fail 'package.json 缺少 version' }
$patchRel = ''
if ($manifest.dsh -and $manifest.dsh.bundle -and $manifest.dsh.bundle.patch) { $patchRel = [string]$manifest.dsh.bundle.patch }
if ([string]::IsNullOrWhiteSpace($patchRel)) { Fail 'package.json 没有 dsh.bundle.patch —— 市场会拒收' }
if (-not (Test-Path -LiteralPath (Join-Path $PluginDir $patchRel))) { Fail "dsh.bundle.patch 指向的 $patchRel 不存在" }
if ([string]::IsNullOrWhiteSpace($RepoName)) { $RepoName = $packageName }
$tag = "v$version"
Write-Host "   插件：$packageName@$version  目录：$PluginDir"

Write-Step '检查 GitHub CLI'
$ghCommand = Get-Command gh -ErrorAction SilentlyContinue
if (-not $ghCommand) {
    $fallback = 'C:\Program Files\GitHub CLI\gh.exe'
    if (Test-Path -LiteralPath $fallback) {
        $env:PATH = 'C:\Program Files\GitHub CLI;' + $env:PATH
        $ghCommand = Get-Command gh -ErrorAction SilentlyContinue
    }
}
if (-not $ghCommand) { Fail '缺少 GitHub CLI（gh）。执行：winget install --id GitHub.cli -e --source winget' }
if (-not $DryRun) {
    if (-not (Test-Native 'gh' @('auth', 'status'))) { Fail 'gh 未登录。执行：gh auth login' }
}
$owner = '<owner>'
if (-not $DryRun) {
    $owner = ((& gh api user --jq .login) | Select-Object -First 1)
    if ([string]::IsNullOrWhiteSpace($owner)) { Fail '读取 GitHub 用户名失败' }
}
Write-Host "   账号：$owner"
$repoUrl = "https://github.com/$owner/$RepoName"

$script:TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("dsh-publish-api-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $script:TempDir | Out-Null
try {

# ── 1. 仓库 ─────────────────────────────────────────────────────────────────

Write-Step '仓库'
$repoExists = (-not $DryRun) -and (Test-Native 'gh' @('repo', 'view', "$owner/$RepoName"))
$repoEmpty = $false
if ($repoExists) {
    Write-Host "   仓库已存在：$repoUrl"
    if (-not $AllowUpdate) {
        Fail '仓库已存在。版本更新请加 -AllowUpdate；首次发布请检查 -RepoName 是否写错。'
    }
    $view = (Invoke-Gh '读取仓库状态' @('repo', 'view', "$owner/$RepoName", '--json', 'isEmpty') -Quiet) | ConvertFrom-Json
    $repoEmpty = ($view.isEmpty -eq $true)
} else {
    $description = $DescriptionEn
    if ([string]::IsNullOrWhiteSpace($description)) { $description = [string]$manifest.description }
    if ([string]::IsNullOrWhiteSpace($description)) { $description = $packageName }
    Invoke-Gh '创建公开仓库' @('repo', 'create', "$owner/$RepoName", '--public', '--description', $description) | Out-Null
    $repoEmpty = $true
}

# ── 2. topics ───────────────────────────────────────────────────────────────

if ($topicList.Count -gt 0) {
    Write-Step 'GitHub topics'
    $topicsBody = Write-JsonFile 'topics.json' @{ names = @($topicList) }
    Invoke-Gh '设置 topics' @('api', '--method', 'PUT', "repos/$owner/$RepoName/topics", '--input', $topicsBody) | Out-Null
    Write-Host ('   ' + ($topicList -join ', '))
}

# ── 3. 提交代码（Git Data API）──────────────────────────────────────────────

Write-Step '提交代码'
if ($DryRun) {
    Write-Host '   [dry-run] 跳过 blobs / tree / commit / ref'
} else {
    if ($repoEmpty) {
        Write-Host '   空仓库：先创建初始提交'
        $seed = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("node_modules/`n*.tgz`ndata/`n*.log`n.tmp/`n"))
        $seedBody = Write-JsonFile 'seed.json' @{ message = 'chore: initial commit'; content = $seed }
        Invoke-Gh '初始提交' @('api', '--method', 'PUT', "repos/$owner/$RepoName/contents/.gitignore", '--input', $seedBody) | Out-Null
    }
    $refRaw = Invoke-Gh '读取 main' @('api', "repos/$owner/$RepoName/git/ref/heads/main") -Quiet
    $ref = $refRaw | ConvertFrom-Json
    $parentSha = $ref.object.sha
    $commitRaw = Invoke-Gh '读取父提交' @('api', "repos/$owner/$RepoName/git/commits/$parentSha") -Quiet
    $baseTree = ($commitRaw | ConvertFrom-Json).tree.sha
    Write-Host "   父提交：$($parentSha.Substring(0,7))  基础树：$($baseTree.Substring(0,7))"

    $files = Get-ChildItem $PluginDir -Recurse -File | Where-Object {
        $_.FullName -notmatch '\\node_modules\\|\\\.git\\|\\\.tmp\\|\\data\\' -and $_.Extension -ne '.tgz'
    } | Sort-Object FullName
    $entries = @()
    $index = 0
    foreach ($file in $files) {
        $relative = $file.FullName.Substring($PluginDir.Length + 1).Replace('\', '/')
        $base64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($file.FullName))
        $blobBody = Write-JsonFile ("blob-$index.json") @{ content = $base64; encoding = 'base64' }
        $blob = Invoke-Gh "  blob $relative" @('api', '--method', 'POST', "repos/$owner/$RepoName/git/blobs", '--input', $blobBody) -Quiet
        $entries += @{ path = $relative; mode = '100644'; type = 'blob'; sha = ($blob | ConvertFrom-Json).sha }
        $index += 1
    }
    Write-Host "   文件：$($entries.Count)"

    $treeBody = Write-JsonFile 'tree.json' @{ base_tree = $baseTree; tree = $entries }
    $tree = Invoke-Gh '创建 tree' @('api', '--method', 'POST', "repos/$owner/$RepoName/git/trees", '--input', $treeBody) -Quiet
    $treeSha = ($tree | ConvertFrom-Json).sha

    if ($treeSha -eq $baseTree) {
        $commitSha = $parentSha
        Write-Host '   文件无变化，跳过提交'
    } else {
        $commitBody = Write-JsonFile 'commit.json' @{ message = "release: $packageName $version"; tree = $treeSha; parents = @($parentSha) }
        $commit = Invoke-Gh '创建 commit' @('api', '--method', 'POST', "repos/$owner/$RepoName/git/commits", '--input', $commitBody) -Quiet
        $commitSha = ($commit | ConvertFrom-Json).sha

        $refBody = Write-JsonFile 'ref.json' @{ sha = $commitSha; force = $true }
        Invoke-Gh '更新 main' @('api', '--method', 'PATCH', "repos/$owner/$RepoName/git/refs/heads/main", '--input', $refBody) | Out-Null
        Write-Host "   新提交：$($commitSha.Substring(0,7))"
    }
}

# ── 4. tarball 与 Release ───────────────────────────────────────────────────

Write-Step '打包并创建 Release'
$tarballPath = ''
if ($Tarball -ne '') {
    if (-not (Test-Path -LiteralPath $Tarball)) { Fail "找不到 -Tarball 指定的文件：$Tarball" }
    $tarballPath = (Resolve-Path -LiteralPath $Tarball).Path
} elseif (-not $DryRun) {
    $runtimeRoot = Join-Path $env:USERPROFILE '.dsh\dsh-runtimes\dsh-primary-runtime\dependencies'
    $nodeExe = Join-Path $runtimeRoot 'node\bin\node.exe'
    $pnpmMjs = Join-Path $runtimeRoot 'pnpm\bin\pnpm.mjs'
    $packed = $false
    if ((Test-Path -LiteralPath $nodeExe) -and (Test-Path -LiteralPath $pnpmMjs)) {
        Push-Location $PluginDir
        try {
            Get-ChildItem -Filter '*.tgz' -File | Remove-Item -Force -ErrorAction SilentlyContinue
            & $nodeExe $pnpmMjs pack *> $null
            $packed = ($LASTEXITCODE -eq 0)
        } finally { Pop-Location }
    }
    if (-not $packed) {
        $npm = Get-Command npm -ErrorAction SilentlyContinue
        if ($npm) {
            Push-Location $PluginDir
            try {
                & npm pack *> $null
                $packed = ($LASTEXITCODE -eq 0)
            } finally { Pop-Location }
        }
    }
    if (-not $packed) { Fail '找不到可用的 pnpm/npm 打包；可用 -Tarball 指定已有文件' }
    $tarballPath = (Get-ChildItem -LiteralPath $PluginDir -Filter '*.tgz' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName
}
$assetName = ''
if ($tarballPath -ne '') { $assetName = Split-Path -Leaf $tarballPath }
$tarballUrl = ''
if ($assetName -ne '') { $tarballUrl = "$repoUrl/releases/download/$tag/$assetName" }
Write-Host "   tarball：$(if ($assetName -eq '') { '(dry-run)' } else { $assetName })"

if (-not [string]::IsNullOrWhiteSpace($ReleaseNotesFile)) {
    if (-not (Test-Path -LiteralPath $ReleaseNotesFile)) { Fail "ReleaseNotesFile not found: $ReleaseNotesFile" }
    $ReleaseNotes = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $ReleaseNotesFile).Path, [System.Text.Encoding]::UTF8)
}if ([string]::IsNullOrWhiteSpace($ReleaseNotes)) {
    $ReleaseNotes = "v$version`n`n安装：``dsh plugin --profile desktop add $repoUrl``"
}
$notesPath = Join-Path $script:TempDir 'release-notes.md'
[System.IO.File]::WriteAllText($notesPath, $ReleaseNotes, (New-Object System.Text.UTF8Encoding($false)))

$releaseExists = (-not $DryRun) -and (Test-Native 'gh' @('release', 'view', $tag, '--repo', "$owner/$RepoName"))
if (-not $DryRun) {
    if (-not $releaseExists) {
        Invoke-Gh "创建 Release $tag" @('release', 'create', $tag, $tarballPath, '--repo', "$owner/$RepoName", '--title', $tag, '--notes-file', $notesPath) | Out-Null
    } else {
        Invoke-Gh "上传附件到 $tag" @('release', 'upload', $tag, $tarballPath, '--repo', "$owner/$RepoName", '--clobber') | Out-Null
    }
}

# ── 5. 市场条目 PR ──────────────────────────────────────────────────────────

$marketPrUrl = ''
if (-not $SkipMarket) {
    Write-Step '插件市场条目'
    if ([string]::IsNullOrWhiteSpace($DescriptionEn)) {
        $DescriptionEn = [string]$manifest.description
        if ([string]::IsNullOrWhiteSpace($DescriptionEn)) { Fail '缺少 -DescriptionEn' }
        Write-Warn '未提供 -DescriptionEn，改用 package.json 的 description'
    }
    if ([string]::IsNullOrWhiteSpace($DescriptionZh)) { $DescriptionZh = $DescriptionEn }
    if ($DescriptionEn -match ':\s') { Fail '英文描述里出现「冒号+空格」，YAML 会解析错，请改写' }

    $marketRepo = 'awesome-dsh-plugin/awesome-dsh-plugin'
    $entryPath = "data/plugins/$owner`__$RepoName.yml"
    $branch = "add-$RepoName"
    $forkRepo = "$owner/awesome-dsh-plugin"

    $yamlLines = @(
        "url: $repoUrl"
        "name: $owner/$RepoName"
        "category: $Category"
    )
    if ($tarballUrl -ne '') { $yamlLines += "tarball: $tarballUrl" }
    $yamlLines += 'description:'
    $yamlLines += ('  en: ' + (Quote-Yaml $DescriptionEn))
    $yamlLines += ('  zh: ' + (Quote-Yaml $DescriptionZh))
    $yaml = ($yamlLines -join "`n") + "`n"
    $yaml -split "`n" | ForEach-Object { Write-Host ('   ' + $_) -ForegroundColor DarkGray }

    if ($DryRun) {
        Write-Host '   [dry-run] 跳过 fork / 分支 / 文件 / PR' -ForegroundColor DarkGray
    } else {
        if (-not (Test-Native 'gh' @('repo', 'view', $forkRepo))) {
            Invoke-Gh 'fork 市场仓库' @('repo', 'fork', $marketRepo, '--clone=false') | Out-Null
        }
        $upstreamSha = ((& gh api "repos/$marketRepo/git/ref/heads/main" 2>$null) | ConvertFrom-Json).object.sha
        if ([string]::IsNullOrWhiteSpace($upstreamSha)) { Fail '读取市场仓库 main 失败' }

        # 已经有一个本插件相关的开放 PR？有就更新它，避免重复 PR。
        $openPullsRaw = Invoke-Gh '列出市场开放 PR' @('api', "repos/$marketRepo/pulls?state=open&per_page=100") -Quiet
        $openPulls = @()
        if (-not [string]::IsNullOrWhiteSpace($openPullsRaw)) {
            # PowerShell 7 的 ConvertFrom-Json 会把整个数组当成一个对象输出，@() 不会自动摊平。
            $parsed = ConvertFrom-Json -InputObject $openPullsRaw
            foreach ($item in @($parsed)) { if ($null -ne $item) { $openPulls += $item } }
        }
        $candidates = @($openPulls | Where-Object {
            $_.user.login -eq $owner -and ($_.head.ref -eq $branch -or $_.title -like "*$RepoName*")
        })
        $mine = $null
        if ($candidates.Count -gt 0) { $mine = $candidates[0] }

        $targetRepo = $forkRepo
        $targetBranch = $branch
        $needPr = $true
        if ($null -ne $mine) {
            $targetRepo = $mine.head.repo.full_name
            $targetBranch = $mine.head.ref
            $needPr = $false
            Write-Host "   更新已有 PR #$($mine.number)（${targetRepo}:${targetBranch}）"
        }

        if ($needPr) {
            # 干净的分支：存在就先删掉，始终从 upstream main 起步
            if (Test-Native 'gh' @('api', "repos/$forkRepo/git/ref/heads/$branch")) {
                Invoke-Gh '删除旧分支' @('api', '--method', 'DELETE', "repos/$forkRepo/git/refs/heads/$branch") | Out-Null
            }
            $branchBody = Write-JsonFile 'market-branch.json' @{ ref = "refs/heads/$branch"; sha = $upstreamSha }
            Invoke-Gh "创建分支 $branch" @('api', '--method', 'POST', "repos/$forkRepo/git/refs", '--input', $branchBody) | Out-Null
        }

        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($yaml))
        $putPayload = @{
            message = "Add $owner/$RepoName entry"
            content = $encoded
            branch = $targetBranch
        }
        # 更新已有条目：同名文件已存在时 Contents API 必须带 sha，否则 422/404。
        $fileApi = "repos/$targetRepo/contents/${entryPath}?ref=$targetBranch"
        if (Test-Native 'gh' @('api', $fileApi)) {
            $existingRaw = Invoke-Gh '读取已有条目' @('api', $fileApi) -Quiet
            $existingSha = ''
            if (-not [string]::IsNullOrWhiteSpace($existingRaw)) {
                $existingSha = [string]((ConvertFrom-Json -InputObject $existingRaw).sha)
            }
            if ($existingSha -ne '') { $putPayload.sha = $existingSha }
        }
        $putBody = Write-JsonFile 'market-file.json' $putPayload
        Invoke-Gh '写入市场条目' @('api', '--method', 'PUT', "repos/$targetRepo/contents/$entryPath", '--input', $putBody) | Out-Null

        if ($needPr) {
            $prBodyText = @(
                "Adds **$packageName** - $DescriptionEn"
                ''
                "Install: ``dsh plugin --profile desktop add $repoUrl``"
                ''
                "Repository: $repoUrl"
                "Release: $repoUrl/releases/tag/$tag"
            ) -join "`n"
            $pullBody = Write-JsonFile 'market-pr.json' @{
                title = "Add $owner/$RepoName ($Category)"
                head = "$owner`:$branch"
                base = 'main'
                body = $prBodyText
            }
            $created = Invoke-Gh '创建市场 PR' @('api', '--method', 'POST', "repos/$marketRepo/pulls", '--input', $pullBody) -Quiet
            $marketPrUrl = ($created | ConvertFrom-Json).html_url
        } else {
            $marketPrUrl = $mine.html_url
        }
    }
}

# ── 6. 汇总 ─────────────────────────────────────────────────────────────────

Write-Step '完成'
Write-Host "   仓库：   $repoUrl"
Write-Host "   Release：$repoUrl/releases/tag/$tag"
if ($tarballUrl -ne '') { Write-Host "   安装包： $tarballUrl" }
if ($marketPrUrl -ne '') { Write-Host "   市场 PR：$marketPrUrl" }
Write-Host ''
Write-Host '   安装命令：'
Write-Host "     dsh plugin --profile desktop add $repoUrl" -ForegroundColor Green
Write-Host ''

} finally {
    if (Test-Path -LiteralPath $script:TempDir) {
        Remove-Item -LiteralPath $script:TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
