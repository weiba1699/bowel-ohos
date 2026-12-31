# Bowel for HarmonyOS

Bowel 的鸿蒙（OpenHarmony / HarmonyOS）移植工程：保留 Bowel 的 Flutter UI 与 Go 内核，平台层替换为 ArkTS、NAPI、VPN Extension 与鸿蒙后台保活/桌面卡片。

上游：Bowel 源码快照（`bowel-ohos/upstream/`），内置 mihomo 内核 `v1.19.36`（`bowel-ohos/core/go.mod`，`sing-tun v0.4.30`），参考 [21stware/bowel](https://github.com/21stware/bowel) 与 [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo)。

## 下载与版本

- 最新未签名安装包和更新说明见 [Releases](https://github.com/weiba1699/bowel-ohos/releases)。
- 版本号以安装包内 `ohos/AppScope/app.json5` 的 `versionName` / `versionCode` 为准；当前 `versionName=1.0.0`、`versionCode=1000000`，`fix` 编号仅用于区分同一版本号下的构建。
- 历史更新记录见 [CHANGELOG.md](CHANGELOG.md)。

## 目录

- `bowel-ohos/`：A 线鸿蒙工程
  - `lib/`：Dart/Flutter UI、状态与平台桥接
  - `core/`：Go c-shared 入口与 bridge（产物 `libbowel.so`，依赖 mihomo v1.19.36）
  - `upstream/`：Bowel 源码快照
  - `ohos/`：ArkTS 宿主、NAPI、VPN Extension、卡片与 HAP 工程
  - `scripts/`：内核/HAP 构建脚本与 ArkTS/隐私检查脚本
  - `test/`：Flutter 测试
  - `docs/`：保活等设计说明
- `bowel-datahealth/`：共享健康检查模块（Go）

## 当前功能

- 内置 mihomo `v1.19.36` / `sing-tun v0.4.30` 内核
- 订阅与配置管理，订阅 UA 可在“设置 → 通用 → 订阅 UA”中自定义
- 订阅测速覆盖长、短节点列表，启用且有节点的订阅统一使用分组列表与“搜索节点 / 测速”栏
- 应用分流列表显示应用名称，支持自定义显示名（不触发 VPN 重连）
- 导入配置 / 机场路由组支持分组测速，结果回填组成员延迟
- 鸿蒙 VPN Extension、桌面卡片接管、长时任务保活与诊断日志

## 构建

要求：Windows、DevEco Studio 与 HarmonyOS SDK、Flutter OHOS SDK、Go 1.27（支持 `GOOS=linux GOARCH=arm64` 交叉编译）、Python 3、Node.js。

```powershell
cd bowel-ohos

# 1. 编译 Go 内核 -> ohos/entry/libs/arm64-v8a/libbowel.so
python scripts/build_core.py

# 2. 编译未签名 HAP（脚本内工具路径请按本机环境调整）
python scripts\build_hap.py
```

构建脚本中的本机路径（DevEco Studio、Flutter OHOS SDK、Go、NDK）需按实际环境调整。未签名 HAP 需自行配置签名后才能安装到真机。

测试：

```powershell
cd bowel-ohos
flutter analyze --no-pub lib test
flutter test --no-pub

cd core/bridge
go test -count=1 ./...
```

## 许可

本项目包含上游 Bowel 源码快照，沿用上游 **PolyForm Noncommercial License 1.0.0**（仅限非商业用途；这是源码公开许可，不是 OSI 认可的开源许可）。详见根目录 `LICENSE`，并保留上游版权声明：

> Required Notice: Copyright (c) 2026 Oboo Cheng

## 状态说明

当前仓库为源码工程，未签名安装包与真机表现需自行签名、安装和验证。不同鸿蒙版本的 VPN 权限、后台保活与卡片行为可能存在差异。
