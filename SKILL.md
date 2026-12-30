---
name: publish-dsh-plugin
description: 发布 DSH 插件到 GitHub 和插件市场：建仓库、设置 topics、推送代码、打标签、发 Release、提交市场 PR。用户说“发布插件 / 上传到 GitHub / 上架市场”时使用。
whenToUse: 用户要求把某个 DSH 插件发布到 GitHub、创建 Release、或提交到 awesome-dsh-plugin 市场；或要求“一键发布/上架”某个插件时。
---

# 发布 DSH 插件（publish-dsh-plugin）

把插件目录变成：GitHub 公开仓库（带 topics）+ `vX.Y.Z` Release（带 tarball）+ 一条插件市场 PR。

脚本在本技能目录的 `scripts/` 下，有两条路线：

| 路线 | 脚本 | 用什么 | 在哪跑 |
|---|---|---|---|
| A（git） | `publish.ps1` | `git push` + `gh` | **用户自己的终端**（沙箱里推不上去） |
| B（API） | `publish-api.ps1` | 只用 `gh api`，完全不碰 git | DSH 沙箱内或用户终端都行 |

**优先用路线 B**：同样的结果，不需要用户开终端，也不需要本地 `.git`。

## 铁律

1. **路线 A 的推送必须由用户在普通终端执行。** 沙箱里 `git` 需要 `sh.exe` 完成凭据流程，而沙箱禁止命名管道，`git push` 必然失败（`couldn't create signal pipe` / `could not read Username`）。路线 B 不经过 git，不受这条限制。
2. **不要读、不要写 `.gitconfig` 或任何凭据文件。** `gh` 自己管理登录状态。
3. **已上架插件发新版用路线 B 的 `-AllowUpdate`。** 它会更新已存在的开放市场 PR；不要整条重跑路线 A，那会重复创建市场条目。
4. 发布前必须确认 `package.json` 声明了 **`dsh.bundle.patch`**（只有 `dsh.client` 装不上，市场也拒收）。

## 通用准备

### 1. 检查插件目录

- `package.json` 存在，`name`、`version` 有效；
- `dsh.bundle.patch` 存在且指向的 `cordis.patch.yml` 真存在；
- 目录里有 `README.md`（市场详情会用）与 `LICENSE`（建议）。

### 2. 与用户确认

- **category**（市场分类，取值之一）：
  `agi ui usage theme model identity session memory tools wsl browser vision voice docs skill workflow git notify dev security remote market fun`
- **DescriptionEn**：一句话英文，**句号结尾**、只说功能、不带营销词、**不能含「冒号+空格」**（YAML 会解析错）；
- **DescriptionZh**：中文一句话（可省略，缺省用英文）；
- **Topics**：目标 **15–20 个**（GitHub 上限 20），不要只写 5 个默认词。至少覆盖下面几类，挑真正能让人搜到同类需求的词：
  1. 生态：`dsh`、`dsh-plugin`、`deepseek-harness`、`deepseek`、`deepseek-plugin`
  2. 功能：插件实际做的事，如 `snapshot`、`rollback`、`undo`、`restore`、`delete`、`cleanup`、`backup`、`trash`
  3. 对象：`conversation`、`session`、`workspace`、`attachment`、`history`
  4. 场景/收益：`data-recovery`、`privacy`、`productivity`、`automation`
  5. 平台：`windows`、`desktop`
  发布前数一下：**少于 12 个就补**；发布后用 `gh repo view <owner>/<repo> --json repositoryTopics` 核对实际写入数量。不要堆无关热词。

## 路线 B：API 发布（推荐）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<技能目录>\scripts\publish-api.ps1" `
  -PluginDir "<插件目录>" `
  -Category vision `
  -DescriptionEn "One sentence ending with a period." `
  -DescriptionZh "一句话中文" `
  -Topics dsh,dsh-plugin,deepseek-harness,deepseek,deepseek-plugin,snapshot,rollback,undo,restore,delete,cleanup,backup,conversation,session,workspace,data-recovery,windows,desktop
