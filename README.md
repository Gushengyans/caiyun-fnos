# 云盘助手（caiyun）· 飞牛 fnOS / Docker（含 ARM64）部署 + 自建安全短信登录 + 通知面板

把中国移动云盘的「每日签到 / 做任务 / 领云朵 / 兑换」搬到 NAS 或 Linux 服务器上跑，附可视化通知设置面板、自建官方直连短信登录与多账号防关联补丁。

- 上游服务端：[3238614968/caiyun](https://github.com/3238614968/caiyun)（Go，MIT）
- 本项目做的是**部署、安全加固与运维层**：Docker 封装（兼容 `amd64` 与 `arm64`）、飞牛 FPK 打包、**自建官方直连短信登录（替代第三方中转）**、**多账号独立刷新设备 ID 补丁**、跨域白名单自动维护、跑批推送、连败任务自动下架、实时进度、通知设置面板

> 本仓库**不含**上游二进制与前端产物，也不含任何账号数据。`x86_64` 可用 `scripts/fetch-release.sh` 拉取上游 Release；`arm64`（甲骨文 ARM / 树莓派 / Apple Silicon）或想合入本地补丁，直接用 `scripts/build-arm64.sh` 从上游源码原生编译。

## 它解决什么问题

上游项目本身能跑，但在长期无人值守时有一堆实际问题，这里逐个补掉了：

| 问题 | 本项目的做法 |
| --- | --- |
| 原版「短信登录」把手机号、验证码与凭据发往第三方中转 `ydyp.apisky.cn` | 内置 **`sms-local/`** 容器直连中国移动官方（`mail.10086.cn` → `user-njs.yun.139.com`），免滑块、零第三方，同时在 compose 中双栈拉黑 `ydyp.apisky.cn` |
| 上游 Token 刷新写死全局同一设备 ID 与机型，多号易关联 | `patches/01-per-account-refresh-device.patch` 按手机号确定性派生独立 32 位设备 ID 与机型（含单测） |
| 上游 Release 仅提供 `amd64` 二进制，ARM 机器报 `exec format error` | `scripts/build-arm64.sh` 自动克隆上游、应用 `patches/*.patch`、跑单测并编出原生 `linux/arm64`（也支持 `amd64`） |
| 一次跑批 15–25 分钟，期间网页什么都不变，不知道是不是卡死 | `manage.sh watch` 实时进度（在跑哪个账号、最近动作、已用时）；跑完自动推送汇总 |
| 上游只要批内有一个任务失败，整个 operation 就标 `failed`，天天报错 | 推送改为解析 `task_logs` 的真实 成功/待办/失败 分布，并区分「待办」与「失败」 |
| 咪咕饭点/晚安这类时间窗任务每 20 分钟一轮，混进汇总就是刷屏 | 按任务类型过滤，默认不推送只含窗口任务的批次 |
| 上游活动下线后任务天天失败，白跑还刷日志 | 连续 N 天全失败且从未成功的任务自动下架，并推送说明 |
| 换了 IP / 用主机名访问，登录就报「跨域来源未被允许」 | 每次启动重算跨域白名单（所有网卡 IP + 主机名 + 80 端口形态 + 自定义域名，带安全网） |
| 日志无上限，跑一年能吃掉系统盘 | compose 统一 `json-file max-size=10m max-file=3` |
| 备份只有库没有密钥，恢复后账号全废 | 备份打成 tar（db + `.env`），恢复前自动快照 |
| 面板改不了通知设置 | `/notify/` 设置页（本仓库 `notify-admin/`），复用面板 admin 账号登录 |

## 快速开始

```bash
git clone https://github.com/Gushengyans/caiyun-fnos.git caiyun && cd caiyun

# 1. 拉取上游前端与数据库迁移产物（自动校验 SHA256）
./scripts/fetch-release.sh

# 1b. （ARM64 机器必做，或 x86_64 想启用多账号独立刷新设备补丁时执行）
# 自动拉取上游最新源码、套用 patches/*.patch、跑单测并编译对应架构的 backend/caiyun-linux
./scripts/build-arm64.sh master

# 2. 生成配置（把所有 CHANGE_ME 换成随机值，可用 openssl rand -hex 32）
cp .env.example .env

# 3. 起服务（含内置 sms-local 安全短信登录容器）
sudo ./manage.sh up
sudo ./manage.sh status
```

打开 `http://<NAS-IP>:8790`，用 `.env` 里的 `BOOTSTRAP_ADMIN_USERNAME` / `PASSWORD` 登录：
- **添加账号**：可直接点「短信登录」（已自动走内置 `sms-local` 直连中国移动官方，无需手抓 CK，不经过第三方中转），也支持「CK 登录」。
- **通知设置**：登录后直接在侧边栏点「通知设置」（或打开 `http://<NAS-IP>:8790/notify/`）。

## 自建官方直连短信登录（`sms-local/`）

上游默认将短信验证码登录指向第三方中转域名 `ydyp.apisky.cn`，存在凭据经手第三方和绕开本机出口 IP 的风险。本项目内置 `sms-local/` sidecar（`python:3.12-alpine` + `cryptography`，仅 128 MB 内存限额、不对外暴露端口）：

1. 全程直连中国移动官方接口：`mail.10086.cn`（会话 + RSA 加密发码 + 验码）→ `smsrebuild1.mail.10086.cn`（换 `artifact`）→ `user-njs.yun.139.com/user/thirdlogin`（AES-192-CBC 加密请求与双层解密），直接换回标准 `Basic` 凭据。
2. `docker-compose.yml` 已默认设置 `CAIYUN_SMS_API_BASE_URL=http://sms-local:8090`，并在 `backend-api` / `backend-worker` 中通过 `extra_hosts` 双栈屏蔽 `ydyp.apisky.cn`。

## ARM64 构建与多账号独立设备补丁

- 补丁位于 `patches/01-per-account-refresh-device.patch`：修改 `backend/internal/core/auth/app_refresh.go`，按账号手机号经 SHA-256 确定性派生独立的 32 位刷新设备 ID 与 Android 机型，并附单元测试 `TestAppRefreshDeviceInfoForPhone`。
- 日后上游发布新版本或安全修复时，只需执行：
  ```bash
  ./scripts/build-arm64.sh master   # 或指定 tag，如 v1.1.3
  sudo docker compose -p caiyun --env-file .env up -d --build backend-api backend-worker
  ```

## 兑换开关与日志静音小贴士

- **启用手动「立即兑换」**：上游默认 `exchange_immediate_enabled=false`（仅开 10:00/16:00 定时抢兑），可在面板设置里开启，或执行 SQL 将 `system_configs.exchange_immediate_enabled` 改为 `true`；首次使用请先在面板点一次「刷新商品库」。
- **消除 worker 每 15 秒 `record not found` 假报错**：上游初始化未写入 `exchange_enabled` / `exchange_monthly_enabled` / `exchange_monthly_time` 三行默认配置，可按需往 `system_configs` 补齐对应记录即可清零。
- **海外 VPS 部署提醒**：中国移动云盘与兑换接口对海外机房 IP 风控较严，若部署在海外云主机建议配合国内住宅出口透明网关（Fail-Closed 硬熔断）运行。

## 通知设置面板

| 分区 | 可配置 |
| --- | --- |
| 总开关 | 一键关掉所有推送（签到照常跑） |
| 推送渠道 | WxPusher / 自定义 Webhook / 不推送；AppToken 脱敏显示，留空即不修改 |
| 事件开关 | 跑批完成汇总 / 连败任务自动下架 / 异常告警 |
| 跑批参数 | 静默期秒数、回溯窗口、不推送的任务类型 |
| 自动下架 | 开关 + 连续失败天数（关闭后只做预演） |
| 最近记录 | 最近的推送/跳过日志，能看出「为什么没推」 |

保存即写 `notify.json`，下一轮定时任务自动生效，无需重启。

### 为什么是一个独立 sidecar

上游的 Go 二进制和前端 SPA 都是预编译产物，加页面就得 fork 上游。
所以设置页做成一个小容器（`notify-admin/`，python:3.12-alpine，只依赖标准库），
由 nginx 以 `/notify/` 反向代理进同一站点，用户看到的仍是同一个地址。

nginx 的 trust 脚本只写 `/tmp` 下的文件、不改 `conf.d/default.conf`，
因此可以用 compose 挂载自定义 nginx.conf，**不用重建前端镜像**。

### 侧边栏入口：就地展开，不跳页面

设置页通过 nginx `sub_filter` 在 `index.html` 末尾插 `nav-inject.js?v=N`，
由它在运行时往侧边栏追加「通知设置」菜单项（不 fork 前端 SPA）。

点它**不会跳转**：把面板原本的内容区临时隐藏，在它原来的位置就地展开设置面板
（`iframe` 装 `/notify/?embed=1`），侧边栏始终可见可点。
关闭 / `Esc` / 点其它菜单项 都会还原内容区，原页面状态不丢。

## 目录

```
bin/                运维脚本
  caiyun-env.sh       共享环境（路径解析 / docker / sql / push）
  caiyun-report.sh    跑批结束汇总推送（cron 每 5 分钟）
  caiyun-autotune.sh  连败任务自动下架（cron 每天 09:30）
  caiyun-watch.sh     实时进度
  caiyun-run.sh       走 API 立刻触发一轮
  caiyun-origins.sh   重算跨域白名单
  notify-config.py    notify.json 读写与默认值（唯一真相）
  notify_push.py      统一推送出口（WxPusher / Webhook）
sms-local/          自建中国移动官方直连短信登录 sidecar（零第三方中转）
notify-admin/       通知设置面板（sidecar）
patches/            上游源码增强补丁（多账号独立刷新设备 ID 等）
nginx/              nginx.conf + 受信代理脚本
backend/            后端镜像 Dockerfile + 迁移脚本
frontend/           前端镜像 Dockerfile（产物由 fetch-release.sh 下载）
fpk/                飞牛 FPK 打包层（manifest / cmd / config / wizard / ui）
scripts/            fetch-release.sh（拉产物）与 build-arm64.sh（源码打补丁编 arm64/amd64）
manage.sh           运维入口
```

## 飞牛中继 / 域名访问

后端校验跨域用的是**精确匹配**。内网用 IP 或主机名没问题，但走飞牛中继时
浏览器带的 Origin 是 `https://xxxxxxxx-0.<你的>.fnos.net` 这类子域，枚举不完。

处理方式：nginx 只把这一类域名归一化成白名单里的常量 `http://caiyun.internal`，
其它来源原样透传、继续受 `ALLOWED_ORIGINS` 约束。

- 自己的 DDNS/HTTPS 反代域名：写进 `allowed-origins.extra`，再 `manage.sh refresh-origins`
- 想让**任意**域名都能用：把 `nginx/nginx.conf` 中 `map $http_origin` 的 `default` 改成 `http://caiyun.internal`（不建议）

## 数据在哪

| 内容 | 位置 |
| --- | --- |
| 数据库 | docker 命名卷 `caiyun_mysql-data`（**不要 `compose down -v`**） |
| Redis | docker 命名卷 `caiyun_redis-data` |
| 全部密钥 | 仓库目录下的 `.env`（600，已 gitignore） |
| 通知配置 | 仓库目录下的 `notify.json`（600，已 gitignore，面板写入） |
| 推送/跳过日志 | `scripts.log` |
| 备份 | `backups/`（`manage.sh backup` 生成，含 `.env` 副本） |

迁移到新机器：`manage.sh backup` 拿到 tar → 在新机器恢复 `.env` → `manage.sh restore <tar>`。

## 常用命令

```bash
sudo ./manage.sh status            # 容器状态 + 访问地址
sudo ./manage.sh watch             # 跑批实时进度
sudo ./manage.sh logs [服务]       # 跟踪日志，默认 worker
sudo ./manage.sh run-now           # 立刻跑一轮
sudo ./manage.sh report --test     # 发一条推送测试
sudo ./manage.sh report            # 立刻汇总推送（不等静默期）
sudo ./manage.sh autotune          # 预演自动下架；加 --apply 才真下架
sudo ./manage.sh backup            # 备份库 + .env 到 backups/
sudo ./manage.sh restore --list    # 查看备份；restore <文件> 恢复
sudo ./manage.sh refresh-origins   # 重算跨域白名单并生效
sudo ./manage.sh install-cron      # 安装定时任务（推送 / 自动下架）
```

## 注意

- `DATA_ENCRYPTION_KEYS` 一旦丢失，库里已存账号的凭证就再也解不开。备份要连 `.env` 一起打包（`manage.sh backup` 已经这么做）。
- 别用 `docker compose down -v`，会连数据卷一起删。
- 跨域白名单是精确匹配；用域名/反代访问时，把地址写进 `allowed-origins.extra`。

## 许可

本仓库的部署、补丁与运维代码以 MIT 发布。上游服务端版权归 [3238614968/caiyun](https://github.com/3238614968/caiyun) 所有（MIT）；`sms-local` 官方短信登录协议参考 [yun139-sign-keeper](https://github.com/WoShiYiGeManHuaJia/yun139-sign-keeper)（MIT）。
