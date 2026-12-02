# 05 · 用 Python 实现可续读的订单列表

目标是实现一个按买家查订单的接口。调用方每次只取一页，也可能因为没有收到确认而重复提交同一笔写入。实验会让你看到，同一笔订单重发后仍是五行，同一条计数指令重发却多加了一次。

## 运行环境

在仓库根目录执行，先确认单节点实验的 `node1` 已就绪。宿主机使用 **64 位 CPython 3.11**，示例固定 Apache Python Driver 3.30.1。脚本连接本机 `127.0.0.1:9042`，自行创建 `review_driver`。每次生成新的买家 UUID，所以可以反复运行，不需要清表。[驱动发布包](https://pypi.org/project/cassandra-driver/3.30.1/) · [完整订单示例](../labs/05-driver/orders.py)

在 Windows PowerShell 中运行以下命令。

```powershell
docker compose exec -T node1 cqlsh -e "SELECT data_center FROM system.local;"
py -3.11 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r labs/05-driver/requirements.txt
.\.venv\Scripts\python.exe labs/05-driver/orders.py
```

在 Linux 或 macOS 中运行以下命令。

```bash
docker compose exec -T node1 cqlsh -e "SELECT data_center FROM system.local;"
python3.11 -m venv .venv
.venv/bin/python -m pip install -r labs/05-driver/requirements.txt
.venv/bin/python labs/05-driver/orders.py
```

第一条命令应返回 `dc1`。随后可以逐项核对脚本的输出。

```text
page [5, 4]
page [3, 2]
page [1]
upsert replay: 5 orders, original values and timestamps
unavailable: required=2 alive=1
counter replay: 2
PASS: session and cluster closed
```

## 1. 服务启动时连接，重复使用会话

驱动从联系地址发现集群拓扑。`Cluster` 管理节点信息，`Session` 复用连接执行 CQL。把两者的生命周期放在服务进程一级，请求处理函数接收已有的 `session`。示例只调用一次 `connect()`，先查询 `system.local` 核对数据中心，再用同一会话建表、写单和翻页。退出 `with Cluster(...)` 后的断言检查会话和集群均已关闭。单节点实验中，联系地址就是本机映射的端口。[Apache 驱动入门](https://github.com/apache/cassandra-python-driver/blob/3.30.1/docs/getting_started.rst)

## 2. 预编译固定的查询，用原始值绑定参数

`write_orders()` 只对插入语句调用一次 `prepare()`。问号占据数据值的位置，买家 UUID、订单号、备注和微秒写时间戳依次绑定。将带单引号的原始字符串 `"O'Connor"` 直接交给驱动。分页查询会读回每条备注并断言它与输入完全一致。表名和列名应预先确定，多个请求可以复用同一查询模板。[Apache 驱动的预编译与参数绑定](https://github.com/apache/cassandra-python-driver/blob/3.30.1/docs/getting_started.rst#prepared-statements)

```python
insert = session.prepare("""
    INSERT INTO review_driver.orders_by_buyer (buyer_id, order_no, note)
    VALUES (?, ?, ?) USING TIMESTAMP ?
""")
command = insert.bind((buyer_id, 5, "O'Connor", version_us))
session.execute(command)
```

## 3. 让一次接口调用只消费一页

表的分区键是 `buyer_id`，分区内按 `order_no DESC` 排列。`read_pages()` 设置 `fetch_size = 2`，每轮只取 `current_rows`，再把响应中的 `paging_state` 交给下一轮的同一条绑定查询。最后一页的状态是 `None`。驱动对整个结果集的常规迭代会自动拉取后续页，所以在实现只返回一页的 HTTP 接口时，应单独读取当前页。[Apache 驱动分页指南](https://github.com/apache/cassandra-python-driver/blob/3.30.1/docs/query_paging.rst)

```python
result = session.execute(request, paging_state=cursor)
items = [row.order_no for row in result.current_rows]
next_cursor = result.paging_state
```

**自己改一次。** 把 `fetch_size` 从 2 改成 3 再运行，预期页内容变成 `[5, 4, 3]` 和 `[2, 1]`，总行数仍是 5。在后端对外提供翻页时，把续页状态连同买家身份、查询条件一起保存在服务端，通过短令牌取回。每次续读重新校验调用权限。示例中的五行在分页期间保持不变，多次分页请求之间有并发写入时，不具备同一时点的快照语义。[Apache 驱动分页指南](https://github.com/apache/cassandra-python-driver/blob/3.30.1/docs/query_paging.rst#resume-paged-results)

## 4. 区分副本不足、客户端超时和服务端写超时

订单脚本的默认执行配置使用 `LOCAL_ONE`、10 秒客户端请求超时和 `FallthroughRetryPolicy`，后者把读写超时和副本不足等错误交还应用。建表单独给 60 秒。脚本在读取五行后，把同一查询的级别调成 `TWO`。实验 keyspace 在 `dc1` 只有一个副本，协调节点能当即报告 `Unavailable`。断言检查要求数为 2、存活副本数为 1。[执行配置](https://github.com/apache/cassandra-python-driver/blob/3.30.1/docs/execution_profiles.rst) · [重试策略](https://github.com/apache/cassandra-python-driver/blob/3.30.1/cassandra/policies.py)

**实测客户端等待到期。** 在本章的单节点 Compose 环境中运行下列命令。脚本先建立连接，短暂暂停 `node1`，通过原连接读取 `system.local` 并设置 1 秒期限，然后在 `finally` 中恢复节点。暂停期间，同一节点上的其他练习也会短暂停顿。[完整超时示例](../labs/05-driver/timeout.py)

```powershell
.\.venv\Scripts\python.exe labs/05-driver/timeout.py
```

Linux 或 macOS 使用 `.venv/bin/python labs/05-driver/timeout.py`。预期先出现 `client deadline: OperationTimedOut`，随后出现 `PASS: node1 replied after unpause`。若实验进程被外部强制终止，可执行 `docker compose unpause node1` 恢复。

| 信号 | 调用方知道什么 | 本章如何观察或处理 |
| --- | --- | --- |
| `Unavailable` | 协调节点判定存活副本不足以满足本次一致性级别 | `TWO` 读取立即返回副本数，检查实际 RF 和节点状态 |
| `OperationTimedOut` | 客户端在期限内没有拿到结果 | 暂停节点，一秒后捕获驱动异常。对写操作不能据此推断是否落库 |
| `WriteTimeout` | 协调节点在服务端写期限内没有收齐要求的确认 | 与客户端到期来源不同。写入可能已生效。下面用确定的两次发送复现盲目重试可能产生的业务结果 |

错误类型及附带字段可在驱动源码中对照。[Apache 驱动异常定义](https://github.com/apache/cassandra-python-driver/blob/3.30.1/cassandra/__init__.py)

## 5. 没收到写确认，能否重发取决于操作

假设第五笔订单已写入，但确认在返回途中丢失。订单脚本直接对同一个绑定语句执行两次，固定第一次请求的主键、备注和写时间戳，并且没有 TTL。这使实验无需依赖随机网络故障。读回仍只有订单 1 至 5，且 `writetime(note)` 等于原时间戳。保留首次写时间戳还能避免延迟重放取得一个更晚的时间戳、覆盖随后写入的新版本。[CQL 数据写入](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/dml.html)

现在看 `replay_increment()`。它给同一买家的计数器连续执行两次 `SET orders = orders + 1`，把重试也算入了结果。尽管每次使用完全相同的参数，读数仍是 2。如果业务要求一笔付款只能记一次，应用需要能持久辨认同一业务请求，并处理结果未知的状态。仅仅设置超时或开启驱动重试无法提供这个保证。[Cassandra 计数器](https://cassandra.apache.org/doc/5.0.9/cassandra/developing/cql/counter-column.html)

## 合上笔记自测

| 问题 | 核对答案 |
| --- | --- |
| 5 行结果设 `fetch_size=2`，第一次 HTTP 响应只想给 2 行，该返回哪个属性？ | 取 `current_rows`，保存 `paging_state`。常规结果集迭代会继续拉取。 |
| 买家备注含单引号，应该先手动转义吗？ | 直接向 prepared statement 绑定原始字符串，并用读回值核对。 |
| RF=1 时，把客户端等待时间延长能让 `TWO` 成功吗？ | 不能。即使当前唯一的副本健康，也只有 1 个确认来源。 |
| 接口超时后重新生成订单号再插入有什么后果？ | 主键变化后会命中另一行，原写入若已成功，就可能留下两笔订单。 |
| 看到 `counter replay: 2`，能还原有几次独立下单吗？ | 不能。计数器只保存累加结果。本例的一次业务意图对应两次执行。 |
