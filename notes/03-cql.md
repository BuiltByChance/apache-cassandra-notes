# 03　写入、过期与并发控制

订单系统重复投递同一个状态会怎样？两个用户同时占座谁能成功？临时保留原因过期后订单还在吗？下表可作复习卡。第一次学习时，先遮住结果列，再运行脚本核对。[完整 CQL](../labs/03-cql.cql)

```sh
docker compose exec -T node1 cqlsh -f /labs/03-cql.cql
docker compose exec node1 cqlsh -k review_cql
```

第一条命令重置 `review_cql` 中本章的五张练习表，独立生成样本。第二条进入交互式 cqlsh，可重复下文的查询。整套写入要从脚本开头重跑，尤其是 LWT 和计数器练习。

| 脚本段 | 要预测的行为 | 应观察到的结果 |
| --- | --- | --- |
| A | 对缺失键 UPDATE，再向同一键 INSERT 其他列 | 一行 `upsert-1, u7, NEW` |
| B | 先写较大时间戳，再写较小时间戳 | `PAID, 1700000000000200` |
| C | 删列，再收到较老的该列写入，最后删行 | 先是 `u7, null`，随后 0 行 |
| D | 两人抢同一座位，然后带前置条件转让 | `[applied]` 依次为 `True, False, False, True`，持有人为 `carol` |
| E | 同一订单一次写两条事件 | `1 created`、`2 paid` |
| F | 用 SAI 对非主键金额列做范围查询 | `kettle, 6800` |
| G | 相同的集合添加和计数增量各执行两遍 | `{'sale'}` 和 `2` |
| H | 只给临时原因设 20 秒 TTL | 到期前有 `pending`，到期后仍有买家 `u9` |

## A–C　判断更新粒度，再判断写时间

**Upsert 以完整主键定位行。** 普通 `INSERT` 和 `UPDATE` 都能创建行。A 先用 `UPDATE` 写入状态，再用 `INSERT` 只提交订单号和买家，省略的 `state` 保留原值。对普通列显式写入 `null` 则有删除该值的语义。通过以下命令可以直接检验省略和显式清空的区别。[官方 INSERT 与 UPDATE](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/dml.html)

```cql
SELECT order_id, buyer, state FROM order_state WHERE order_id = 'upsert-1';
UPDATE order_state SET buyer = null WHERE order_id = 'upsert-1';
SELECT buyer, state FROM order_state WHERE order_id = 'upsert-1';
```

第二个结果为 `null, NEW`。同一行可以保留由不同写入贡献的列值。

**同一普通单元格的不同版本按写时间解决冲突。** B 用 `USING TIMESTAMP` 给同一列指定不同的微秒时间戳，故意让旧写后到。下列查询应返回 `PAID` 和 `1700000000000200`。`WRITETIME` 读的是该列值的写时间，业务字段 `placed_at timestamp` 的数值精度则是毫秒。实验的固定时间仅用于比较两个版本。[官方 DML](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/dml.html) · [官方时间类型](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/types.html)

```cql
UPDATE order_state USING TIMESTAMP 1700000000000200 SET state = 'PAID' WHERE order_id = 'clock-probe';
UPDATE order_state USING TIMESTAMP 1700000000000100 SET state = 'NEW'  WHERE order_id = 'clock-probe';
SELECT state, WRITETIME(state) AS write_us FROM order_state WHERE order_id = 'clock-probe';
```

**删除也有写时间。** C 以 `1700000000000400` 删除 `state`，再送入时间更早的 `SENT`。列删除标记（tombstone）屏蔽了旧值，买家仍可读取。随后的 `DELETE FROM …` 删除整行。下面在独立键上复现列删除，预期 `buyer = 'u7'`、`state = null`。查询结果反映当前可见性，磁盘上的旧版本和删除标记要等满足条件的 compaction 才能清理。[官方删除标记与清理条件](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/operating/compaction/tombstones.html)

```cql
INSERT INTO order_state (order_id, buyer) VALUES ('delete-probe', 'u7');
DELETE state FROM order_state USING TIMESTAMP 1700000000000400 WHERE order_id = 'delete-probe';
UPDATE order_state USING TIMESTAMP 1700000000000300 SET state = 'SENT' WHERE order_id = 'delete-probe';
SELECT buyer, state FROM order_state WHERE order_id = 'delete-probe';
```

## D　把占座写成一次有条件的修改

两个请求都可能先读到空座，再分别提交普通写入。要让调用者获知自己是否占到，直接让 Cassandra 判断 `IF NOT EXISTS`。D 用顺序提交模拟同一个键的两次竞争，无需靠线程时序碰运气。第一次能创建 `desk-7`，第二次得到 `[applied] = False`，结果中带出现持有人 `alice`。再用 `IF holder = …` 转让，前置条件取 `bob` 时失败，取 `alice` 时成功，最后查询得到 `carol`。

```cql
SELECT holder FROM reservations WHERE slot = 'desk-7';
UPDATE reservations SET holder = 'dave' WHERE slot = 'desk-7' IF holder = 'alice';
```

