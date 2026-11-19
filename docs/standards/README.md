# 标准副本（脚本生成，别手改）

本目录里的标准副本由 `~/harmony/standards/tools/sync-standards.sh` 从正本推过来，
**与正本逐字节一致**——改这里，下次 `--check` 会报漂移，`sync` 会覆盖回去。

| 标准 | 文档版本 | wire | 内容指纹 | 正本 |
|---|---|---|---|---|
| STD-000 · 应用身份与命名 | 1.1 | 不适用 | `086e728f` | `~/harmony/standards/STD-000-app-identity.md` |
| STD-001 · 备份文件格式（跨应用） | 1.2 | 1 | `10bfd190` | `~/harmony/standards/STD-001-backup-format.md` |
| STD-002 · 胶囊自升级（更新源协议） | 1.0 | 1 | `e28a7e29` | `~/harmony/standards/STD-002-capsule-update.md` |

刷新：`bash ~/harmony/standards/tools/sync-standards.sh`　
体检：`bash ~/harmony/standards/tools/standards-status.sh`

**本应用的贯标声明在 `docs/standards/implementation.md`**（多份标准时叫
`implementation-<STD编号>.md`）——那份是手写的、跟代码一起提交；本目录其余文件都是生成物。