```

参数：

| 参数 | 含义 |
|---|---|
| `-RepoName` | 仓库名；默认取 package.json 的 name |
| `-Topics` | 逗号分隔；目标 **15–20 个**，覆盖生态/功能/对象/场景/平台；少于 12 个脚本会警告 |
| `-Tarball` | 用已有 tarball，跳过打包 |
| `-ReleaseNotesFile` | Release 说明；缺省自动生成 |
| `-SkipMarket` | 只发 GitHub，不提市场 PR |
| `-AllowUpdate` | 仓库已存在时追加提交（**版本更新必须加**） |
| `-DryRun` | 只打印步骤，不联网不写入 |

脚本自动完成：

1. 建公开仓库（已存在则要求 `-AllowUpdate`）；
2. 设置 GitHub topics；
3. 空仓库先落一个初始提交，再用 Git Data API（blobs → tree → commit → 更新 `main`）一次性提交全部文件；
4. pnpm/npm 打包并创建 Release、上传 tarball；
5. fork 市场仓库，找**已有的开放 PR**（按分支名或标题匹配本插件）——找到就更新它的分支，找不到就删旧分支、从 upstream `main` 建新分支、写条目、开 PR。

### 路线 B 的验证

```powershell
gh repo view <owner>/<repo> --json name,isEmpty,url,repositoryTopics
gh release view v<version> --repo <owner>/<repo> --json tagName,assets
gh pr view <number> --repo awesome-dsh-plugin/awesome-dsh-plugin --json state,files,statusCheckRollup
```

`repositoryTopics` 少于 12 个就补；GitHub 最多保留 20 个。

用 `gh release download` 把 tarball 拉回来比对 SHA-256，比 HTTP HEAD 可靠（沙箱里直连 GitHub 可能被 TLS 拦）。

## 路线 A：git 发布（用户终端）

### 1. 复制脚本

```powershell
Copy-Item "<技能目录>\scripts\publish.ps1" "<插件目录>\publish.ps1"
Copy-Item "<技能目录>\scripts\publish.cmd" "<插件目录>\publish.cmd"
```

### 2. 让用户在自己的终端运行

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<插件目录>\publish.ps1" -Category <category> -DescriptionEn "<英文>" -DescriptionZh "<中文>"
```

可选：`-DryRun`、`-SkipMarket`、`-RepoName`、`-ReleaseNotesFile`。需要 `gh auth login` 完成过。

路线 A 脚本目前不写 topics；跑完后用 `gh repo edit <owner>/<repo> --add-topic <topic>` 补到 15–20 个，或直接用路线 B。

### 3. 只读核对

```powershell
gh repo view <owner>/<repo> --json name,isEmpty,url,repositoryTopics
gh release list --repo <owner>/<repo>
gh release view v<version> --repo <owner>/<repo> --json assets
```

## 发布之后

- 市场 PR 的「仓库满 1 天」是自动门槛：先红，第二天左右自动变绿，**不要重提 PR**；
- 合并后 README/网站自动重建，市场通常一天内收录；
- 发新版：用路线 B `-AllowUpdate`（自动更新已有开放 PR），或只改条目里的 `tarball`。

### DSH 0.4.0-rc.2 兼容性（2026-12-31）

- 技能在 DSH Desktop 0.4.0-rc.2 可被发现/加载；脚本只依赖 `gh` 与打包工具，不调用 DSH 插件 API，因此不涉及工作区、会话或引擎接口迁移。
- rc.2 的官方变更（新建文本文件默认权限、部分回合的分叉按钮显示）不影响仓库、Release 或市场 PR 流程。
- 上一轮 rc.1 的四个市场更新 PR 已合并；再次运行 `-AllowUpdate` 时因为不再有开放 PR，脚本会从最新 upstream `main` 重建分支并新建一条 PR。创建后仍须用 `gh pr edit` 把自动生成的 “Add …” 标题/正文改为准确的版本更新说明。
- 已合并条目的当前英文/中文描述必须从 upstream 实时读取并保留（只更新版本措辞和 tarball）；若英文里有 `Note: `，改成等价的 `Note that …` 保留披露，不要删掉安全提示。