脚本执行后的 `holder` 已是 `carol`，所以此处比较失败，持有人保持原值。驱动调用时要检查 `[applied]`。有条件的修改属于轻量事务（LWT），通过 Paxos 协调，增加副本间通信，适合占用唯一资源或有前置状态的更新。维护这个约束的写入方应遵循相同的条件写入协议。[官方条件 INSERT 与 UPDATE](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/dml.html)

## E　给 batch 明确的原子性边界

E 把 `created` 和 `paid` 放进同一张表的同一个 `order_id` 分区，聚簇键 `seq` 分别为 1 和 2。用 `BEGIN UNLOGGED BATCH … APPLY BATCH` 一次提交这两个变化，随后用一条分区查询检查两行。用显式序号表达业务顺序，批中的语句可能共享同一个写时间。

```cql
SELECT seq, event FROM events_by_order WHERE order_id = 'o-7';
```

预期依次得到 `1 created`、`2 paid`。单分区批次可原子且隔离地应用。跨分区的默认 logged batch 依靠 batch log 在故障后补齐，完成前读者可能只看到部分分区。跨分区 unlogged batch 若失败则可能只成功一部分。这个成功样例能检验两条事件的内容。故障和隔离语义取自官方 BATCH 规范。[官方 BATCH](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/dml.html#batch_statement)

## F　用 SAI 支持非主键条件

`offers` 的分区键是 `sku`，后台想按售价筛选商品。F 为普通列 `total_cents` 建立 Storage-Attached Index（SAI），再写入 2400 分的咖啡和 6800 分的水壶。在 cqlsh 中执行以下语句可重复验证，预期只返回 `kettle, 6800`。

```cql
CREATE INDEX IF NOT EXISTS offers_cents_sai ON offers (total_cents) USING 'sai';
SELECT sku, total_cents FROM offers WHERE total_cents >= 5000;
```

该索引允许按数值范围定位候选行。把阈值改成 `0` 则两个商品都会命中，结果以集合核对即可。命中过多的条件仍可能涉及大量分区。固定高频的单分区读取与这种后台筛选具有不同的成本。在已有大量数据的表上创建索引时，要等初始索引构建完成后再验证查询。[官方 SAI 快速入门](https://cassandra.apache.org/doc/5.0.9/cassandra/getting-started/sai-quickstart.html)

## G　让重放同一请求的后果可见

G 将 `'sale'` 向 `set<text>` 加入两次，元素仍然只有一个。小而有界的去重标签适合 set。点击次数使用单独的 counter 表，`clicks = clicks + 1` 每执行一次都会增加。计数器表中主键之外的列必须都是 counter。脚本执行后再次运行下列语句，预期标签仍是 `{'sale'}`，点击从 2 变为 3。

```cql
UPDATE offers SET tags = tags + {'sale'} WHERE sku = 'coffee';
UPDATE click_counts SET clicks = clicks + 1 WHERE sku = 'coffee';
SELECT tags FROM offers WHERE sku = 'coffee';
SELECT clicks FROM click_counts WHERE sku = 'coffee';
```

因此，发生超时、无法判断计数器写入结果时，盲目重试可能多记一次。给驱动配置幂等标志前，先用“已成功但响应丢失，应用把同一指令再发一遍”测试业务含义。[官方集合和计数器语义](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/types.html)

## H　区分列值的 TTL 和整行的生命周期

脚本最后先持久写入买家 `u9`，再只对 `hold_reason` 执行 `UPDATE … USING TTL 20`。紧随其后的查询通常得到 `pending` 和介于 1 至 20 之间的剩余秒数。退出 cqlsh 后，从宿主机执行这两条命令，观察到期后的读值。

```sh
docker compose exec -T node1 sleep 21
docker compose exec -T node1 cqlsh -e "SELECT buyer, hold_reason, TTL(hold_reason) AS remaining_s FROM review_cql.order_state WHERE order_id = 'ttl-1';"
```

预期仍有一行 `u9, null, null`。若想再次观察倒计时，进入 cqlsh 重做 `UPDATE order_state USING TTL 20 SET hold_reason = 'pending' WHERE order_id = 'ttl-1';`，并立刻执行同一个 `SELECT`。重写会重新计算所写单元格的到期时间，这也是给带 TTL 的请求制定重试策略时需要考虑的副作用。[官方 TTL 更新参数](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/dml.html) · [官方过期值与 tombstone](https://cassandra.apache.org/doc/5.0.9/cassandra/managing/operating/compaction/tombstones.html)

## 闭卷复习

| 自测题 | 可核对的答案 |
| --- | --- |
| 要确保同一订单号只发一份兑换券，普通 INSERT 重复执行够吗？ | 普通写会 upsert，调用者区分不了首次领取与重复领取。用订单号作主键，执行 `IF NOT EXISTS` 并检查 `[applied]`。 |
| 调整 `placed_at` 值会让其他列自动胜出冲突吗？ | 胜负由被修改单元格的写时间决定。业务列的时间值只是数据。 |
| 给 `hold_reason` 设置 TTL 后又写了一次相同 TTL，为何清除比预计更晚？ | 到期时间按本次写入重新计算。固定截止时间的业务需要从截止时间推导剩余 TTL。 |
| 把 500 个不同买家的独立写请求合进一个 batch 有什么成本？ | 协调者要处理跨分区写，logged batch 还要维护 batch log。跨分区也没有读隔离。应按业务原子性边界划分批次。 |
