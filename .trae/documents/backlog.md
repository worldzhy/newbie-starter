# Backlog

Unfinished engineering tasks. Completed items are deleted (git history is the archive).

来源标记：`[安全评审 round3 2026-10-31]` 指 devbie 仓 `.trae/documents/expert-review-2026-10-31-round3.md`（已入库）。本仓条目由 2026-11-02 二次取证拆 ID 入账，剔除误报后 open。

## 治理残余

（已全部关闭：G4-1~G4-4 运维脚本安全推 `981e14f`，G4-5 Dockerfile 推 `80b3e66`，G4-6 smoke test + Node 原生 runner 推 `beca0bb`，ci.yml timeout-minutes 推 `d71749e`。）

## 发布构建（devbie ADR-109）

- [ ] **模板 release.yml 承接 D1/D3（2026-12-29）**：模板 release 流水线目前没有上一份 `source.json` / host observe 基线（release job 不触达 S3/SSM），无法判定"未变提交复用摘要"与"同提交摘要漂移告警"。待模板发布链具备上一份基线后，以 PR patch 补：构建前读上一份 sidecar、按仓库 commit 跳过构建并复用摘要、`force_rebuild` 输入、同提交漂移 `::warning::`、`repository` 身份行显示摘要差（与 nightwatch-backend 实现同构）。模板 Dockerfile 与构建时间戳（`SOURCE_DATE_EPOCH` / `rewrite-timestamp`）已按 D2 钉死。
