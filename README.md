# OpenClash 订阅聚合 Skill

一个用于 ImmortalWrt / OpenWrt 的 Codex Skill。把已有的多个 OpenClash 订阅合成一个配置，保留各来源的节点和独立更新能力。可以只做可行性评估，也可以通过 SSH 完成生成、隔离测试、安装、切换和回退。

**在线转换器生成分流模板，真实订阅链接留在路由器端。** 转换请求只包含公开模板、转换参数和按数量生成的 `.invalid` 占位链接。路由器用自己的 UCI 订阅生成 `[YAML]` 覆盖模块，Mihomo 直接向各订阅商拉取节点。

```text
Sub1, Sub2, … 的占位链接  →  在线转换  →  策略组和分流规则
                                              ↓
设备已有订阅  →  本地 proxy-providers  →  新聚合配置
```

## 安装和使用

仓库根目录就是技能目录。将仓库克隆到 Codex 的 skills 目录下，目录名使用 `openclash-subscription-aggregator`。例如，克隆到 `~/.codex/skills/openclash-subscription-aggregator`，或将已克隆的本目录放入 `$CODEX_HOME/skills/`。重新打开会话后可显式调用：

```text
$openclash-subscription-aggregator 先评估三个 OpenClash 订阅能否合并，不连接设备。
```

```text
$openclash-subscription-aggregator 通过 SSH 别名 my-router 只读盘点现有订阅，不改配置。
```

```text
$openclash-subscription-aggregator 把 Alpha、Bravo、Charlie 聚合为 All-in-One。
使用在线转换，保留全部节点。完成隔离测试和安装，先别切换。
```

名称均为示例。授权切换后会短暂重启 OpenClash。只需要主机或 SSH 别名和订阅名称，**请勿把订阅 URL、面板密码或配置备份放入提示词、仓库或 Issue**。

## 效果和限制

| 项目 | 行为 |
| --- | --- |
| 全部节点 | 保留每个来源实际加载的所有条目，以 `[来源]` 前缀区分跨订阅同名节点 |
| 按来源选择 | 为每个来源创建独立手动组，支持两个或更多订阅 |
| 自动选择和故障转移 | 排除可识别的流量、到期、官网提示项，不从手动组删除 |
| 刷新 | 每个来源默认每两小时刷新。在线模板默认使用已验证快照，可选择跟随原生更新计划 |
| 切换失败 | 在旧配置仍可用且状态允许时尝试恢复。回退不等于卸载 |

需要能通过 SSH 管理的路由器、支持 `[YAML]` 覆盖模块的 OpenClash、Mihomo、Ruby 及可直接读取的单条 HTTPS 订阅。适配 Aethersailor 标准 `Custom_Clash.ini` 和 `api.asailor.org` 的占位 provider 方式，不是任意转换服务的通用客户端。转换服务仍可见请求 IP 和来源数量，并能影响分流规则。原订阅里的自定义 DNS、广告规则和历史选择不自动迁移。启用原生模板更新后，后续下载不经过脚本的结构校验。

## 维护

- [技能入口](SKILL.md)：授权范围、只读盘点与工作流。
- [部署和回滚](references/deploy.md)：依赖、传输命令、逐步验证、恢复方法。
- [迁移和清理](references/migration.md)：自定义规则、旧聚合和私有临时目录。
- [OpenClash](https://github.com/vernesong/OpenClash) · [Mihomo](https://github.com/MetaCubeX/mihomo) · [Custom OpenClash Rules](https://github.com/Aethersailor/Custom_OpenClash_Rules)。

在仓库根目录用 Ruby 3.1+ 和 Minitest 运行离线测试，无需路由器、网络或真实订阅：

```sh
ruby -E UTF-8 tests/aggregate_test.rb
```
