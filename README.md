# Collector Skills

通过你**自己已登录的浏览器**抓取公开数据的 AI agent 采集器。无需 API key、无服务端爬虫、无代理。

本仓库是采集器的**唯一维护点**：业务 skill、分析 skill、能力模块都从这里按路径调用，
不复制、不 vendor。业务 skill 在各自的仓库里，见文末。

## 包含什么

| 采集器 | 平台 | 需要登录 |
|---|---|---|
| `tiktok-collector` | TikTok | 是 |
| `x-collector` | X / Twitter | 是 |
| `linkedin-collector` | LinkedIn（个人主页、相似推荐、职位搜索、人才搜索） | 是 |
| `upwork-collector` | Upwork 职位搜索 | 是 |
| `app-reviews-collector` | App Store + Google Play 评论（多国家 / 多语言） | 否 |

共 22 个抓取类型，由平台 Agent API 动态下发（`scrapers_api`，catalog 版本是内容指纹）。
需要 **MonsterGet 浏览器扩展 1.8.0+**（App 商店评论需 1.12.0+）。

## 安装

```bash
bash scripts/install-local.sh          # 装到 ~/.monsterget/skills/<name>/
```

或用任何 skills CLI：

```bash
npx skills add monsterget-com/collector-skills --skill tiktok-collector
```

装好后第一次使用需要一个手动步骤：在浏览器里装扩展，并登录
[monsterget.com](https://monsterget.com) 和目标站点。**没有脚本能代替这一步** ——
扩展和登录态是人的动作，不是代码。

## 怎么被调用

业务 skill 不复制采集器，运行时按路径找：

```bash
RUN_SCRAPE="$(bash scripts/resolve-runtime.sh tiktok-collector)"
bash "$RUN_SCRAPE" /tiktok-search-video query "mike tyson" 20
```

`resolve-runtime.sh` 会依次查 `$MONSTERGET_HOME/skills`、`.agents/skills`、
`~/.claude/skills`、`~/.codex/skills` 等 13 个位置。找不到时报一行可执行的安装命令。

## 仓库结构

```text
collector-skills/
├── README.md
├── AGENTS.md                  ← 安装契约、给 agent 的指针
├── LICENSE
├── vendor/
│   ├── MANIFEST.json          ← 跨 skill 复制的文件，唯一源
│   └── collectors/            ← lib.sh / poll-task.sh / choose-browser.sh / focus-browser.ps1
├── scripts/
│   ├── sync-vendor.sh         ← 把 vendor/ 复制到各 skill
│   ├── test-vendor.sh         ← CI 检查副本一致
│   └── resolve-runtime.sh     ← 业务 skill 用它找采集器
└── skills/
    ├── tiktok-collector/
    │   ├── SKILL.md
    │   ├── VERSION.json       ← version / scrapers_api / extension_recommended
    │   ├── INSTALL.md
    │   ├── ONBOARDING.md
    │   ├── scripts/{run-scrape.sh, lib.sh, poll-task.sh, check-login.sh, update-skill.sh, ...}
    │   └── case-studies/
    ├── x-collector/
    ├── linkedin-collector/
    ├── upwork-collector/
    └── app-reviews-collector/
```

**每个 skill 必须能单独安装。** 所以 `lib.sh` 这类共享文件在 `vendor/` 里只有一份源，
但每个 skill 目录里各有一份运行时副本；`scripts/sync-vendor.sh --check` 在 CI 里保证它们一致。

## 与业务仓的关系

```text
biz-*  ──bash（路径解析）──▶  collector-skills/skills/<collector>
mod-*  ──bash──▶  collector-skills/skills/<collector>   （模块自己取数时）
```

| 仓 | 内容 |
|---|---|
| **collector-skills**（本仓） | 采集器 + 协议 |
| `biz-creator-marketing` | 达人投放域的业务 skill |
| `mod-*` | 被多个业务域共用的能力模块（如视频画面分析） |

业务 skill 与本仓的关系是**进程调用**，不是 skill 依赖：它们不需要读本仓的 `SKILL.md`，
只需要能按路径找到 `run-scrape.sh`。这也是采集器可以独立仓、零副本的原因。

## 版本

- `VERSION.json` 的 `scrapers_api` 是平台抓取契约的内容指纹，变了说明参数或返回列变了
- `extension_recommended` 是推荐的扩展版本
- 采集器自身的 `--update` 走 `scripts/update-skill.sh`，从本仓的 raws 拉 `VERSION.json` 比对

## License

MIT。Copyright (c) 2026 MonsterGet (monsterget.com)
