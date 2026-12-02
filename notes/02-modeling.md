# 02　从订单 API 推导表结构

有两个接口要上线。客服凭订单号查金额，买家打开订单页看最新两笔。先为每个接口写出请求中已经知道的键，再决定哪些行应当放在一起。Cassandra 的分区键决定数据落在哪组副本上，聚簇列决定同一分区里如何定位和排序。这个选择会直接体现在接口需要几次读取上。[官方数据建模导论](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/data-modeling/intro.html)

## 复现环境

从仓库根目录运行下面的命令。脚本会重置 `review_model` 下的两张练习表，写入五笔订单，再依次输出 A 至 D 四组查询。若想改动查询，可用第二条命令进入交互式 cqlsh。[完整 CQL](../labs/02-modeling.cql)

```sh
docker compose exec -T node1 cqlsh -f /labs/02-modeling.cql
docker compose exec node1 cqlsh -k review_model
```

## A　把访问模式写成主键

| 接口 | 请求已知 | 结果要求 | 表和主键 |
| --- | --- | --- | --- |
| 订单详情 | `order_id` | 最多一行，返回买家和金额 | `orders_by_id`，分区键 `order_id` |
| 当日订单列表 | `buyer`、UTC 日期 | 按订单时间倒序，时间相同则按订单号升序 | `orders_by_buyer_day`，分区键 `(buyer, utc_day)`，聚簇列 `placed_at, order_id` |

列表表的关键定义如下。内层括号把两列组成一个分区键。相同买家、相同日期的所有订单因此共享一个分区。四列合在一起标识一行。[官方主键与聚簇顺序](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/ddl.html)

```cql
CREATE TABLE IF NOT EXISTS orders_by_buyer_day (
    buyer text,
    utc_day date,
    placed_at timestamp,
    order_id text,
    state text,
    total_cents int,
    PRIMARY KEY ((buyer, utc_day), placed_at, order_id)
) WITH CLUSTERING ORDER BY (placed_at DESC, order_id ASC);
```

在 cqlsh 里执行这两个接口的查询。

```cql
SELECT buyer, total_cents FROM orders_by_id WHERE order_id = 'o-103';

SELECT order_id, placed_at FROM orders_by_buyer_day
WHERE buyer = 'u7' AND utc_day = '2026-06-02' LIMIT 2;
```

第一条返回 `u7, 8000`，金额单位是分。第二条依次返回 `o-103, o-101`。买家 `u8` 虽然有下单更晚的 `o-104`，却在另一个分区。`LIMIT 2` 让这次单分区读取在拿到两行后结束。

再试一次不符合详情表主键的查询。在交互式 cqlsh 单独执行以下语句，预期出现要求允许过滤的错误。

```cql
SELECT order_id FROM orders_by_id WHERE buyer = 'u7';
```

详情表的 `buyer` 没有索引，定位订单号时用到的分区键也缺失。加上 `ALLOW FILTERING` 可以观察到四笔匹配订单，但这个读法可能要检查大量无关分区。线上订单列表已经有按买家和日期读取的路径。[官方 SELECT 与过滤](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/dml.html#allow-filtering)

## B　用第二个聚簇列保存同时下单的两行

同一买家的 `o-101`、`o-102` 都在 UTC 的 `00:01:00` 下单。查一个左闭右开的时间窗，起点包含在内，终点处的 `o-103` 留给下一个窗口。

```cql
SELECT order_id FROM orders_by_buyer_day
WHERE buyer = 'u7' AND utc_day = '2026-06-02'
  AND placed_at >= '2026-06-02T00:00:00Z'
  AND placed_at <  '2026-06-02T00:04:00Z';
```

依次得到 `o-101, o-102`。聚簇顺序先比较 `placed_at`，相等时才比较 `order_id`。假如主键只有 `((buyer, utc_day), placed_at)`，这两次写入会命中同一行。设计聚簇键时既要满足筛选和排序，也要检查业务能否生成重复的键。[官方聚簇列与 SELECT 范围条件](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/dml.html#where-clause)

## C　分桶同时改变分区大小和读请求数

假设要查 `u7` 在 UTC `06-01 23:55` 到 `06-02 00:04` 之间的订单。应用把这个窗口按午夜切成两次单分区读取。日期由应用用同一个 UTC 规则从 `placed_at` 推出。脚本 C 先查新桶，得到 `o-101, o-102`，再执行下面的旧桶查询，得到 `o-100`。两桶的时间区间互不重叠，按这个次序拼接就是所需顺序。

```cql
SELECT order_id FROM orders_by_buyer_day
WHERE buyer = 'u7' AND utc_day = '2026-06-01'
  AND placed_at >= '2026-06-01T23:55:00Z'
  AND placed_at <  '2026-06-02T00:00:00Z';

SELECT count(*) FROM orders_by_buyer_day
WHERE buyer = 'u7' AND utc_day = '2026-06-02';
```

第二条得到 `3`，这里只统计三个已知样例行。选桶时需要估计**最忙的单个买家**。假设一个采购账号整天每分钟写 40 笔，每行有效载荷估为 400 字节。在宿主机安装了 Python 3 时，执行以下计算可以替换流量和行宽，观察日桶与 30 天桶的差异。

```sh
python -c "n=40*60*24; print(n, round(n*400/1024**2,1), round(30*n*400/1024**2,1))"
```

输出 `57600 22.0 659.2`，分别是单日行数、日桶有效载荷 MiB 和 30 天桶有效载荷 MiB。这里把写入速率视为全天恒定，实际磁盘占用还受主键、元数据、压缩和删除数据等影响。日桶限制长期增长，但同一个热买家当天的所有写入仍在同一分区。改成小时桶会再缩小单桶，一整天列表则最多要读 24 个桶。[官方分区大小估算与分桶](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/data-modeling/data-modeling_refining.html)

## D　为同一笔订单维护两个查询结果

脚本 D 故意只在详情表把 `o-103` 改为 `PAID`，模拟一次更新在写第二张表之前中断。两个接口此时分别读到 `PAID` 和 `NEW`。下面的更新用列表表的完整主键补齐状态。脚本最后一条查询会读到 `PAID`。

```cql
UPDATE orders_by_buyer_day SET state = 'PAID'
WHERE buyer = 'u7' AND utc_day = '2026-06-02'
  AND placed_at = '2026-06-02T00:04:00Z' AND order_id = 'o-103';
```

这是反范式建模交给应用的责任。事件处理器需要知道所有查询表的主键，失败后才能补写。多次状态变化还要处理事件乱序，避免迟到的旧状态覆盖新状态。下一章的写时间和条件更新实验分别演示两种相关语义。[写时间与条件更新](03-cql.md)

## 闭卷复习

| 问题 | 可核对的答案 |
| --- | --- |
| `PRIMARY KEY (buyer, utc_day, placed_at, order_id)` 少了一层括号会怎样？ | 分区键只剩 `buyer`，日期变成首个聚簇列。该用户的所有日期仍进入同一分区，失去分桶效果。 |
| 为什么订单号在详情表是分区键，在列表表是最后一个聚簇列？ | 详情请求只知道订单号。列表请求需要聚合买家当天的订单，订单号用于区分同一时刻下的多笔订单。 |
| 买家要看跨两天的最新两笔，较新的一天已经读到两笔，还需查前一天吗？ | 在两个桶都按订单 UTC 时间生成的前提下可直接返回。新桶只有一笔时，再从旧桶取一笔。 |
| 副本修复能否自动修正 D 中的 `NEW`？ | 两张查询表是独立业务数据。修复同步同一表的副本，跨表状态需要应用写入或对账。 |
