本目录包含现有 Docker 部署方案。部署控制端可从项目根目录运行 `sudo bash deploy.sh` 选择 Docker 方案，或进入本目录运行 `sudo bash init.sh`。Docker 部署文件在各节点统一放置于 `/root/db/docker`。

以下相对路径命令均假设当前工作目录为项目的 `docker/` 目录。

在已经运行着 `mssql-1(主) + mssql-2(从, SYNC)` 的基础上，**在线扩容加入 `mssql-3(从, ASYNC)` 并同步用户授权**，按以下 **4 个阶段** 执行。

---

### 阶段一：准备新节点 `mssql-3` 的基础环境与容器部署

1. **配置免密与挂载目录**：
   * 给 `mssql-3` 配置好 SSH 免密登录、挂载 `/data` 和 `/nas`。
   * **注意**：如果后面还要把 `MGActivity`、`MGLog` 同步到 `mssql-3`，**`mssql-3` 也必须挂载 `/log` 目录**（容器内路径一致），否则自动种子初始化（Automatic Seeding）会因找不到 `/log` 路径而失败。
2. **更新节点列表与 `/etc/hosts`**：
   * 在已完成初始化的部署目录运行 `./init.sh`，选择 `[1] 登记一个新的副本节点`，输入 `mssql-3` 的内网 IP 并确认。脚本会自动编号并追加 `mssql-3` 到 `servers1.txt`、`hosts.txt`、`init.txt` 和 `servers2.txt`，并同步 hosts 映射到现有节点和新节点。
   * 按提示确保新节点已配置 SSH 免密，并已挂载所需磁盘。扩容登记仅维护主机名和节点清单，不会自动安装 Docker、加入 Swarm 或部署 SQL Server。
   * 确保 **3 台机器的 `/etc/hosts` 都包含彼此的 `mssql-1/2/3` 解析**，并按下文完成 Docker/Swarm 准备。
   * **关键一步：将 `mssql-3` 加入 Docker Swarm 集群**（用主节点 `/root/db/docker/docker-swarm-token.log` 里的 `docker swarm join ...` 命令在 `mssql-3` 上执行），确保它能接入 `mnt` overlay 网络，且 **1433 和 5022 端口** 三台节点互通。
3. **确认菜单节点清单**：
   * 确认 `./servers/servers1.txt` 中已有 `mssql-1`、`mssql-2`、`mssql-3`（给 `[0] 部署 MSSQL` 用），`./servers/servers2.txt` 中有待添加的 `mssql-3`（给 `[2] 添加副本` 用）。
   * 副本加入 SQL 执行成功后，菜单只会从 `servers2.txt` 移除该节点，不会清空其他待添加节点；后续 AG 验证失败会提示检查状态，不会把已加入的节点重新放回待添加列表。
4. **在 `mssql-3` 上部署 MSSQL 容器**：
   * 运行 `menu.sh` $\rightarrow$ 选 **`[0] 部署 MSSQL`** $\rightarrow$ **只输入 `mssql-3` 对应的编号（`2`）**，单独把 `mssql-3` 容器拉起来（不会影响正在运行的 `mssql-1` 和 `mssql-2`）。

---

### 阶段二：将 `mssql-3` 以 `ASYNC` 模式加入现有 AG1

1. 运行 `menu.sh` $\rightarrow$ 选 **`[2] 添加副本`**（调用 `add_replica`）：
   * **AG 组名**：输入你现有的 AG 名（例如 `ClusterAG`）。
   * **新副本节点编号**：选择刚刚写入 `servers2.txt` 的 **`mssql-3`**（编号 `0`）。
   * **同步模式**：输入 **`2`**（`ASYNCHRONOUS_COMMIT`）。
2. **脚本背后会自动帮你完成**：
   * 在 `mssql-1`（主节点）上执行 `add_new_replica_demo.sql`，把 `mssql-3` 注册为异步从副本；
   * 自动把 `mssql-1` 的 AG 证书拷贝到 `mssql-3` 容器内并修正权限；
   * 在 `mssql-3` 上执行 `replica_add_ag_demo.sql` 加入 AG1，并运行 `verify.sql` 验证状态。
