<#
.SYNOPSIS
  一键发布 DSH 插件：建仓库 / 推送 / 打标签 / 发 Release（附 tarball）/ 提市场 PR。

.DESCRIPTION
  放在插件目录里运行（默认把脚本所在目录当作插件目录）：
    .\publish.ps1                                  # 完整发布
    .\publish.ps1 -DryRun                          # 只打印将要执行的命令，不联网
    .\publish.ps1 -SkipMarket                      # 不发市场 PR
    .\publish.ps1 -Category security -DescriptionEn "..." -DescriptionZh "..."

  前置：装好 GitHub CLI 并登录过一次
    winget install --id GitHub.cli -e --source winget
    gh auth login
#>
[CmdletBinding()]
param(
    [string]$PluginDir = $PSScriptRoot,
    [string]$RepoName = '',
    [string]$Category = 'tools',
    [string]$DescriptionEn = '',
    [string]$DescriptionZh = '',
    [string]$ReleaseNotes = '',
    [string]$ReleaseNotesFile = '',
    [switch]$DryRun,
    [switch]$SkipMarket
)

$ErrorActionPreference = 'Stop'

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "== $Text ==" -ForegroundColor Cyan
}

function Fail([string]$Message) {
    Write-Host ''
    Write-Host "ERROR: $Message" -ForegroundColor Red
    exit 1
}

function Write-Warn([string]$Message) {
    Write-Host "   $Message" -ForegroundColor Yellow
}

