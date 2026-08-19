# QQ / 微信可见媒体备份清理工具

`TencentMediaBackupClean.ps1` 用于扫描、备份或迁移 Windows 上 QQNT、老 QQ、微信 4.x 和微信 3.x 的可见媒体文件。

当前阶段只处理带有常见图片、视频、音频扩展名的文件，例如 `.jpg`、`.png`、`.gif`、`.mp4`、`.mp3` 和 `.amr`。不会处理微信 `.dat` 图片、无扩展名资源或聊天数据库。

## 安全设计

- 默认模式是只读 `Scan`。
- 只扫描明确的媒体目录白名单。
- QQ `nt_db`、微信 `db_storage` 和聊天数据库目录始终排除。
- `Move` 分两阶段执行：先复制并逐文件校验全部文件，再删除未发生变化的源文件。
- 任何文件复制或校验失败时，本轮不会删除任何源文件。
- 默认使用 SHA-256 比较源文件与备份副本。
- QQ 或微信正在运行时，备份/迁移默认中止。
- 每个批次保存 `plan.csv`、`results.csv`、`operations.jsonl` 和哈希值，便于审计与恢复。

## 要求

- Windows
- PowerShell 7 或更高版本

## 使用

在 PowerShell 中进入项目目录：

```powershell
Set-Location 'D:\qq+wx-clean'
```

只读扫描：

```powershell
.\TencentMediaBackupClean.ps1 -Mode Scan
```

预演迁移，不写入也不删除：

```powershell
.\TencentMediaBackupClean.ps1 -Mode Move -WhatIf
```

备份并保留源文件：

```powershell
.\TencentMediaBackupClean.ps1 -Mode Backup -Destination 'M:\data bak\qq file receive\1？.qq 微信 资料备份'
```

备份、SHA-256 校验全部文件，然后清理源文件：

```powershell
.\TencentMediaBackupClean.ps1 -Mode Move -Destination 'M:\data bak\qq file receive\1？.qq 微信 资料备份'
```

批次输出位于：

```text
<Destination>\VisibleMedia\Runs\<时间戳_随机标识>\
```

## 自动识别规则

工具会读取本机配置，而不是只假定数据位于默认“文档”目录：

- QQ：`C:\Users\Public\Documents\Tencent\QQ\UserDataInfo.ini`
- 微信 4.x：`%APPDATA%\Tencent\xwechat\config\*.ini`，对应 `xwechat_files`
- 微信 3.x：`%APPDATA%\Tencent\WeChat\All Users\config\*.ini`，对应 `WeChat Files`
- 同时检查用户“文档”目录下的默认位置。

也可以通过 `-QQRoots`、`-WeChat4Roots`、`-WeChat3Roots` 显式指定路径，并配合 `-NoAutoDetect` 只使用指定位置。

## 本阶段明确不处理

- QQNT `nt_db`
- 微信 4.x `db_storage`
- 微信 3.x `Msg` 数据库
- 微信 `.dat` 图片和无扩展名资源
- 小程序、程序 UI 和网页资源目录

数据库快照、解密和导出应作为独立阶段处理，避免与媒体清理混在同一次操作中。
