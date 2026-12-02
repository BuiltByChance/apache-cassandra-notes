# 07　三节点上确认一次支付需要几份响应？

假设付款回调把回执从 `OPEN` 改成 `PAID`。一台机器停机时接口还能确认付款吗？客户接下来能否查到它？本章固定同一个分区、同一个数据中心和同一份数据，只改变存活副本数与请求的一致性级别。

## 先预测，再停节点

复制因子（RF）由 keyspace 指定，决定一个分区放几份。一致性级别（CL）由每次操作选择，决定协调节点需要多少副本响应才可报告成功。普通写会被送往该分区的副本，选择较低 CL 只会减少成功所需的确认数。这里的 `dc1` 配置三个完整副本。[官方 Dynamo 架构与一致性级别](https://cassandra.apache.org/doc/5.0.9/cassandra/architecture/dynamo.html)

| 从协调节点看可用的副本 | `LOCAL_ONE` 需要 1 | `LOCAL_QUORUM` 需要 2 | `ALL` 需要 3 |
| --- | --- | --- | --- |
| 3 | 可满足 | 可满足 | 可满足 |
| 2 | 可满足 | 可满足 | 副本不足 |
| 1 | 可满足 | 副本不足 | 副本不足 |

表中“可满足”只判断副本数量，假设存活节点能在期限内响应。多数派为 `floor(3/2)+1 = 2`。对同一个分区，在同一 DC 内一次成功写和随后读取均取本地多数派，两个确认集合必有交集。按写时间决胜、期间没有竞争写且时钟正常时，可以据此推导可见值。有竞争的扣款、占座仍要定义条件写或业务去重。[官方一致性保证](https://cassandra.apache.org/doc/5.0.9/cassandra/architecture/guarantees.html) · [第 03 章的条件写](03-cql.md)

## 1. 找到协调节点与三个副本

从项目根目录执行。先停止单节点练习以释放内存，再启动独立的三节点网络。三台容器运行在同一台宿主机，足以实验副本计数和进程故障。如果网段与本机已有网络重叠，可在根目录的 `.env` 中设置 `REVIEW_SUBNET_PREFIX=172.28.247` 等可用私网前缀，再创建实验网络。[Compose 配置](../compose.yaml)

```sh
docker compose stop node1
docker compose --profile cluster up -d --wait replica1 replica2 replica3
docker compose --profile cluster exec -T replica1 nodetool status
```

看到 `dc1` 下三行 `UN` 后再初始化数据。若还有 `UJ`，说明成员正在加入，稍后重复最后一条命令。三个 rack 在此只表示逻辑拓扑。第一次写使用 `ALL`，预期写入和读回均成功。[初始化脚本](../labs/07-replicas.cql)

```sh
docker compose --profile cluster exec -T replica1 cqlsh -f /labs/07-replicas.cql
docker compose --profile cluster exec -T replica1 nodetool getendpoints review_ring receipts r-7
docker compose --profile cluster exec -T replica2 cqlsh -e "CONSISTENCY ALL; SELECT state FROM review_ring.receipts WHERE receipt_id='r-7';"
```

`system.peers_v2` 在 `replica1` 上列出另外两个成员。`getendpoints` 对业务键 `r-7` 列出三个地址。最后一个命令通过 `replica2` 也读到 `OPEN`。接收客户端请求的节点担任此次操作的协调者。seed 节点帮助成员发现，应用可联系其他可用节点。一般集群中协调者也可能不持有目标分区。[官方副本定位命令](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/nodetool/getendpoints.html)

## 2. 停一台，比较多数派写入与全副本读取

```sh
docker compose --profile cluster stop replica3
docker compose --profile cluster exec -T replica1 nodetool status review_ring
```

等 `replica1` 看到两行 `UN`、一行 `DN`。故障检测有延迟，必要时重复状态查询。以下每条命令启动一个新的 cqlsh 会话，故在各自会话内显式设 CL。

```sh
docker compose --profile cluster exec -T replica1 cqlsh -e "CONSISTENCY LOCAL_QUORUM; UPDATE review_ring.receipts SET state='PAID' WHERE receipt_id='r-7'; SELECT state FROM review_ring.receipts WHERE receipt_id='r-7';"
docker compose --profile cluster exec -T replica1 cqlsh -e "CONSISTENCY ALL; SELECT state FROM review_ring.receipts WHERE receipt_id='r-7';"
```

第一条应读到 `PAID`。第二条应以非零状态退出，错误详情包含 `Unavailable`，需要 3 个副本，存活 2 个。cqlsh 有时在外层显示 `NoHostAvailable`，展开其中的节点错误即可看到所需数和存活数。若刚停机时出现超时，先检查从协调者看到的存活数再重试。这里用读请求制造预期错误，便于核对状态。

## 3. 再停一台，同一条读请求改变结果

```sh
docker compose --profile cluster stop replica2
docker compose --profile cluster exec -T replica1 nodetool status review_ring
```

待出现一行 `UN`、两行 `DN` 后执行。

```sh
docker compose --profile cluster exec -T replica1 cqlsh -e "CONSISTENCY LOCAL_QUORUM; SELECT state FROM review_ring.receipts WHERE receipt_id='r-7';"
docker compose --profile cluster exec -T replica1 cqlsh -e "CONSISTENCY LOCAL_ONE; SELECT state FROM review_ring.receipts WHERE receipt_id='r-7';"
```

第一条报 `Unavailable`，需要 2 个副本，存活 1 个。第二条应读到 `PAID`。上一步写成功时只有 `replica1` 和 `replica2` 在线，两者都确认了这次写，所以这里连到其中任何一个都有依据读到新值。若之前按 `ONE` 写，又从另一份副本按 `ONE` 读，两次操作可能没有交集。

## 4. 恢复节点，验证数据收敛

```sh
docker compose --profile cluster up -d --wait replica2 replica3
docker compose --profile cluster exec -T replica1 nodetool status review_ring
docker compose --profile cluster exec -T replica1 nodetool statushandoff
```

等三个节点恢复 `UN`。默认配置下 `statushandoff` 显示 hinted handoff 已启用。停机期间，协调者可暂存发给离线副本的写入，节点恢复后再补发。该命令显示配置状态，无法据此断言某条写入是通过 hint 补齐的。运行下面的表级 full repair，由副本核对共同 token 范围的数据并按需传输差异。[官方 Hints](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/operating/hints.html) · [官方 Repair](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/operating/repair.html)

```sh
docker compose --profile cluster exec -T replica1 nodetool repair --full review_ring receipts
docker compose --profile cluster exec -T replica3 cqlsh -e "CONSISTENCY ALL; SELECT state FROM review_ring.receipts WHERE receipt_id='r-7';"
```

预期 repair 成功结束，随后经重启过的 `replica3` 以 `ALL` 读到 `PAID`。若数据提前补齐，repair 可能无须传输业务数据。本实验恰好有三个节点且 RF=3，因此该节点持有这张表的全部分区范围。一般集群中，运维需安排覆盖所有范围的修复，并在删除标记可被回收前留足时间。[第 04 章的删除实验](04-storage.md)

完成后执行 `docker compose --profile cluster stop replica3 replica2 replica1`。下次从第 1 步重跑会重新将 `r-7` 设为 `OPEN`。要继续前六章，执行 `docker compose up -d --wait node1`。

## 闭卷自测

1. **RF=3，为什么一台停机时的写可以成功？** 本次使用 `LOCAL_QUORUM`，同一个 DC 里另外两个副本都已确认。改为 `ALL` 便无法满足。
2. **如果换成两个各 RF=3 的数据中心，两个本地多数派必有交集吗？** 只在同一 DC 里有这个保证。例如 DC-A 的确认集合为 A1、A2，DC-B 的读取集合为 B1、B2，两组没有共同副本。
3. **支付接口超时，为什么不能立刻判定付款失败？** 超时只表示期限内没有收到足够的响应。部分副本可能已经写入。请对照第 05 章的固定键重放和计数器重放，分别判断再次发送的业务后果。
