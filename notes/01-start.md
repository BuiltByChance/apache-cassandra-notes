# 01　沿着一次点查认识 Cassandra

一间门店有两张工单。接口收到门店名和工单号后，驱动把请求发给一个节点，由它找到负责该分区的副本。单节点时，这两个角色由同一进程承担。先检验数据模型，到第 07 章再把角色放到三个节点上观察。[官方架构](https://cassandra.apache.org/doc/5.0.9/cassandra/architecture/dynamo.html)

## 启动并确认连接的是哪套数据库

从项目根目录运行下列命令。需要已启动的 Docker Engine（Linux 容器）及支持 `up --wait` 的 Docker Compose。第一次需要拉取镜像。为单节点 Docker 环境预留约 2 GiB 可用内存，三节点练习建议预留约 6 GiB。这是小样本实验预算。[官方安装指南](https://cassandra.apache.org/doc/5.0.9/cassandra/installing/installing.html) · [Compose 配置](../compose.yaml)

```sh
docker compose up -d --wait node1
docker compose exec -T node1 nodetool status
docker compose exec -T node1 cqlsh -f /labs/01-start.cql
```

检查三个可观测结果。若 `up` 未就绪，可用 `docker compose logs --tail 80 node1` 查看启动时的错误。若报宿主机端口占用，先核对本机 9042 正在运行的服务。

| 从哪里读 | 应看到什么 | 能回答什么 |
| --- | --- | --- |
| `nodetool status` | `Datacenter: dc1` 下有一行 `UN` | 从当前节点看，成员存活且已正常加入 |
| `system.local` | `review-single`、`dc1`、`rack1`、`5.0.9`，分区器类名以 `Murmur3Partitioner` 结尾 | CQL 客户端实际连到了哪套集群和版本 |
| `system_schema.keyspaces` | `review_start` 的策略为 `NetworkTopologyStrategy`，`dc1` 对应 `1` | 该 keyspace 在本数据中心为每个分区配置了几份副本 |

## 用三个键值区分行、分区和节点

脚本中的 `PRIMARY KEY (shop, ticket_no)` 让 `shop` 成为分区键，`ticket_no` 成为分区内的聚簇列。它们合起来唯一标识一行。分区器把分区键映射成 token，集群再根据 token 范围和复制策略选择节点。一个节点通常持有多个范围，即虚拟节点（vnode）。[完整工单 CQL](../labs/01-start.cql) · [官方分区与复制](https://cassandra.apache.org/doc/5.0.9/cassandra/architecture/dynamo.html)

脚本查询 `east` 时得到工单 `1 OPEN` 和 `2 CLOSED`，两行的 token 相同。查询 `west` 时得到另一个 token。接着查看这两个分区的自然副本地址，再查看本节点持有的 token 数。

```sh
docker compose exec -T node1 nodetool getendpoints review_start tickets_by_shop east
docker compose exec -T node1 nodetool getendpoints review_start tickets_by_shop west
docker compose exec -T node1 cqlsh -e "SELECT tokens FROM system.local;"
```

两次 `getendpoints` 都返回当前节点的同一个地址。配置给这一个节点分配了 16 个 token，因此最后的集合有 16 个元素。这里的集合是范围的边界，前面 `token(shop)` 则是业务分区在环上的位置。不同分区落到同一节点是正常现象。[官方 getendpoints](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/nodetool/getendpoints.html)

## 第一次独立点查

进入交互式 shell，先选定 keyspace，再用完整主键读取一行。上一节的 `-f` 适合运行文件，下面的命令适合逐句修改。[官方 cqlsh 手册](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/tools/cqlsh.html)

```sh
docker compose exec node1 cqlsh
```

```cql
USE review_start;
SELECT state FROM tickets_by_shop WHERE shop = 'east' AND ticket_no = 2;
SELECT state FROM tickets_by_shop WHERE shop = 'east' AND ticket_no = 3;
EXIT;
```

第一条读取返回 `CLOSED`，第二条返回零行。第 02 章沿用这个推导过程，为订单详情和最近订单列表分别选键。做完当天练习可用 `docker compose stop node1` 停止服务。下次用本章的启动命令继续，命名卷会保留数据。重跑工单脚本会重新初始化这一张练习表。

## 闭卷自测

1. **两个门店返回同一个副本地址，是否属于同一分区？** 分区由完整分区键标识。这里 `east` 和 `west` 的分区不同，一台节点同时持有两者。
2. **16 个 vnode 能否让这一台机器承受一次整机故障？** 不能。范围数量与物理副本数是两件事。停止这唯一的节点，客户端就无法完成读取。
3. **为什么线上排查要同时记录版本、DC 和业务查询结果？** 前两者能识别连接目标。用已知键查到预期值才能继续定位请求是否读到了预期数据。
