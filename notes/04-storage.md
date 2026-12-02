# 04　从写入成功到磁盘回收

订单接口刚把状态改成 `PAID`，为什么一次读取还能同时返回昨天写入的金额？回答这个问题，要跟踪同一分区在 memtable 和多份 SSTable 中的版本。本章使用单节点 `node1`、`dc1`、RF=1。若已做过多节点实验，请使用入门章的独立单节点环境。否则这个分区可能存放在别的节点上。

在仓库根目录运行下列命令。脚本重置实验表 `review_storage.order_state`，依次打印五组观测。重复练习时从头运行即可。[初始化 CQL](../labs/04-storage.cql) · [完整实验](../labs/04-storage.sh)

```sh
docker compose exec -T node1 sh /labs/04-storage.sh
```

| 阶段 | 对 `O-101` 的操作 | 如何判读 |
| --- | --- | --- |
| 1 | 写入 `NEW, 7900` | CQL 已能读出两列。空闲节点上通常能见到 memtable 数据，SSTable 数可为 0 |
| 2 | 手动 flush | `getsstables` 列出包含这个分区的文件，表的活跃 SSTable 数至少为 1 |
| 3 | 只把状态更新为 `PAID`，读取后再次 flush | 返回 `PAID, 7900`。第二次 flush 后通常会多出一份包含同一分区的文件 |
| 4 | 删除金额，再送达一笔时间戳较早的金额更新 | 状态仍为 `PAID`，金额显示 `null` |
| 5 | 对实验表手动执行 compaction | 小样本下包含该分区的活跃文件通常减少。查询仍返回 `PAID, null` |

## 1. 已确认写入的落点

启用 `durable_writes` 时，副本把变更追加到本节点的 commit log，并更新该表的内存结构 memtable。commit log 供同一节点上的多张表共用。启动时可以重放已持久化、尚未刷入 SSTable 的变更。写成功时的断电保护程度取决于日志同步配置，例如 `periodic` 模式允许写入先于下一次磁盘同步得到确认。[Storage Engine](https://cassandra.apache.org/doc/5.0.9/cassandra/architecture/storage-engine.html)

阶段 1 的 cqlsh 已经读到 `NEW, 7900`。同时看 `tablestats` 的 `Memtable data size`、`SSTable count`，再用下面两条命令核对本镜像的日志配置与分段文件。分段可能预先分配，仅凭文件大小或文件名无法把某段归属给一笔订单。若后台先触发了 flush，阶段 1 也可能已经出现 SSTable。

```sh
docker compose exec -T node1 grep -E "^commitlog_sync(_period)?:" /etc/cassandra/cassandra.yaml
docker compose exec -T node1 ls /var/lib/cassandra/commitlog/
```

## 2. Flush 写出新文件，按列合并才能还原一行

阶段 2 的 `nodetool flush review_storage order_state` 把当前 memtable 刷成不可变的有序 SSTable。阶段 3 仅给 `state` 写新版本，已经刷盘的 `amount_cents` 仍然有效。副本读取分区时，在相关 memtable 和 SSTable 中按时间戳合并各列以及删除标记。分区跨两个文件时，读路径可能要检查多个来源。Bloom filter 可以排除肯定没有该分区的 SSTable，判断为“可能包含”时还需继续查找。[Storage Engine](https://cassandra.apache.org/doc/5.0.9/cassandra/architecture/storage-engine.html) · [Bloom Filters](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/operating/bloom_filters.html)

回看阶段 3 的两种证据。第一次读取同时返回 `PAID` 和 `7900`，说明只覆盖了写入的新列。紧接着的 `getsstables` 列出同一分区参与过的活跃文件。文件数说明数据分布，某次请求实际访问的 SSTable 数可以从 `tablehistograms` 的 `SSTables` 列观察其分布。样本太少时只看数量级。要观察一次请求，可运行下面的点查。命中返回 `PAID`，未命中返回零行，cqlsh 同时给出每次请求的追踪记录。具体事件、耗时、缓存命中和是否发生过滤误判随运行状态变化。[getsstables](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/nodetool/getsstables.html) · [Monitoring](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/operating/metrics.html)

```sh
docker compose exec -T node1 cqlsh -f /labs/04-trace.cql
docker compose exec -T node1 nodetool tablehistograms review_storage order_state
```

## 3. 删除先生效，回收需要满足条件

阶段 4 先取原金额的写入时间戳 `T`（微秒），在 `T+2` 删除金额，然后才送达一笔 `T+1` 的更新。后到达的更新比原值新，但早于删除标记。预期金额仍为 `null`。删除标记会沿正常写路径进入 memtable 并刷盘，它也参与读时的时间戳比较。阶段 5 把重叠的 SSTable 合并，覆盖掉的旧值可在合并中丢弃。要清除删除标记本身，还须经过 `gc_grace_seconds`，并满足旧数据重叠范围等安全条件。[Tombstones](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/operating/compaction/tombstones.html) · [Compaction overview](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/operating/compaction/overview.html)

检查本次实验实际采用的配置。预期 `gc_grace_seconds` 为 `864000`，compaction 类名以 `SizeTieredCompactionStrategy` 结尾。三次很小的主动 flush 配合整表 compaction，便于在短时间比较文件布局。正式服务中的合并会消耗磁盘吞吐和临时空间。本次实验的结束条件是逻辑结果正确、活跃文件发生合并。释放磁盘字节数还受快照引用及异步文件清理等因素影响。

```sh
docker compose exec -T node1 cqlsh -e "SELECT gc_grace_seconds, compaction FROM system_schema.tables WHERE keyspace_name='review_storage' AND table_name='order_state';"
```

## 闭卷自测

1. **写成功时还没有 SSTable，服务重启靠什么恢复？** 已同步到磁盘的 commit log 可以重放。用阶段 1 的读结果和日志同步配置解释仍可能存在的掉电窗口。
2. **金额为什么能跨两次状态写入保留下来？** 普通更新只写指定列。阶段 3 读到的金额来自前一次写入，状态来自较新的写入。
3. **为什么一次 compaction 后，删除仍能压住旧写入？** 实验表的宽限期为十天。阶段 4、5 中删除标记的时间戳均高于迟到的金额写入，合并前后应读到相同结果。