### DSH 0.4.0-rc.1 验证记录（2026-12-28）

- 技能在 DSH Desktop 0.4.0-rc.1 可被发现/加载；脚本只依赖 `gh` 与打包工具，不调用 DSH 插件 API，因此不涉及工作区、会话或引擎接口迁移。
- 发布前仍须确认 `dsh.bundle.patch` 存在。已在 DSH 0.4.0-rc.1 上验证 GitHub 仓库/Release 路线，以及已上架条目的更新 PR 路线：保留上游现有安全披露，只更新版本相关措辞与 tarball；脚本自动生成的“Add …” PR 标题/正文在创建后改为准确的版本更新说明。
- 市场条目若含 `Note: `，脚本的 YAML 防护会拒绝该英文描述；改成等价的 `Note that …` 保留披露含义后再提交，不要删除披露。

### 在 DSH 0.3.0-rc.4 上实测（2026-12-19）

- 发布脚本只依赖 `gh` 和打包工具，不调用 DSH 的插件 API；在 0.3.0-rc.4 上给 4 个已上架插件发新版成功。
- 在 Windows PowerShell 5.1 里不要直接 `& <技能目录>\scripts\publish-api.ps1`（可能被执行策略拒绝），用技能上文的 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File ...` 方式。
- 旧 PR **已合并**后再加 `-AllowUpdate`：脚本找不到开放 PR，会从最新 upstream `main` 重建自己的旧分支并开一个新 PR；功能和改动正确，但它自动写的标题/正文是「Add…」，可在创建后用 `gh pr edit <number> --title "Update <owner>/<repo> to v<version> (<category>)" --body ...` 改成更新说明。
- 市场条目可能已被维护者改过（例如加入 HTTP 路由风险披露）。更新时把**当前上游条目的完整 DescriptionEn / DescriptionZh** 原样传给脚本，只让 tarball 变；别用本地旧描述或自行删披露。发布前 `gh pr diff` 核对只改了自己那一条。
- 上一轮合并后，市场检查可能先显示 `QUEUED`；它不影响仓库与 Release 已经发布，等检查完成并看 PR 状态，不要因排队重复提交。

## 失败处理

| 现象 | 处理 |
|---|---|
| `缺少 GitHub CLI（gh）` | 用户执行 `winget install --id GitHub.cli -e --source winget`，重开终端 |
| `gh 未登录` | 用户执行 `gh auth login` |
| 路线 A：push 要求登录 / `could not read Username` | 用普通 PowerShell 终端（不要经 DSH 沙箱）；必要时 `gh auth setup-git` |
| 路线 A：push 被拒（non-fast-forward） | 让用户 `git pull --rebase origin main` 后重跑 |
| `Git Repository is empty`（409） | 脚本会自动先创建初始提交；若仍报错，说明 seed 失败，检查 token 的 repo 权限 |
| 创建 PR 报 `A pull request already exists` | 脚本会先查开放 PR 并复用；若仍有，检查分支名是否被别的 PR 占用 |
| Release 已存在 | 脚本会 `gh release upload --clobber` 覆盖附件 |
| `-AllowUpdate` 缺省却仓库已存在 | 首次发布检查 `-RepoName`；版本更新加 `-AllowUpdate` |
| 找不到 pnpm/npm | 用 `-Tarball` 指定已有文件，或装 Node 后重跑 |

## 安全边界

- 只用 `gh` 已保存的凭据；不打印、不上传 token；
- `-DryRun` 不联网、不写任何东西，可先让用户看一遍；
- 路线 B 不改写远端历史以外的东西：只追加提交、更新自己的分支、创建 Release 与 PR，不删除仓库、不强推别人的分支。
