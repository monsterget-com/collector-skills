# AGENTS.md

This repo holds **collectors only**. Business analysis skills live in their own repos
(e.g. `biz-creator-marketing`) and call these collectors at runtime by path.

## For an agent that needs data

1. Find the collector:
   ```bash
   bash scripts/resolve-runtime.sh tiktok-collector
   ```
   It prints the absolute path of `run-scrape.sh`, or exits 1 with the install command.

2. Ask what parameters a scrape takes before guessing:
   ```bash
   bash <run-scrape.sh> --params /tiktok-search-video
   ```

3. Run one scrape and get a CSV path back:
   ```bash
   bash <run-scrape.sh> /tiktok-search-video query "keyword" 50
   ```
   Stdout is JSON: `{"status":"ready","taskId":"…","file":"…csv","rowCount":50,…}`

## Do not

- Do not copy a collector into another repo. One copy exists, here.
- Do not run detection scripts or scan the disk to "verify" the extension.
  The user's manual confirmation is the only check.
- Do not silently install anything. If a collector is missing, say which one and
  what command installs it.

## Install contract

```bash
mkdir -p ~/.monsterget/skills/<skill> && cp -r skills/<skill>/. ~/.monsterget/skills/<skill>/
```

Or `bash scripts/install-local.sh` for all five.

Skills must stay installable one at a time, so shared files (`lib.sh`, `poll-task.sh`,
`choose-browser.sh`, `focus-browser.ps1`) exist as runtime copies inside each skill,
generated from `vendor/`. Edit `vendor/`, run `scripts/sync-vendor.sh --write`, and CI
will fail if a copy drifts.

## What lives where

| Path | Purpose |
|---|---|
| `skills/<name>/SKILL.md` | the collector's own trigger + workflow |
| `skills/<name>/scripts/run-scrape.sh` | the entry point business skills call |
| `skills/<name>/VERSION.json` | `version`, `scrapers_api` (catalog fingerprint), `extension_recommended` |
| `vendor/` | single source for files copied into several skills |
| `scripts/resolve-runtime.sh` | how business skills locate a collector |

## License

MIT.
