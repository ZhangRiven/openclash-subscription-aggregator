# 部署和回滚

## 环境与边界

脚本面向正在运行的 OpenClash，使用 `/etc/openclash/core/clash_meta`、`/usr/share/openclash/YAML.rb` 的 `overwrite_run`、UCI `config_subscribe` 与按完整配置路径限定的 `config_overwrite`。需要 root、Ruby 3.1+、ruby-yaml、支持 `-t` 的 UCI、curl、sha256sum、netstat、nslookup，以及配置了密码和 `cn_port` 的本机 HTTP 控制器。没有这些条件时，先报告差异，不自动升级系统或开放控制器。

来源须为至少两条不同、启用、可由 Mihomo 直接读取的单一 HTTPS 订阅。支持原 `sub_ua`，不迁移自定义请求头、需要额外登录的源、多行订阅或原转换器的节点重命名及筛选参数。来源名须以字母、汉字等文字或数字开头，最长 48 个字符，其余可含 `_`、`.`、`-`。目标名为最多 32 个 ASCII 字母、数字、`_` 或 `-`，首字符是字母或数字。目标已存在时选择新名字；不要为腾出名字先删旧配置。

使用标准 `Custom_Clash.ini` 和 `https://api.asailor.org/sub`，在线请求只传模板、公共选项和形如 `provider:Sub1,https://sub1.invalid/nodes` 的条目。转换器能看到请求出口 IP 和来源数量。它仍是规则信任方：白名单和结构校验不证明分流策略符合用户需求。若指定其他模板或转换器，先检查兼容性和信任边界，不擅自换回默认服务。

## 暂存

执行前确认设备的 `/tmp`、持久存储和内存足够容纳第二个内核、Geo 数据副本、各源及规则缓存。确认没有正在执行的订阅更新、其他人编辑配置或会影响目标的全局覆盖。若路由器是唯一 SSH 回程，安排本地控制台或其他恢复方式再切换。

在技能目录用以下命令单独创建私有临时目录。记下命令返回的绝对路径。只能使用形如 `/tmp/oc-aggregate.` 加字母数字随机后缀的单行结果，不能把 SSH 登录横幅当作路径。

```sh
ssh router-alias 'umask 077; mktemp -d /tmp/oc-aggregate.XXXXXX'
```

将下文示例路径替换为刚得到的路径，示例来源名也要替换。若目标不支持 SFTP，OpenSSH 的 `scp -O` 可使用旧 SCP 协议。传输前核对本地脚本和目标主机，传输失败则停止。不要把订阅凭据、导出的 UCI 或路由器历史文件下载到仓库。

```sh
scp -O scripts/aggregate.rb scripts/router.rb scripts/runtime.rb router-alias:/tmp/oc-aggregate.Ab12Cd/
ssh router-alias
```

以下命令在同一台路由器上逐条执行。每次新 SSH 会话都要先进入同一个私有目录，`cd` 失败不得继续。

```sh
cd /tmp/oc-aggregate.Ab12Cd
ruby -E UTF-8 router.rb prepare All-in-One Alpha Bravo Charlie
```

`prepare` 仅向该目录写入 `before.uci`、模板、合并产物、覆盖模块及计划，不修改活动配置。来源顺序决定 `Sub1` 至 `SubN` 和故障转移顺序。检查返回码为 0，来源数正确。若上游模板变动，审查所需字段和资源，不放宽检查来强行通过。

## 隔离验证

```sh
ruby -E UTF-8 router.rb check
```

仅使用回环端口 `19789` 和 `19909`，独立工作目录和随机控制器密钥。临时内核不启用 TUN、接管 DNS 或改写防火墙。它会建立外部连接、消耗一定订阅流量。约 65 秒内等待控制器和规则集就绪，随后通过临时 HTTP 代理请求 `https://www.gstatic.com/generate_204`。路由器必须能直接下载原订阅和规则。失败后先查原因；不要把原始日志或错误行发到聊天。重新生成请用新的私有目录。

核对来源实际载入数量；如已有可信的各源节点基线，逐源比较并解释差异。脚本核验的是 Mihomo 解析出的节点及分组关系，不能证明服务商返回的列表没有截断。分组检查会拒绝重复前缀后重名、空源、手动组丢失节点、自动组包含已识别提示项和空规则集。检查结束后临时内核退出，不共享缓存或选择历史。

## 安装与激活

```sh
ruby -E UTF-8 router.rb install
```

仅在明确授权自动更新模板时，用 `install --auto-template` **代替** 上述命令。不要连用。普通安装创建一个禁用计划更新的转换订阅，已生成的配置仍可使用。原生自动或手动更新会再次从转换器取得规则，不经过本脚本的校验。两种模式均由本地 provider 按 7200 秒间隔刷新节点。原订阅 URL 或 UA 变更后需要重建本地模块，不会从 UCI 自动同步。

安装仅新建 `/etc/openclash/config/目标.yaml`、`/etc/openclash/overwrite/目标-local` 和相应两条 UCI 记录。真实链接存在于原 UCI、覆盖模块、运行配置及私有临时目录中；限制这些文件及其备份的访问权限。若安装中断，先按目标名检查是否已有记录和文件，不直接重跑或用旧 UCI 覆盖整机。

```sh
ruby -E UTF-8 router.rb activate
```

这一步会切换并重启 OpenClash，网络可能短暂中断。脚本会检查配置标记、控制器、各组成员、规则集、每源数量与隔离阶段是否一致，并测试本机 DNS 与 HTTPS。需要再查时可执行 `ruby -E UTF-8 router.rb verify`。正式运行时的模块与自定义脚本可能改变结果，生产验证不可省略。

## 恢复

激活失败且目标仍为当前配置时，脚本尝试恢复原路径并重启。确认原配置标记和控制器已恢复后另查 DNS 和连通性。进程被强杀、设备重启、并发编辑或 SSH 中断时不能保证自动恢复。先核对活动项。若目标仍活动、旧配置仍存在、私有目录尚在，且已获回退授权，可执行一次：

```sh
ruby -E UTF-8 router.rb rollback
```

该操作只恢复原活动配置，不删除新配置和订阅。临时目录丢失时，在 LuCI 中选回事先记录的原配置并应用，再核查网络。遇到新修改或无法确认恢复结果时停止，报告当前状态。`before.uci` 只用于受控比对，不自动整文件覆盖。完成后按 [迁移和清理](migration.md) 处理私有目录。