3. **数据同步说明**：
   * 如果你的 `add_new_replica_demo.sql` 中配置了 `SEEDING_MODE = AUTOMATIC`，加入后 SQL Server 会自动把 AG1 里的 5 个库从 `mssql-1` 异步同步到 `mssql-3`；
   * 如果是 `MANUAL`，则需要在 `mssql-3` 上先以 `WITH NORECOVERY` 还原一次全备+日志备，再加入同步。

---

### 阶段三：（如果同步 `MGActivity`/`MGLog`）创建 AG2（`mssql-2` 主 $\rightarrow$ `mssql-3` 从）

如果你还要按**方式 1**把 `NON_AG_DBS` 也异步同步到 `mssql-3`：
1. 运行 `menu.sh` $\rightarrow$ 选 **`[1] 创建 AG 组`**：
   * **AG 名**：起一个区分度高的名字，比如 **`LogAG`**（⚠️ **不要叫 `ClusterAG2`**，见下方避坑点 2）。
   * **主副本**：选 `mssql-2`；**从副本**：选 `mssql-3`；**同步模式**：选 `2`（`ASYNC`）。
2. 运行 `menu.sh` $\rightarrow$ 选 **`[3] 加入 AG 组 (DB加入)`**：
   * 输入 `LogAG`，勾选 `MGActivity` 和 `MGLog` 加入。

> **⚠️ 建 AG2 前的一个重要排查点**：
> 检查一下你的 `./sql/create_ag_demo.sql` 和 `./sql/replica_add_ag_demo.sql`。因为 `mssql-2` 和 `mssql-3` 此时已经加入了 AG1，实例上的 `MASTER KEY` 和 `Hadr_endpoint`（5022 端口镜像端点）**已经存在**。
> 如果模板 SQL 里没有对 `CREATE MASTER KEY` 和 `CREATE ENDPOINT` 做 `IF NOT EXISTS` 判断，直接建 AG2 可能会报“端点已存在”的错误。如果遇到，把这两个模板 SQL 改成幂等判断（或贴给我帮你改一下）就能顺利通过。

---

### 阶段四：更新用户授权同步（零停机、无副作用）

新节点加入 AG 后，用户权限的同步原理非常简单：
* **库级用户与角色**（`web`、`game`、`readweb` 在各库里的 `db_owner`/`db_datareader` 等权限）：**无需手动操作**！它们已经在 `mssql-1` 和 `mssql-2` 的数据库里了，随着 AG1 / AG2 的数据同步，会自动完整复制到 `mssql-3`。
* **实例级登录名（Login + SID）**：`master` 库不会随 AG 同步，所以我们只需要给 `mssql-3` 补上**同密码、同 16 字节 `SID`** 的 Login 即可（**在加入 AG 之前或之后执行都可以**）。

**具体操作步骤**：
1. 确认 `val.sh` 的 `ASYNC_SECONDARY_NODES` 包含 `mssql-3,1433`。
2. 确认 `auth_sync_user.sh` 使用支持 `LOGIN_ONLY` 角色的版本。
3. 运行 `menu.sh` $\rightarrow$ 选 **`[9] 创建用户`** $\rightarrow$ 选 **`[1] 一键创建并授权用户`**：
   * `[阶段 1]` 跑 `mssql-1`：因为 SQL 里都有 `IF SUSER_ID IS NULL` 和 `IF NOT EXISTS`，已存在的账号会直接跳过，**对线上业务零影响**。
   * `[阶段 2]` 跑 `mssql-2`：同上，已存在的账号直接跳过，安全幂等。
   * `[阶段 3]` 跑 `mssql-3`（`LOGIN_ONLY`）：只创建 `web`、`game`、`readweb` 三个带相同 `SID` 的 Login，**完全不碰只读从库**，不报错。
4. 执行完后，`mssql-3` 上的 Login 会通过 `SID` 自动与同步过来的数据库用户无缝绑定，既可以直接连 `mssql-3` 只读查询（如果开启了可读从副本），将来发生切换也不会出现孤立用户。

---