# 运行一条必须成功的命令；失败即退出。
function Invoke-Native([string]$Label, [string]$Command, [string[]]$Arguments) {
    Write-Host "-> $Label"
    if ($DryRun) {
        Write-Host ("   [dry-run] " + $Command + ' ' + ($Arguments -join ' ')) -ForegroundColor DarkGray
        return ''
    }
    # 原生命令写 stderr 时（例如 git 的 warning），PS 5.1 会把它当错误抛；这里临时放宽，
    # 只看退出码。真正的失败由 exit code 判定。
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'SilentlyContinue'
    try {
        $output = & $Command @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    if ($output) { $output | ForEach-Object { Write-Host ('   ' + $_) -ForegroundColor DarkGray } }
    if ($code -ne 0) { Fail "$Label 失败（exit $code）" }
    return ($output -join "`n")
}

# 只探测成败，不允许失败输出中断脚本（PowerShell 5.1 会把原生命令 stderr 当错误）。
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

function Quote-Yaml([string]$Value) {
    return "'" + ($Value -replace "'", "''") + "'"
}

# ── 0. 基本检查 ───────────────────────────────────────────────────────────────

Write-Step '检查插件目录'

$PluginDir = (Resolve-Path -LiteralPath $PluginDir).Path
$manifestPath = Join-Path $PluginDir 'package.json'
if (-not (Test-Path -LiteralPath $manifestPath)) { Fail "找不到 $manifestPath" }

$manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
$packageName = [string]$manifest.name
$version = [string]$manifest.version
if ([string]::IsNullOrWhiteSpace($packageName)) { Fail 'package.json 缺少 name' }
if ([string]::IsNullOrWhiteSpace($version)) { Fail 'package.json 缺少 version' }

$patchRel = $null
if ($manifest.dsh -and $manifest.dsh.bundle -and $manifest.dsh.bundle.patch) {
    $patchRel = [string]$manifest.dsh.bundle.patch
}
if ([string]::IsNullOrWhiteSpace($patchRel)) {
    Fail 'package.json 没有 dsh.bundle.patch —— 这样的包无法被 dsh plugin add 安装，市场也会拒收'
}
if (-not (Test-Path -LiteralPath (Join-Path $PluginDir $patchRel))) {
    Fail "dsh.bundle.patch 指向的 $patchRel 不存在"
}

if ([string]::IsNullOrWhiteSpace($RepoName)) { $RepoName = $packageName }
$tag = "v$version"

Write-Host "   插件：$packageName@$version"
Write-Host "   目录：$PluginDir"
Write-Host "   仓库：$RepoName"

# ── 1. 工具与登录 ─────────────────────────────────────────────────────────────

Write-Step '检查 GitHub CLI'

$gh = Get-Command gh -ErrorAction SilentlyContinue
if (-not $gh) {
    $fallback = 'C:\Program Files\GitHub CLI\gh.exe'
    if (Test-Path -LiteralPath $fallback) {
        $gh = [pscustomobject]@{ Source = $fallback }
        $env:PATH = 'C:\Program Files\GitHub CLI;' + $env:PATH
    } elseif ($DryRun) {
        Write-Warn '[dry-run] 未安装 gh，只演示流程'
        $gh = [pscustomobject]@{ Source = 'gh (not installed)' }
    } else {
        Write-Warn 'gh 未安装。先执行：winget install --id GitHub.cli -e --source winget'
        Fail '缺少 GitHub CLI（gh）'
    }
}
Write-Host "   gh: $($gh.Source)"

if (-not $DryRun) {
    if (-not (Test-Native 'gh' @('auth', 'status'))) {
        Write-Warn '尚未登录 GitHub。执行：gh auth login'
        Fail 'gh 未登录'
    }
    # 让 git 的 HTTPS 推送复用 gh 的凭据（幂等）。失败只警告：
    # 沙箱/只读环境可能写不了全局 .gitconfig，而推送凭据也可能已经配好。
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'SilentlyContinue'
    & gh auth setup-git *> $null
    $helperCode = $LASTEXITCODE
    $ErrorActionPreference = $previous
    if ($helperCode -ne 0) {
        Write-Warn 'gh auth setup-git 未成功（可能无权写全局 git 配置）；若推送要求登录，手动执行一次 gh auth setup-git'
    }
}

$owner = ''
if (-not $DryRun) {
    $owner = ((& gh api user --jq .login) | Select-Object -First 1)
    if ([string]::IsNullOrWhiteSpace($owner)) { Fail '无法读取 GitHub 用户名（gh api user 失败）' }
} else {
    $owner = '<your-github-login>'
}
Write-Host "   账号：$owner"

$fullRepo = "$owner/$RepoName"
$repoUrl = "https://github.com/$fullRepo"

# ── 2. Git：初始化、提交、标签 ───────────────────────────────────────────────

Write-Step '准备 Git 仓库'

Push-Location $PluginDir
try {
    if (-not (Test-Path -LiteralPath (Join-Path $PluginDir '.git'))) {
        Invoke-Native 'git init' 'git' @('init', '-b', 'main') | Out-Null
    } else {
        Write-Host '   已存在 .git，跳过初始化'
    }

    if (-not $DryRun) {
        $gitName = (& git config user.name)
        if ([string]::IsNullOrWhiteSpace($gitName)) {
            & git config user.name $owner | Out-Null
            & git config user.email "$owner@users.noreply.github.com" | Out-Null
            Write-Host "   已设置仓库级提交身份：$owner"
        }
    }

    $dirty = ''
    if (-not $DryRun) { $dirty = ((& git status --porcelain) -join "`n") }
    if ($DryRun -or $dirty -ne '') {
        Invoke-Native 'git add' 'git' @('add', '-A') | Out-Null
        Invoke-Native 'git commit' 'git' @('commit', '-m', "release: $packageName $version") | Out-Null
    } else {
        Write-Host '   工作区干净，无需提交'
    }

    $repoExists = (-not $DryRun) -and (Test-Native 'gh' @('repo', 'view', $fullRepo))
    if (-not $repoExists) {
        $description = [string]$manifest.description
        if ([string]::IsNullOrWhiteSpace($description)) { $description = $packageName }
        Invoke-Native 'gh repo create（公开仓库并推送）' 'gh' @(
            'repo', 'create', $fullRepo, '--public', '--source', '.', '--remote', 'origin',
            '--push', '--description', $description
        ) | Out-Null
    } else {
        Write-Host "   仓库已存在：$repoUrl"
        if (-not (Test-Native 'git' @('remote', 'get-url', 'origin'))) {
            Invoke-Native '添加 remote origin' 'git' @('remote', 'add', 'origin', "$repoUrl.git") | Out-Null
        }
        Invoke-Native '推送 main' 'git' @('push', '-u', 'origin', 'main') | Out-Null
    }

    $tagExists = (-not $DryRun) -and (Test-Native 'git' @('rev-parse', '--verify', '--quiet', "refs/tags/$tag"))
    if (-not $tagExists) {
        Invoke-Native "创建标签 $tag" 'git' @('tag', $tag) | Out-Null
        Invoke-Native "推送标签 $tag" 'git' @('push', 'origin', $tag) | Out-Null
    } else {
        Write-Host "   标签 $tag 已存在"
    }

    # ── 3. tarball 与 Release ────────────────────────────────────────────────

    Write-Step '打包并发布 Release'

    $tarball = $null
    $runtimeRoot = Join-Path $env:USERPROFILE '.dsh\dsh-runtimes\dsh-primary-runtime\dependencies'
    $nodeExe = Join-Path $runtimeRoot 'node\bin\node.exe'
    $pnpmMjs = Join-Path $runtimeRoot 'pnpm\bin\pnpm.mjs'

    if (-not $DryRun) {
        $packed = $false
        if ((Test-Path -LiteralPath $nodeExe) -and (Test-Path -LiteralPath $pnpmMjs)) {
            Write-Host '   用 DSH 运行时里的 pnpm 打包'
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'SilentlyContinue'
            & $nodeExe $pnpmMjs pack *> $null
            $packCode = $LASTEXITCODE
            $ErrorActionPreference = $previous
            $packed = ($packCode -eq 0)
            if (-not $packed) { Write-Warn 'pnpm pack 失败，尝试系统 npm' }
        }
        if (-not $packed) {
            $npm = Get-Command npm -ErrorAction SilentlyContinue
            if ($npm) {
                Write-Host '   用系统 npm 打包'
                $previous = $ErrorActionPreference
                $ErrorActionPreference = 'SilentlyContinue'
                & npm pack *> $null
                $packCode = $LASTEXITCODE
                $ErrorActionPreference = $previous
                $packed = ($packCode -eq 0)
            }
        }
        if (-not $packed) { Write-Warn '找不到可用的 pnpm/npm，跳过 tarball（Release 只有源码）' }

        $tarball = Get-ChildItem -LiteralPath $PluginDir -Filter '*.tgz' -File |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    }

    $assetName = ''
    if ($tarball) { $assetName = $tarball.Name }

if (-not [string]::IsNullOrWhiteSpace($ReleaseNotesFile)) {
    if (-not (Test-Path -LiteralPath $ReleaseNotesFile)) { throw "ReleaseNotesFile not found: $ReleaseNotesFile" }
    $ReleaseNotes = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $ReleaseNotesFile).Path, [System.Text.Encoding]::UTF8)
}
$notesFile = Join-Path $env:TEMP ("dsh-release-notes-" + [guid]::NewGuid().ToString('N') + ".md")
[System.IO.File]::WriteAllText($notesFile, $ReleaseNotes, (New-Object System.Text.UTF8Encoding($false)))
    if ([string]::IsNullOrWhiteSpace($ReleaseNotes)) {
        $ReleaseNotes = "首个版本。`n`n安装：``dsh plugin --profile desktop add $repoUrl``"
    }

    [System.IO.File]::WriteAllText($notesFile, $ReleaseNotes, (New-Object System.Text.UTF8Encoding($false)))
    $releaseExists = (-not $DryRun) -and (Test-Native 'gh' @('release', 'view', $tag, '--repo', $fullRepo))
    if (-not $releaseExists) {
        $releaseArgs = @('release', 'create', $tag, '--repo', $fullRepo, '--title', "$tag", '--notes-file', $notesFile)
        if ($tarball) { $releaseArgs += $tarball.FullName }
        Invoke-Native "创建 Release $tag" 'gh' $releaseArgs | Out-Null
    } elseif ($tarball) {
        Invoke-Native '上传 Release 附件' 'gh' @('release', 'upload', $tag, $tarball.FullName, '--repo', $fullRepo, '--clobber') | Out-Null
    } else {
        Write-Host "   Release $tag 已存在"
    }

    $tarballUrl = ''
    if ($assetName -ne '') { $tarballUrl = "$repoUrl/releases/download/$tag/$assetName" }

    # ── 4. 市场条目 PR ──────────────────────────────────────────────────────

    if (-not $SkipMarket) {
        Write-Step '提交插件市场条目'

        if ([string]::IsNullOrWhiteSpace($DescriptionEn)) {
            Write-Warn '缺少 -DescriptionEn（市场要求一句话英文描述，句号结尾、不带营销词），尝试用 package.json 的 description'
            $DescriptionEn = [string]$manifest.description
            if ([string]::IsNullOrWhiteSpace($DescriptionEn)) { Fail '缺少 -DescriptionEn' }
        }
        if ([string]::IsNullOrWhiteSpace($DescriptionZh)) { $DescriptionZh = $DescriptionEn }
        if ($DescriptionEn -match ':\s') { Fail '英文描述里出现了「冒号+空格」，YAML 会解析错；请改写' }

        $marketRepo = 'awesome-dsh-plugin/awesome-dsh-plugin'
        $fileName = "$owner`__$RepoName.yml"
        $entryPath = "data/plugins/$fileName"
        $branch = "add-$RepoName"
        $forkRepo = "$owner/awesome-dsh-plugin"

        if (-not $DryRun) {
            if (-not (Test-Native 'gh' @('repo', 'view', $forkRepo))) {
                Invoke-Native 'fork 市场仓库' 'gh' @('repo', 'fork', $marketRepo, '--clone=false') | Out-Null
            } else {
                Write-Host '   已有市场仓库 fork'
            }
        }

        $baseSha = ''
        if (-not $DryRun) {
            $baseSha = ((& gh api "repos/$forkRepo/git/ref/heads/main" --jq .object.sha) | Select-Object -First 1)
            if ([string]::IsNullOrWhiteSpace($baseSha)) { Fail '读取 fork 的 main 失败' }
        }

        $yamlLines = @(
            "url: $repoUrl"
            "name: $fullRepo"
            "category: $Category"
        )
        if ($tarballUrl -ne '') { $yamlLines += "tarball: $tarballUrl" }
        $yamlLines += 'description:'
        $yamlLines += ('  en: ' + (Quote-Yaml $DescriptionEn))
        $yamlLines += ('  zh: ' + (Quote-Yaml $DescriptionZh))
        $yaml = ($yamlLines -join "`n") + "`n"

        Write-Host '   市场条目：'
        $yaml -split "`n" | ForEach-Object { Write-Host ('     ' + $_) -ForegroundColor DarkGray }

        if ($DryRun) {
            Write-Host '   [dry-run] 跳过 gh api / gh pr create' -ForegroundColor DarkGray
        } else {
            # 分支不存在则创建；已存在则继续（PUT 会覆盖该分支上的文件）
            $branchExists = Test-Native 'gh' @('api', "repos/$forkRepo/git/ref/heads/$branch")
            if (-not $branchExists) {
                Invoke-Native "创建分支 $branch" 'gh' @(
                    'api', "repos/$forkRepo/git/refs",
                    '-f', "ref=refs/heads/$branch",
                    '-f', "sha=$baseSha"
                ) | Out-Null
            } else {
                Write-Host "   分支 $branch 已存在，直接复用"
            }

            $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($yaml))
            Invoke-Native '写入市场条目文件' 'gh' @(
                'api', "repos/$forkRepo/contents/$entryPath", '--method', 'PUT',
                '-f', "message=Add $fullRepo entry",
                '-f', "content=$encoded",
                '-f', "branch=$branch"
            ) | Out-Null

            $prBody = @(
                "Adds **$packageName** — $DescriptionEn"
                ''
                "Install: ``dsh plugin --profile desktop add $repoUrl``"
                ''
                "Repository: $repoUrl"
            ) -join "`n"

            $prExists = $false
            $prList = ((& gh pr list --repo $marketRepo --head "$owner`:$branch" --json number --jq '.[].number' 2>$null) -join ',')
            if (-not [string]::IsNullOrWhiteSpace($prList)) { $prExists = $true }

            if ($prExists) {
                Write-Host '   该分支已有市场 PR，未重复创建'
            } else {
                Invoke-Native '创建市场 PR' 'gh' @(
                    'pr', 'create', '--repo', $marketRepo,
                    '--head', "$owner`:$branch",
                    '--title', "Add $fullRepo ($Category)",
                    '--body', $prBody
                ) | Out-Null
            }
        }

        Write-Host ''
        Write-Host "   市场 PR 已提交（仓库需满 1 天后 CI 才会全绿）" -ForegroundColor Green
        Write-Host "   查看：https://github.com/$marketRepo/pulls?q=is%3Apr+head%3A$owner"
    }
} finally {
    Pop-Location
}

# ── 5. 汇总 ──────────────────────────────────────────────────────────────────

Write-Step '完成'
Write-Host "   仓库：   $repoUrl"
Write-Host "   Release：$repoUrl/releases/tag/$tag"
if ($tarballUrl -ne '') { Write-Host "   安装包： $tarballUrl" }
Write-Host ''
Write-Host '   安装命令：'
Write-Host "     dsh plugin --profile desktop add $repoUrl" -ForegroundColor Green
Write-Host ''
