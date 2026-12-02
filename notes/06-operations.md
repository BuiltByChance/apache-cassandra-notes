# 06　从请求报错查到节点，再验证一次恢复

付款接口连不上哪一个地址？请求有没有到副本？备份里究竟是哪一版金额？本章的三次练习分别回答这三个问题。在仓库根目录、单节点 `node1` 的环境中执行，避免其他节点持有 RF=1 的实验分区。

## 1. 分清节点状态、协议端口和实际请求

先采集三条独立证据。第一条从节点视角检查集群成员，第二条通过 nodetool 的管理连接查询 native transport，第三条才经客户端协议执行 CQL。[nodetool status](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/nodetool/status.html) · [statusbinary](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/nodetool/statusbinary.html)

```sh
docker compose exec -T node1 nodetool status
docker compose exec -T node1 nodetool statusbinary
docker compose exec -T node1 cqlsh 127.0.0.1 9042 -e "SELECT data_center, release_version FROM system.local;"
```

预期 `dc1` 下有一行 `UN`（Up、Normal），native transport 显示 `running`，CQL 返回一个包含 `dc1` 和服务端版本号的结果。再刻意把客户端端口改为本实验未使用的 `9043`。这条命令应连接失败并以非零状态退出。把端口改回 `9042` 后，同一条查询应该成功。

```sh
docker compose exec -T node1 cqlsh 127.0.0.1 9043 -e "SELECT data_center FROM system.local;"
```

如果应用报连接错，`UN` 只能说明成员状态。把第一条失败命令里的主机、端口、运行位置与应用的实际配置对齐。本例的回环地址属于容器。要定位宿主机上应用的连接问题，还应从该应用所在位置验证映射后的端口。

## 2. 用一次已知请求解释指标

初始化一条付款记录。记录两次 `tablestats` 的表级 `Local read count` 与 `Local write count`，计算差值。中间的文件显式执行一次更新、两次按主键读。[初始化 CQL](../labs/06-operations.cql) · [请求样本](../labs/06-traffic.cql) · [Monitoring](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/operating/metrics.html)

```sh
docker compose exec -T node1 cqlsh -f /labs/06-operations.cql
docker compose exec -T node1 nodetool tablestats review_ops.payment
docker compose exec -T node1 cqlsh -f /labs/06-traffic.cql
docker compose exec -T node1 nodetool tablestats review_ops.payment
docker compose exec -T node1 nodetool tablehistograms review_ops payment
docker compose exec -T node1 nodetool tpstats
docker compose exec -T node1 nodetool compactionstats
```

| 观察 | 本次可核对的结果 | 应用变慢时如何使用 |
| --- | --- | --- |
| 点查与本地表计数 | 两次查询均返回 `P-7, 4201`。独占运行时读计数应增加 2，写计数增加 1 | 同一时间窗口计算增量。多节点时按实际副本采集，再与驱动的请求数、重试数对照 |
| `tablehistograms` | 可看到各分位与 `Read Latency`、`Write Latency` 列。仅内存中有数据时，每次读触及的 SSTable 可以为 0 | 若应用 P99 上升，先比较同窗口本地读写延迟。客户端总耗时还包含排队、网络和协调等环节 |
| `tpstats` | 可找到线程池的 `Active`、`Pending`、`Completed` 列。一次小实验通常很快结束，采样时 `Pending` 常为 0 | 持续采样同一线程池。待处理数持续增长且完成速率跟不上输入，才有积压证据 |
| `compactionstats` | 可看到 `pending tasks` 和当时正在运行的合并。空闲时该值常为 0 | 趋势持续上升时，再用表级 SSTable 数、读延迟以及磁盘 I/O 检查影响范围 |

针对报错时间查看节点日志。下面只取最近 40 行，正常运行也可能没有报错记录。复习时，可再执行一次 `06-traffic.cql` 并预测两次计数的变化。这里反复更新的是同一个值，每次提交的普通更新仍会产生一次副本写入。[tablestats](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/nodetool/tablestats.html) · [tablehistograms](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/nodetool/tablehistograms.html) · [tpstats](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/nodetool/tpstats.html) · [compactionstats](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/nodetool/compactionstats.html)

```sh
docker compose logs --tail 40 node1
```

## 3. 证明一份快照可以恢复到取样时的值

运行下面的演练。脚本只重置本章的恢复目标表，把源表的 `P-7` 初始化为 4200 分，然后生成唯一快照标签。每次重跑都会检查目标表中的这笔付款确实为空。[恢复脚本](../labs/06-restore.sh) · [Backups](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/operating/backups.html)

```sh
docker compose exec -T node1 sh /labs/06-restore.sh
```

| 阶段 | 脚本做什么 | 验收标准 |
| --- | --- | --- |
| 确认起点 | 查源表与同构的 `payment_recovered` | 源表为 4200，目标表查询显示 `(0 rows)` |
| 创建快照 | 对 `review_ops.payment` 执行 `nodetool snapshot`，使用默认的快照前 flush | 列表中出现本次标签。快照目录含 `manifest.json`、`schema.cql` 以及 SSTable 组件 |
| 制造版本差异 | 将源表的金额改成 4300 | 原快照保留 4200 所在的 SSTable |
| 恢复与比对 | 用 `nodetool import --copy-data` 把快照中的 SSTable 导入空的同构表，保留快照的层级及 repair 元数据 | 分别按同一主键查询，源表为 4300，恢复表为 4200。脚本完成断言后打印 `PASS: live=4300 recovered=4200` |

快照通过本节点磁盘上的硬链接保留 SSTable，并可带上建表语句。在线更新落入新的写路径，旧文件仍被快照引用。默认的 `nodetool import` 可移动源文件，实验显式要求复制，并在验证成功后只清理本轮标签。若演练中断，终端已打印该标签，可用 `nodetool listsnapshots` 核对残留快照。[snapshot](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/nodetool/snapshot.html) · [import](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/nodetool/import.html)

本例验证的是**单节点、单表、一个取样时刻**的恢复。业务灾备还需要把快照及 schema 复制到独立存储，并在多节点环境覆盖所有需要的 token 范围。跨表或跨节点需要应用层一致时间点时，应在备份设计中协调写入。用本实验的源值 4300 与快照值 4200，可以解释为什么恢复点之后的写入另需保护。[Backups](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/operating/backups.html)

## 闭卷自测

1. **节点是 UN，为什么付款接口仍可能连不上？** 成员状态和客户端连接路径是两种检查。回忆 9043 的反例，从应用所在位置核对主机、端口与一条真实 CQL 查询。
2. **RF=1 时，为什么本章能预测两次读，而生产端看到的节点计数可能不同？** 本实验只访问一份本地副本。副本分布、协调、重试等因素都会改变生产中的计数对应关系。
3. **列出快照标签能否证明恢复成功？** 能证明创建了快照。要证明可恢复，还需核对目标 schema、把数据导入空目标并读取业务主键，检查恢复值对应快照时间点。
