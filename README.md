# Aliyun Guard：阿里云 CDT 流量保活、自动止损与账单通知

![Linux](https://img.shields.io/badge/OS-Linux-1793d1?logo=linux&logoColor=white)
![Python](https://img.shields.io/badge/Python-3.8%2B-3776ab?logo=python&logoColor=white)
![Version](https://img.shields.io/badge/version-v1.8.6-2ea44f)
![Alibaba Cloud](https://img.shields.io/badge/Alibaba%20Cloud-China%20%26%20International-ff6a00)
![Init](https://img.shields.io/badge/Init-systemd%20%7C%20OpenRC%20%7C%20cron-4c566a)
![Telegram](https://img.shields.io/badge/Telegram-Notify%20%26%20Control-26a5e4?logo=telegram&logoColor=white)

Aliyun Guard 是一个面向阿里云 ECS 的网页、终端与 Telegram 守护工具，在按实例保活之外还提供一套多账号流量调度层：把多台按流量计费的实例编成 IP 池，按分组规则把域名自动指向当前最划算的一台，并通过 Cloudflare DDNS 落地。它定时查询账号当月 CDT 公网流量、ECS 状态和当前实例税前账单，在计划运行时段且流量安全时确保实例运行，达到阈值或进入计划关机时段后自动关机，并在每轮检测结束后发送 Telegram 汇总。

本项目参考了 [10000ge10000/aliyun_monitor](https://github.com/10000ge10000/aliyun_monitor) 的核心思路，并借鉴 [wang4386/CDT-Monitor](https://github.com/wang4386/CDT-Monitor) 的按实例每日开关机面板设计。项目针对实际部署中遇到的安装兼容、通知缺失、账单 Endpoint 混用、错误来源不清晰和更新困难等问题进行了独立重写。

## 目录

- [核心能力](#核心能力)
- [系统架构](#系统架构)
- [保活逻辑](#保活逻辑)
- [流量调度（分组 / DDNS / 换 EIP）](#流量调度分组--ddns--换-eip)
- [终端管理面板](#终端管理面板)
- [网页控制面板](#网页控制面板)
- [配置与权限](#配置与权限)
- [安装与部署](#安装与部署)
- [常用命令](#常用命令)
- [备份、看门狗与自动发现](#备份看门狗与自动发现)
- [故障排查](#故障排查)
- [开发与验证](#开发与验证)

## 核心能力

Aliyun Guard 将能力分成四组，便于按需启用：

- **流量与 ECS**：CDT 阈值止损、低流量自动恢复、月初重置补检、每日开关机计划、普通/节省停机模式选择、多账号/多地域/多实例、独立日志与 ECS 自动发现。
- **管理入口**：响应式网页控制台、交互式终端面板、演练检测、手动开关机、日志、服务管理与 GitHub 更新。
- **通知网络**：Telegram 每轮汇总、事件/错误通知模式、直连与 SOCKS5/HTTP/HTTPS/API 反代、多协议节点、订阅刷新、管理员 Bot 单消息控制与危险操作确认。
- **备份运维**：AES-256-GCM 加密备份、恢复预览、程序快照回滚、AWS S3/R2/MinIO 异地备份、watchdog 失联自愈、并发保护与凭据脱敏。
- **流量调度**：多账号 IP 池、分组隔离、定时/负载均衡/动态三种切换模式、阈值踢出与 2% 恢复回滞、Cloudflare DDNS、一键更换 EIP（自动回滚）、每日报告。

项目支持中国站与国际站 BSS 账单、systemd/OpenRC/cron 调度和 Docker Compose 部署；配置文件权限固定为 `600`，网页 API 不回传敏感凭据。

## 系统架构

```mermaid
flowchart LR
    Scheduler[systemd / OpenRC / cron] --> Guard[Aliyun Guard 调度器]
    Web[网页控制台] --> Guard
    CLI[终端管理面板] --> Guard
    Bot[Telegram Bot 控制] --> Guard
    Guard --> CDT[阿里云 CDT API]
    Guard --> ECS[阿里云 ECS API]
    Guard --> BSS[阿里云 BSS API]
    Guard --> Decision{流量、计划与实例状态决策}
    Decision --> Action[启动 / 停止 / 保持 ECS]
    Decision --> State[(状态、历史与独立日志)]
    State --> Web
    Decision --> Notify[Telegram 汇总通知]
    Guard --> Backup[本地加密备份 / AWS S3]
```

### 功能矩阵

| 功能区域 | 网页 | 终端 | Telegram Bot | 自动执行 |
|---|:---:|:---:|:---:|:---:|
| CDT 流量、阈值与趋势 | ✅ | ✅ | ✅ | ✅ |
| 月度额度重置倒计时 | ✅ | — | — | ✅ 月初补检 |
| ECS 开关机与每日计划 | ✅ | ✅ | ✅ | ✅ |
| 停机模式（普通/节省） | ✅ | ✅ | — | ✅ 自动关机 |
| BSS 账单与缓存刷新 | ✅ | ✅ | 状态查看 | ✅ |
| 多节点 Telegram 连接 | ✅ | ✅ | — | ✅ 自动刷新 |
| 加密备份、恢复与回滚 | ✅ | ✅ | — | ✅ 可选 S3 |
| GitHub 检查更新 | ✅ | ✅ | — | ✅ 启动检查 |

## 保活逻辑

每个未暂停的实例会依次执行以下只读查询：

1. `ListCdtInternetTraffic`：查询 AccessKey 所属账号当月 CDT 总流量。
2. `DescribeInstances`：查询目标 Region 中指定 ECS 的状态。
3. `DescribeInstanceBill`：查询当前月份、当前 ECS 实例的税前账单。

查询完成后按以下规则决策：

| CDT 流量 | ECS 状态 | 自动操作 |
|---|---|---|
| 低于阈值 | `Running` | 保持运行 |
| 低于阈值 | `Stopped` | 调用 `StartInstance` 并等待状态确认 |
| 达到或超过阈值 | `Running` | 调用 `StopInstance` 并等待状态确认 |
| 达到或超过阈值 | `Stopped` | 保持关机 |
| 任意 | `Starting` / `Stopping` | 本轮不重复操作 |

启用每日计划后，计划时段会进一步约束上述保活规则：

- 处于计划关机时段时，实例会保持关机；即使 CDT 或 BSS 临时查询失败，只要 ECS 状态可读取，计划关机仍会执行。
- 进入计划运行时段时，只有 CDT 流量低于阈值才允许开机；流量达到阈值时保持关机。
- 后台每分钟轻量检查一次计划边界，完整 CDT、ECS、BSS 查询仍按“检测间隔”执行。
- 服务在计划边界暂时离线时，恢复后会比较当前目标时段并补偿执行，不要求刚好在整分钟在线。

> 自动关机（流量达到阈值或进入计划关机时段）会按实例配置的停机模式调用 `StopInstance`。停机模式支持 `KeepCharging`（普通停机，默认）与 `StopCharging`（节省停机）；实例可单独设置，未设置时跟随全局默认，手动、定时与 Telegram Bot 关机使用同一模式。详见下文“停机模式”。

### CDT 月度额度重置

CDT 公网流量按北京时间自然月累计。网页实例卡片会显示距离下月 1 日 `00:00 (UTC+8)` 的剩余时间；跨入新月份后，调度器会额外执行一次完整检测，以便尽快读取归零后的流量并恢复符合条件的实例。

```mermaid
sequenceDiagram
    participant S as 调度器
    participant T as 月度状态
    participant A as 阿里云 API
    participant E as ECS
    S->>T: 比较当前 UTC+8 月份与 cdt_month_checked
    alt 已进入新月份
        S->>A: 执行一次 CDT / ECS / BSS 检测
        A-->>S: 返回新自然月流量与实例状态
        S->>E: 按阈值与每日计划决定启动、停止或保持
        S->>T: 写入本月月份键，防止重复触发
    else 仍在同一月份
        S-->>S: 保持原检测间隔，不增加 API 请求
    end
```

- 月初补检与恰好到期的常规检测或计划动作合并为同一轮，不会重复调用 API。
- 服务在月初离线时，恢复后的首次调度会识别跨月并补检，不要求在 `00:00` 在线。
- 老版本状态仅在能确认上次有效检测属于上个月时补检，避免升级后在月中误触发。
- 检测成功后持久化当前月份，服务重启不会导致同月重复补检。

> CDT 返回的是账号级总流量，不是单台 ECS 的独立流量。同一 AccessKey 下配置多台实例时，它们读取到相同流量，但可以设置不同关机阈值。同一轮检测中，使用相同 AccessKey ID 和 AccessKey Secret 的实例只会请求一次 CDT API，查询结果或错误会在该账号的实例间复用；不同凭据不会合并。

> ECS 状态会按 AccessKey 凭据和 Region 分组，每次 `DescribeInstances` 最多查询 100 台实例。批次中存在无效实例时会自动拆分定位，不会让单个坏配置拖累同组的其他实例；开关机后的状态确认仍使用单实例查询。

> BSS 账单查询完全独立，默认成功结果缓存 3600 秒。即使出现 `NoPermission`、`InvalidAccessKeyId.NotFound` 或 Endpoint 错误，CDT 与 ECS 查询成功后仍会继续执行保活决策，并把账单错误写入 Telegram 汇总。缓存刷新失败时会继续展示最近一次成功金额、数据时间和刷新错误，并在不超过 15 分钟后重试。

```mermaid
flowchart TD
    A[开始检测] --> B{实例已暂停?}
    B -- 是 --> Z[跳过本轮]
    B -- 否 --> C[查询 CDT / ECS / BSS]
    C --> D{处于计划关机时段?}
    D -- 是 --> E{ECS 正在运行?}
    E -- 是 --> F[停止 ECS]
    E -- 否 --> Z2[保持关机]
    D -- 否 --> G{CDT 达到阈值?}
    G -- 是 --> H{ECS 正在运行?}
    H -- 是 --> I[停止 ECS]
    H -- 否 --> Z3[保持关机]
    G -- 否 --> J{ECS 已关机?}
    J -- 是 --> K[启动 ECS并确认状态]
    J -- 否 --> L[保持运行]
    F --> M[写入状态、日志并发送汇总]
    I --> M
    Z2 --> M
    Z3 --> M
    K --> M
    L --> M
    Z --> M
```

## 流量调度（分组 / DDNS / 换 EIP）

这一层解决的问题是：多台按流量计费（CDT）的实例共享同一份月度额度，域名只该指向当前最划算的那一台。它与上面的按实例保活互不干扰，可以只启用其中一层。

### 数据模型

| 概念 | 说明 |
|---|---|
| 账号实例（accounts） | 一台 ECS 加一组 AccessKey。同一 AccessKey 下多台实例读取同一份 CDT 流量 |
| 分组（groups） | 1 个分组 = 1 个 IP 池 + 最多 1 个域名；分组可单独设置切换模式与阈值，留空则跟随全局 |
| 域名（domains） | Cloudflare Zone 下的一条记录；按优先级参与分配，记录当前指向的实例与 IP |
| 调度状态（state.cdt） | 已踢出实例、每组固定切换已执行日期、间隔锚点、上次日报日期 |

### 分配与踢出规则

- 可分配：参与 DDNS、流量已知、使用率低于保护阈值、状态为 Running/Stopped/Starting/Pending、并且在每日开机窗口内。
- 排序：使用率升序；使用率未知排在最后；同率按优先级、再按实例 ID。
- 踢出：使用率首次 ≥ 保护阈值即踢出；已踢出的实例只有回落到「阈值 − 2%」以下才恢复，避免在阈值边界反复横跳。
- 池空：整组没有可分配实例时，域名切到 `fallback_address`，并推送一次「备用地址已启用」。
- 分组暂停：域名指向 `0.0.0.0`，组内实例不再参与分配。

### 三种切换模式

| 模式 | 触发条件 | 行为 |
|---|---|---|
| `time` 定时轮巡 | `time_switch_mode` 为 `interval` 时按间隔到点；为 `fixed_time`/`auto` 时每天固定时刻执行一次 | 不看差值，到点就把域名切到池内用量最低的一台 |
| `load_balance` 负载均衡 | 当前实例与目标实例的用量差 ≥ `switch_diff_pct`（或 `switch_diff_gb`） | 差值达标才切换；目标已停机且差值逼近阈值（1% / 1 GB）时提前开机 |
| `dynamic` 动态 | 每 `dynamic_interval_minutes`（最少 30）分钟 | 定时切到剩余流量最多的一台 |
| `both` | 全局模式，同时启用定时与差值判断 | 分组不能设 `both`，只能 time/load_balance/dynamic |

### 执行顺序

一轮调度的动作严格按 `start → dns → stop` 执行：先拉起待切换的实例，再改 DNS，最后才停掉被替换的旧实例。单个动作失败只记入失败列表，不中断整轮。

超阈值时按 `exclusion_action` 决定后续：`none`（默认）只踢出、不停机，用量回落后自动恢复；`stop` 普通停机；`stop_charging` 节省停机。切换发生后旧实例按 `idle_action` 决定是否停机。

### Cloudflare DDNS

- 只用 API Token（Bearer），Zone 名留空时自动从域名推导（`a.example.com` → `example.com`）。
- 先按缓存里的 Zone ID / Record ID 精确读取；缓存失效时回落到 `name + type` 查询。
- IP 未变化时不发送任何写请求；写后回读校验，内容不一致记为失败。
- 同名同类型存在多条记录时不自动改写，返回 `conflict` 交由人工整理。

### 一键更换 EIP

只支持 ECS（`i-` 开头），轻量服务器没有 EIP。流程与失败回滚：

1. 申请新 EIP（带宽按 5000 → 2000 → 1000 → 200 依次降级，只在 `SaleValidate` 时降档）
2. 解绑旧 EIP 并轮询确认解绑生效
3. 绑定新 EIP
4. 带宽与旧 EIP 保持一致
5. 刷新实例公网 IP，校验确实变成新 IP
6. 把当前指向该实例的域名切到新 IP，并回读确认
7. 旧 EIP 移出共享带宽包、新 EIP 加入同一个包（DNS 已切走后，失败只告警）
8. 释放旧 EIP（失败只告警）

第 2 – 6 步任一失败都会回滚：解绑并释放新 EIP，旧 EIP 若已解绑则重新绑回，通知里写明当前实际状态。

### 每日报告

报告标题为 `[站点名每日报告]`，每个账号一块，含名称、状态、掩码 IP（`A.B.*.*`）、流量与占比、账单、余额、评价。单条消息最多 5 个账号、4000 字符，超出拆分为「（第 x/y 部分）」。发送时间由 `daily_report_time` 控制，同一天只发一次；未配置 Bot Token / Chat ID 时跳过，避免每轮重复告警。

### 使用位置

- 网页：左侧导航「流量调度」，包含调度规则、账号实例、分组、域名四块，支持演练调度、立即调度、刷新数据、同步 DNS、发送日报、换 EIP。
- 终端：`aliyun-guard` 第 22 项。
- Telegram：`/cdt` 总览、`/domains` 域名、`/groups` 分组、`/eip` 换 EIP，主菜单有对应按钮。

### 所需权限

同一 AccessKey 需要：

- `ecs:DescribeInstances`、`ecs:StartInstance`、`ecs:StopInstance`
- `cdt:ListCdtInternetTraffic`
- `vpc:DescribeEipAddresses`、`vpc:AllocateEipAddress`、`vpc:AssociateEipAddress`、`vpc:UnassociateEipAddress`、`vpc:ModifyEipAddressAttribute`、`vpc:ReleaseEipAddress`（只在换 EIP 时需要）
- `bss:DescribeInstanceBill` 或 `bss:QueryBillOverview`、`bss:QueryAccountBalance`（可选，用于账单列）
- Cloudflare API Token 需要目标 Zone 的 `DNS:Edit`

## 终端管理面板

安装完成后不会自动打开配置或管理界面。请返回命令行，手动输入完整命令 `aliyun-guard`，或输入快捷命令 `ag`。首次打开会先进入配置向导，配置成功后再显示管理面板：

<div align="center">
  <img src="docs/images/management-menu.png" width="520" alt="Aliyun Guard 管理面板" />
</div>

管理面板包含：

```text
 1) 查看运行状态
 2) 立即执行一轮检测
 3) 演练一轮（不执行开关机）
 4) 测试 Telegram 通知
 5) Telegram 连接与 Bot 控制
 6) 查看监控实例
 7) 添加监控实例
 8) 编辑监控实例
 9) 定时开关机设置
10) 网页控制面板
11) 暂停/恢复监控实例
12) 删除监控实例
13) 修改全局设置
14) 查看最近日志
15) 重启后台服务
16) 更新 GitHub 版本  [有新版本]  # 仅发现更新时显示提示
17) 备份、恢复与版本回滚
18) 自动发现并批量导入 ECS
19) 退出
20) AWS S3 自动备份
21) 重置网页登录密码
22) CDT 流量调度（分组 / DDNS / EIP）
```

面板标题始终显示当前版本号，例如 `阿里云保活与通知 v1.8.6 - 管理面板`。发现更新时，标题下方和第 16 项会显示黄色的新版本提示；启动检查超时或 GitHub 暂时不可用不会阻塞其他管理操作，也不会自动安装更新。设置 `NO_COLOR=1` 或将输出重定向到文件时，提示会自动退回纯文本。

## Telegram Bot 控制

Bot 控制默认开启，仅接受授权管理员与机器人的私聊。未单独配置管理员名单时，正数的私聊 `chat_id` 会自动作为管理员用户 ID；群组 `chat_id` 为负数，必须在终端第 5 项或网页 Telegram 页面填写管理员用户 ID。支持多个管理员，使用逗号分隔。

| 命令 | 功能 |
|---|---|
| `/start`、`/help` | 显示按钮控制菜单 |
| `/status` | 查看最近检测时间、结果和检测次数 |
| `/instances` | 查看实例状态、流量、阈值和暂停状态 |
| `/check` | 立即执行一轮真实检测，确认后可能按规则开关机 |
| `/poweron <序号或实例ID>` | 请求单机开机 |
| `/poweroff <序号或实例ID>` | 请求单机关机 |
| `/schedule [序号或实例ID]` | 查看和管理实例的每日开关机计划 |
| `/cdt` | CDT 流量调度总览：模式、额度、池内实例、分组 |
| `/domains` | 域名与 Cloudflare DDNS 状态 |
| `/groups` | 分组与切换模式 |
| `/eip` | 选择实例更换 EIP |

发送 `/start` 后会创建一条控制面板消息。点击状态、实例、检测、开关机或定时计划时，Bot 会编辑这条原消息的文字和按钮，不再为每次点击发送新消息；各页面均提供刷新、返回实例列表或返回主菜单按钮。手动输入新的命令时会创建新的 Bot 回复，之后该回复继续作为当前单消息面板。

“定时计划”可按实例查看服务器时间、启用状态、每日开关机时间、当前计划目标和下一动作。修改时间时发送两个 `HH:MM` 值，例如 `08:30 23:15`；输入 5 分钟后失效。启用或关闭计划需要按钮确认，修改时间不会擅自改变原有启用状态。

安全规则：

- `/check` 和关机操作需要一次按钮确认；确认按钮 90 秒后失效，且只能由发起该操作的管理员使用。
- 实例当前为 `Stopped` 时，开机必须连续确认两次。第二次确认前会重新读取 ECS 状态和 CDT 流量。
- 流量达到阈值时，第二次确认会明确显示当前流量；继续强制开机会自动暂停该实例监控，避免下一轮立刻再次关机。
- 若第二次确认前流量从安全值升至阈值，开机会被拒绝，必须重新发起并确认阈值覆盖。
- 计划关机时段和现有安全限制仍然生效；未经授权的用户及群组命令不会执行。
- 服务首次启用、重新启用或更换 Token 时会丢弃此前积压的更新，避免历史命令在恢复后执行。

Bot 使用 Telegram `getUpdates` 长轮询，同一个 Token 不应再由其他控制程序或 Webhook 同时消费。

每个工作线程会复用当前 Telegram 连接方式对应的 HTTP Session，减少重复 TCP/TLS 握手；切换直连、代理、节点或 API Endpoint 时会自动关闭旧连接并创建新 Session。Bot 轮询线程退出时也会主动关闭连接。

## 网页控制面板

<div align="center">
  <img src="docs/images/web-dashboard.png" width="900" alt="Aliyun Guard 网页控制面板桌面视图" />
  <br />
  <img src="docs/images/web-dashboard-mobile.png" width="375" alt="Aliyun Guard 网页控制面板移动视图" />
</div>

网页面板包含六个独立视图：

- **流量调度**：调度规则与 Cloudflare Token、账号实例、分组、域名；支持演练/立即调度、刷新数据、同步 DNS、发送日报、换 EIP。
- **实例**：查看 CDT 趋势、ECS、BSS 账单、每日计划和下一动作；每张实例卡右上角都有独立单机设置入口，集中执行开关机、计划、暂停恢复、编辑、校验、查看独立日志和删除。
- **Telegram**：修改 Bot Token、Chat ID、Bot 控制开关和管理员名单；测试当前通知；配置直连、SOCKS5、HTTP/HTTPS、节点链接或 API 反代；添加、测试、选用和删除多个节点。
- **日志**：在系统总日志与各实例独立日志之间切换，可直接启用或停用所选实例日志。
- **设置**：修改全部检测参数、通知模式、IPv4 策略、网页用户名、密码、监听地址和端口。
- **系统**：查看调度后端、本机 IP、访问地址和版本，重启后台服务，并检查或安装 GitHub 新版本。

### 外观与主题

网页面板右上角的调色板按钮可切换三组互相独立的设置，选择保存在浏览器本地，刷新后保持：

| 维度 | 选项 | 说明 |
|---|---|---|
| 视觉风格 | 经典控制台 / 磨砂面板 | 「磨砂面板」为半透明玻璃卡片 + 扁平底色，强调色只用于边框与文字；经典控制台为深色实心卡片 |
| 明暗 | 暗色 / 亮色 | 与风格独立，两种风格各有自己的明暗配色 |
| 强调色 | 青碧 / 森之韵 / 深海谧 / 暖阳橘 / 紫微星 / 绯红月 | 只改变品牌色、进度条与图表曲线，不改背景 |

三组设置分别写入 `localStorage` 的 `ag-style`、`ag-theme`、`ag-accent`，因此可以组合出 2 × 2 × 6 = 24 种外观。首次访问时按系统 `prefers-color-scheme` 选择明暗，风格默认「经典控制台」。

新增风格只影响颜色、边框与磨砂层，布局与交互完全不变，所有页面与弹窗在两种风格下行为一致。

流量折线不再只是静态图。把鼠标移到检测点上，或用键盘聚焦、在触摸屏点按，即可看到该轮的检测时间、流量、ECS 检测前后状态、实际执行动作和检测结果；没有执行开关机时明确显示“仅检测，无动作”。旧版 `state.json` 中缺少动作字段的历史样本会自动按只读旧数据兼容。

<div align="center">
  <img src="docs/images/web-history-tooltip.png" width="900" alt="Aliyun Guard 流量历史检测详情" />
</div>

桌面按可用空间排列实例和设置面板；只有一个实例时会占满整行。手机自动切换为单列，单机操作收纳在右上角设置菜单中，不出现半截按钮或页面横向溢出。

<div align="center">
  <img src="docs/images/web-telegram.png" width="900" alt="Aliyun Guard 网页 Telegram 与节点管理" />
</div>

在终端执行 `aliyun-guard`，选择 `10) 网页控制面板`，设置用户名、至少 8 位的密码、监听方式和端口。密码仅以 PBKDF2-SHA256 哈希形式保存在权限为 `600` 的 `config.json` 中。

默认选择“仅本机”监听：

```sh
ssh -L 8765:127.0.0.1:8765 root@服务器IP
```

随后在本机浏览器打开：

```text
http://127.0.0.1:8765
```

也可以在设置中选择监听 `0.0.0.0`。保存后程序会自动检测本机出口 IPv4，并直接显示完整浏览器地址；检测不到时才显示 `http://服务器IP:8765`。HTTP 直连和 HTTPS 反向代理可以同时使用：程序会按当前访问协议分别签发普通 Cookie 与 `Secure` Cookie，两种登录会话互不覆盖。公网监听必须配置防火墙白名单；HTTP 会明文传输登录密码，仍建议优先使用 HTTPS。

安全机制包括：

- HTTP/HTTPS 独立的 HttpOnly、SameSite 严格 Cookie 和 12 小时会话；HTTPS Cookie 自动附加 `Secure`。
- 所有写操作进行 CSRF 校验。
- 单个来源 5 分钟最多连续登录失败 5 次。
- API 不返回 AccessKey、AccessKey Secret、Bot Token、原始代理 URL、代理凭据、节点原链接或网页登录密码哈希，只返回“是否已保存”和不含凭据的连接说明。
- 编辑敏感参数时输入框不会回填星号或旧值；已配置字段统一提示“已保存，留空不修改”，留空时后端保留原值。
- 新增节点必须先通过到 Telegram Bot API 的 3 次往返延迟检测和测试消息，成功后才保存；保存新节点不会擅自切换当前连接方式。
- 网页或 Telegram 手动开机仍检查 CDT 阈值：流量达到阈值时网页会先提示当前流量并要求二次确认，确认后强制开机并自动暂停该实例监控，避免下一轮再次被自动关机；手动关机会自动暂停该实例监控，流量安全的手动开机会自动恢复监控，不需要先手动切换监控状态。

systemd 和 OpenRC 环境中，网页面板随 `aliyun-guard` 后台服务启动。cron 回退环境会每分钟轻量检查网页进程并在需要时恢复。查看入口和运行方式：

```sh
aliyun-guard web
```

## 配置与权限

### Telegram 通知参数

- 使用 [@BotFather](https://t.me/BotFather) 创建机器人并获取 Bot Token。
- 使用 [@userinfobot](https://t.me/userinfobot) 获取接收消息的 Chat ID。
- 创建机器人后先在 Telegram 中打开它并发送 `/start`，否则私聊通知可能失败。

安装向导会调用 `getMe`、测量 3 次 Telegram API 往返延迟并发送测试消息，只有 Token、Chat ID 和所选连接方式均可用时才会显示测试成功并保存。

### 阿里云 RAM 权限

不要使用主账号 AccessKey。建议创建独立 RAM 用户并授予：

- `AliyunECSFullAccess`：查询、启动和停止 ECS。
- `AliyunCDTReadOnlyAccess` 或 `AliyunCDTFullAccess`：查询 CDT 流量。
- `AliyunBSSReadOnlyAccess`：查询实例账单。

控制台入口：

- [阿里云中国站 RAM 控制台](https://ram.console.aliyun.com/users)
- [阿里云国际站 RAM 控制台](https://ram.console.alibabacloud.com/users)

调试完成后可以改成自定义最小权限策略。

### 账单站点选择

账单站点必须按照 **AccessKey 所属账号** 选择，不能根据 ECS Region 猜测。

| 账号类型 | BSS Endpoint | 默认币种 |
|---|---|---|
| 阿里云中国站 | `business.aliyuncs.com` | `CNY` / `¥` |
| 阿里云国际站 | `business.ap-southeast-1.aliyuncs.com` | `USD` / `$` |
| 其他情况 | 安装向导中选择“自定义” | 自定义 |

站点选错时，常见错误是：

```text
BSS 账单查询失败: InvalidAccessKeyId.NotFound
```

该错误只影响账单显示，不会影响已经成功的流量查询和 ECS 保活。

## 安装与部署

### 支持系统

| 包管理器 | 发行版示例 |
|---|---|
| `apt` | Debian、Ubuntu |
| `dnf` / `yum` | RHEL、CentOS、Rocky Linux、AlmaLinux、Fedora |
| `apk` | Alpine Linux |
| `pacman` | Arch Linux |
| `zypper` | openSUSE、SUSE |

运行要求：

- `root` 权限。
- Python 3.8 或更高版本。
- 可以访问 GitHub、PyPI 和阿里云 OpenAPI；Telegram API 可以直连，也可以使用代理或节点链接。
- 普通 SSH/VNC 交互终端。

安装器是 POSIX `sh` 脚本。即使通过 `wget ... | sh` 执行，所有菜单输入也会从 `/dev/tty` 读取，不会把脚本正文误判为用户输入。

## 推荐安装：原生一键安装

**首选方式：推荐绝大多数用户直接使用下面的原生一键安装，不需要 Docker。** 原生安装会自动接入 systemd、OpenRC 或 cron，终端管理面板、网页控制台、后台保活和 GitHub 更新均可直接使用。只有已经使用 Docker Compose 管理服务，或明确需要容器隔离时，再选择后面的 Docker 部署方式。

使用 `root` 登录任意可联网 Linux 服务器，然后执行：

```sh
wget -qO- https://raw.githubusercontent.com/Felix666-ship-It/aliyun-guard/main/install.sh | sh
```

也可以使用 `curl`：

```sh
curl -fsSL https://raw.githubusercontent.com/Felix666-ship-It/aliyun-guard/main/install.sh | sh
```

首次安装只部署程序，不会自动进入配置向导。安装器会完成：

1. 检测发行版、包管理器、Python 和 init 系统。
2. 安装系统依赖并创建独立 Python 虚拟环境。
3. 写入运行程序、网页控制台、控制命令和卸载脚本。
4. 安装完整命令 `aliyun-guard`；若 `ag` 未被其他程序占用，同时安装快捷命令 `ag`。
5. 创建 systemd/OpenRC 服务或 cron 回退任务，但在首次配置完成前保持停用。
6. 提示用户手动输入管理命令。

看到“安装完成”后，手动输入以下任一命令：

```sh
aliyun-guard
# 或
ag
```

首次配置向导随后会：

1. 配置 Telegram、默认开启的 Bot 控制、通知模式和检测间隔。
2. 添加一个或多个阿里云账号/实例，并按需设置每日开关机计划。
3. 只读校验 AccessKey、CDT、ECS、BSS、Region 和实例 ID。
4. 按需启用网页登录控制台并设置独立登录密码。
5. 保存配置、启动后台服务并发送第一轮汇总。

若检测到旧项目 `/opt/scripts/monitor.py` 或 `#aliyun_monitor` cron，安装器会询问是否停用旧 cron，并先备份原 crontab。旧项目文件和 Telegram 控制 Bot 不会被自动删除。

## Docker 部署

Docker 是可选部署方式，不是默认推荐的安装方式；首次使用本项目时请优先选择上面的原生一键安装。已有 Docker Compose 运维环境或需要容器隔离时，可以使用本节方案。Docker 模式不需要 systemd、OpenRC 或宿主机 Python。

### 一键 Docker 部署

使用 root 登录服务器，在普通 SSH/VNC 交互终端执行：

```sh
wget -qO- https://raw.githubusercontent.com/Felix666-ship-It/aliyun-guard/main/docker-install.sh | sh
```

也可以使用 `curl`：

```sh
curl -fsSL https://raw.githubusercontent.com/Felix666-ship-It/aliyun-guard/main/docker-install.sh | sh
```

脚本会自动完成以下操作：

1. 检测 `apt`、`dnf`、`yum`、`apk`、`pacman` 或 `zypper`。
2. 检查并按需安装 Docker Engine 与 Docker Compose。
3. 下载当前 GitHub `main` 分支到 `/opt/aliyun-guard-docker`。
4. 创建 `.env` 和权限为 `700` 的 `docker-data` 持久化目录。
5. 构建镜像，并在首次部署时打开完整交互配置向导。
6. 启动容器、检查运行状态并显示网页地址和常用命令。

首次部署默认把宿主机 `0.0.0.0:8765` 映射到容器面板。云服务器还需要在安全组和系统防火墙中放行该端口；公网 HTTP 会明文传输登录信息，建议限制来源并配置 HTTPS。

重复执行同一条一键命令会更新部署文件、重建容器并保留以下数据：

- `/opt/aliyun-guard-docker/.env`
- `/opt/aliyun-guard-docker/docker-data`
- Docker 命名卷中的 sing-box

只允许更新已有部署时可执行：

```sh
wget -qO- https://raw.githubusercontent.com/Felix666-ship-It/aliyun-guard/main/docker-install.sh | sh -s -- --update
```

如果首次部署时检测到 `/opt/aliyun-guard` 原生安装，脚本会先询问是否停用原生调度并迁移配置、状态和日志，避免两套保活同时操作同一台 ECS。原生程序文件不会删除。

### 手动 Compose 部署

已经安装 Docker Engine 与 Compose v2 时，也可以手动执行：

```sh
git clone https://github.com/Felix666-ship-It/aliyun-guard.git
cd aliyun-guard
cp .env.example .env
docker compose build
docker compose run --rm aliyun-guard setup
docker compose up -d
```

首次 `setup` 仍使用完整交互向导，会测试 Telegram、AccessKey、CDT、ECS 和 BSS。向导中启用网页控制台并设置用户名、至少 8 位密码即可；容器启动时会自动把内部监听规范化为 `0.0.0.0:8765`，不需要把容器内部地址改成宿主机 IP。

按上述步骤复制 `.env.example` 后，Compose 会在宿主机所有 IPv4 网卡开放网页：

```text
0.0.0.0:8765 -> container:8765
```

容器启动时会自动探测服务器公网 IPv4，配置完成后终端和网页“系统”页都会显示访问地址：

```text
http://服务器公网IP:8765
```

云服务器还必须在安全组和系统防火墙中放行对应 TCP 端口。自动探测失败时，或者服务器使用指定的公网 IP，可编辑 `.env`：

```dotenv
TZ=Asia/Shanghai
ALIYUN_GUARD_BIND_IP=0.0.0.0
ALIYUN_GUARD_WEB_PORT=9876
ALIYUN_GUARD_PUBLIC_IP=203.0.113.10
```

此时访问 `http://203.0.113.10:9876`，容器内部仍固定使用 `8765`。`ALIYUN_GUARD_PUBLIC_IP` 留空时继续自动探测。

公网 HTTP 会明文传输网页登录信息。请至少限制安全组来源地址，生产环境建议配置 HTTPS 反向代理。需要恢复为仅本机访问时，将 `.env` 改为：

```dotenv
ALIYUN_GUARD_BIND_IP=127.0.0.1
```

然后执行 `docker compose up -d` 重新创建端口映射；此时可继续使用 SSH 隧道或 HTTPS 反向代理访问。

从 `v1.4.0` 更新且原 `.env` 中没有 `ALIYUN_GUARD_BIND_IP` 时，Compose 会继续回退到 `127.0.0.1`，避免升级过程意外开放公网端口。需要公网访问时按上方示例补上 `ALIYUN_GUARD_BIND_IP=0.0.0.0`。

Docker 数据位置：

- `./docker-data`：`config.json`、`state.json`、日志和锁文件，删除或重建容器不会丢失。
- `aliyun-guard-bin` 卷：使用节点协议时下载并校验的 sing-box。
- 镜像内不包含 Bot Token、AccessKey、代理凭据或节点链接。

常用 Docker 命令：

```sh
docker compose ps
docker compose logs -f aliyun-guard
docker compose run --rm aliyun-guard status
docker compose run --rm aliyun-guard dry-run
docker compose run --rm aliyun-guard test-telegram
docker compose restart aliyun-guard
docker compose down
```

更新 Docker 部署：

```sh
git pull
docker compose up -d --build
```

一键部署用户也可以直接重新执行 `docker-install.sh` 安装命令，无需手动进入部署目录。

网页“系统”页仍会检查 GitHub 新版本，但不会在运行中的容器内覆盖镜像；发现更新时会提示在宿主机执行以上命令。网页“重启后台服务”会终止容器主进程，再由 Compose 的 `restart: unless-stopped` 自动拉起。`docker compose down` 不删除 `./docker-data`；只有显式使用 `down -v` 才会删除 sing-box 命名卷。

## 常用命令

```sh
aliyun-guard                 # 打开交互式管理面板
ag                           # 打开管理面板的快捷命令
aliyun-guard status          # 查看服务和最近检测状态
aliyun-guard run             # 立即执行一轮真实检测并通知
aliyun-guard dry-run         # 查询真实数据，但不执行开关机
aliyun-guard refresh-billing # 强制刷新所有未暂停实例的账单缓存
aliyun-guard test-telegram   # 测试 Telegram、显示 3 次平均延迟并发送消息
aliyun-guard web             # 查看网页控制面板地址和状态
aliyun-guard reset-web-password # 重置网页登录密码并重启原生后台服务
aliyun-guard update          # 校验并安装 GitHub 最新版本
aliyun-guard version         # 显示当前版本号
aliyun-guard logs            # 查看最近 100 行日志
aliyun-guard logs-follow     # 持续查看日志
aliyun-guard start           # 启动后台调度
aliyun-guard stop            # 停止后台调度
aliyun-guard restart         # 重启后台调度
aliyun-guard uninstall       # 交互式卸载
```

交互式面板的 `14) 查看最近日志` 可选择系统总日志或某一实例；`aliyun-guard logs` 与 `aliyun-guard logs-follow` 仍用于主日志。

账单缓存周期可在终端 `13) 修改全局设置` 或网页“设置”页调整，范围为 300 至 86400 秒，默认 3600 秒。网页“实例”页的“刷新账单”与 `aliyun-guard refresh-billing` 都会强制请求 BSS；刷新任务与完整检测共用互斥锁，不会同时修改 `state.json`。

## 加密备份、恢复与版本回滚

终端执行 `aliyun-guard` 后选择 `17) 备份、恢复与版本回滚`，可以：

1. 创建包含 `config.json`、运行状态和可选日志的 `.agbackup` 加密备份。
2. 输入备份密码后先预览文件差异，不写入本机数据。
3. 确认差异后恢复；写入前会自动创建一份“恢复前安全备份”。
4. 回滚到 GitHub 更新前的程序快照；程序回滚不会覆盖 `config.json`、`state.json` 或日志。

网页“系统”页提供相同的备份、恢复预览和程序回滚入口。网页创建备份后会下载到浏览器，同时在服务器的 `backups/` 目录保留一份；恢复文件最大 88 MiB，普通 API 请求仍限制为 1 MiB。

手动数据备份使用 AES-256-GCM 加密，密钥由备份密码通过 PBKDF2-HMAC-SHA256 派生。手动备份密码不会保存，密码遗失后无法恢复。备份可能包含 AccessKey、Bot Token 和代理节点，应离线保管且不要上传到公开仓库。S3 无人值守备份的密码保存方式见后文专节。

每次执行 GitHub 更新前都会自动创建程序快照：

```text
/opt/aliyun-guard/backups/program-时间-版本.tar.gz
```

快照恢复前会校验允许的文件清单、路径和大小，并再次保存当前程序快照，便于撤销误回滚。

## AWS S3 自动备份

终端执行 `aliyun-guard` 后选择 `20) AWS S3 自动备份`，或进入网页“系统”页的“AWS S3 自动备份”面板。支持：

- AWS S3、Cloudflare R2、MinIO 和其他兼容 AWS Signature V4 的 S3 服务。
- 每小时、每天指定时间或每周指定日期和时间自动执行。
- 自动保留最近 1 至 365 份，上传成功后清理同一对象前缀下的旧 `.agbackup`。
- 包含或排除运行状态、日志；`config.json` 始终包含在备份中。
- SSE-S3、SSE-KMS 或关闭服务端加密。无论是否启用服务端加密，上传前都会先完成 AES-256-GCM 客户端加密。
- Telegram 仅失败通知、成功和失败都通知，或完全不通知。
- 测试连接、立即备份、查看云端列表、差异预览以及确认恢复。

默认建议为：每天 `03:00`、保留 30 份、包含运行状态、不包含日志、仅失败 Telegram 通知、启用 SSE-S3。自动 S3 上传与 ECS 保活独立，S3 失败只记录日志和通知，不会改变 ECS 本轮开关机决策。

主监控启动和普通配置校验不会加载 `boto3`、`botocore` 或 AES-GCM 实现；这些依赖仅在实际连接 S3、上传下载或加解密备份时载入，未使用 S3 备份的部署不会承担对应常驻内存开销。

### AWS 认证

运行在 AWS EC2 时优先给实例绑定 IAM Role，并在配置中选择“使用 EC2 IAM Role 或环境凭据”，无需把 AWS 密钥写入 `config.json`。非 EC2 服务器、R2 或 MinIO 可以填写专用的 Access Key；临时凭据还可填写 Session Token。网页不会回传已保存的 Secret、Session Token、备份密码或 KMS Key。

最小 S3 IAM 权限示例：

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:ListBucket"],
      "Resource": "arn:aws:s3:::YOUR_BUCKET",
      "Condition": {
        "StringLike": {
          "s3:prefix": ["aliyun-guard/*"]
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"],
      "Resource": "arn:aws:s3:::YOUR_BUCKET/aliyun-guard/*"
    }
  ]
}
```

使用 SSE-KMS 时还需按 Key Policy 和实际操作补充 `kms:Encrypt`、`kms:Decrypt` 与 `kms:GenerateDataKey`。建议同时在 S3 Bucket 上启用版本控制、阻止公开访问和生命周期策略。

### 加密密码与恢复

自动任务必须无人值守创建和恢复备份，因此 S3 自动备份密码会保存在权限为 `600` 的 `config.json` 中；S3 对象内只有 AES-256-GCM 密文。请限制 root、备份和 SSH 权限，并另外离线保存该密码。密码遗失后无法解密云端备份。

从云端恢复必须先下载并通过密码、AES-GCM 和内部 SHA-256 校验，再显示文件差异；只有预览同一对象后才能确认恢复。恢复写入前仍会创建本地安全备份，完成后自动重启服务。

R2 或 MinIO 配置时填写其 HTTPS Endpoint。MinIO 常用“路径寻址”；AWS 与 R2 通常保持“自动”。

## 监控失联告警

原生安装会创建独立于主服务的心跳检查器：systemd 使用 `aliyun-guard-watchdog.timer`，OpenRC 和 cron 环境使用每分钟 cron。主程序持续以原子替换方式更新 `heartbeat.json`；心跳不再每次执行同步落盘，以减少长期运行中的磁盘写入等待，配置和运行状态等关键文件仍保持同步落盘。超过设置的超时时间并达到连续失败次数后，看门狗会尝试重启 systemd/OpenRC 服务，发送 Telegram 失联通知，并在心跳恢复后发送恢复通知。

终端管理面板 `13) 修改全局设置` 或网页“设置”页可以配置：

- 是否启用失联看门狗。
- 心跳超时时间，范围 120 至 86400 秒，默认 600 秒。
- 连续失败阈值，范围 1 至 10 次，默认 2 次。

执行 `aliyun-guard stop` 会同步写入主动暂停标记、停止主服务并关闭看门狗调度，因此维护期间不会误报或把服务自动拉起；`aliyun-guard start` 和 `restart` 会恢复主服务与看门狗。尚未添加有效实例时，看门狗也不会累计失败或发送通知。

常用诊断命令：

```sh
systemctl status aliyun-guard-watchdog.timer --no-pager
journalctl -u aliyun-guard-watchdog.service -n 100 --no-pager
tail -n 100 /opt/aliyun-guard/logs/watchdog.log  # OpenRC/cron
cat /opt/aliyun-guard/heartbeat.json
cat /opt/aliyun-guard/watchdog-state.json
```

Docker 部署继续由 Compose 的 `restart: unless-stopped` 负责进程退出后的自动拉起；原生安装的独立 systemd/OpenRC 看门狗不在容器内运行。

## 自动发现并导入 ECS

终端执行 `aliyun-guard` 后选择 `18) 自动发现并批量导入 ECS`，或在网页“实例”页点击“自动发现”。输入一组 AccessKey 后，程序会先调用 `DescribeRegions` 获取账号可用 Region，再跨 Region 分页调用 `DescribeInstances`。也可以手动指定 Region，或填写标签键和值缩小扫描范围。

扫描结果会显示 Region、实例 ID、名称、状态和公网 IP；选择一台或多台后可统一设置 CDT 阈值、自动开关机权限和账单站点并批量导入。已经由同一 AccessKey、Region 和实例 ID 配置的项目会自动跳过。某个 Region 无权限或请求失败时会单独列出错误，其他 Region 继续扫描；网页响应和日志不会返回 AccessKey Secret。

自动发现只读取 ECS 元数据，不会启动、停止或修改实例。所用 RAM 身份至少需要 `ecs:DescribeRegions` 和 `ecs:DescribeInstances` 权限；后续保活仍需 README“阿里云 RAM 权限”一节列出的 CDT、ECS 和 BSS 权限。

## 单实例独立日志

添加或编辑监控实例时，可选择“为该实例启用独立日志”。该开关默认关闭，也可以在网页实例编辑框或“日志”页随时启停。每轮周期检测以及网页或 Telegram Bot 手动开机、关机都会追加一条该实例的结果摘要；停用后不再追加，但已有历史日志仍可查看。

每条记录包含流量与阈值、ECS 检测前后状态、账单结果、动作、是否实际执行、最终说明和错误来源。AccessKey、AccessKey Secret、Bot Token、代理地址和节点链接会被隐藏，不写入独立日志。

日志位于 `logs/instances/<实例ID>-<短哈希>.log`，文件名经过过滤，不能通过实例 ID 读取任意路径。目录权限为 `700`，日志权限为 `600`；每天轮转一次并保留 14 天。系统总日志 `logs/guard.log` 始终保留，不受单实例开关影响。

## Telegram 通知

默认 `always` 模式会在每轮检测结束后发送一条合并通知：

```text
阿里云保活检测完成
时间: 2026-07-16 03:20:00
汇总: 1 个实例，0 个动作，0 个警告，0 个错误

[OK] HK (i-xxxxxxxx)
  计划: 08:00 开机 / 23:00 关机（当前运行时段）
  流量: 46.22 / 180.00 GB
  ECS: Running
  账单: ¥12.34 (CNY)
  结果: 流量安全，实例运行正常
```

账单失败时会明确标注来源：

```text
[ERROR] HK (i-xxxxxxxx)
  流量: 46.22 / 180.00 GB
  ECS: Running
  账单: 查询失败
  结果: 流量安全，实例运行正常
  错误: BSS 账单查询失败: NoPermission ...
```

通知模式可在“修改全局设置”中选择：

- `always`：每轮都通知，默认选项。
- `events`：仅动作、警告、错误或状态变化时通知。
- `errors`：仅检测错误时通知。

### Telegram 连接方式

主面板第 4 项只测试当前 Telegram 配置，第 5 项进入连接方式与 Bot 控制菜单：

菜单标题下会直接显示当前方式；使用节点链接时还会显示节点协议和备注，例如：

```text
当前方式: 节点链接（VLESS / VMess / Shadowsocks / Trojan / Hysteria2 / TUIC / AnyTLS）
当前节点: VLESS 节点（Hong Kong 01）
```

```text
1) 直连
2) SOCKS5 代理
3) HTTP/HTTPS 代理
4) 节点链接（VLESS / VMess / SS / Trojan / Hysteria2 / TUIC / AnyTLS）  [已保存 2 个]
5) Telegram API 反向代理
6) 查看当前选择
7) 取消并返回
8) 单独检测当前选择（不保存）
9) 测试并保存
```

- SOCKS5 推荐使用 `socks5h://127.0.0.1:1080`，域名解析也会经过代理。
- HTTP/HTTPS 代理支持带用户名和密码的标准 URL。
- API 反向代理只填写 HTTPS 基础地址，不要包含 `/botTOKEN`。
- 第 4 项会显示已保存节点数量；进入后可选择旧节点、添加新节点或删除节点。
- 从 `v1.2.3` 及更早版本升级时，`config.json` 中仍存在的 `telegram.node_url` 会自动加入节点列表，并标记为“上次使用”，不需要重新输入。
- 添加节点时可直接粘贴单个 `vless://`、`vmess://`、`ss://`、`trojan://`、`hysteria2://` / `hy2://`、`tuic://` 或 `anytls://` 链接；重复链接不会重复保存。
- 也可粘贴 HTTP/HTTPS 订阅地址。支持常见的明文 URI 列表和 Base64 URI 列表；不会限制订阅中的节点数量，会先解析并去重，保存全部解析结果，再按顺序检测并选用第一个能连接 Telegram 的节点。
- 已保存的订阅每 7 天自动刷新一次。刷新会替换该订阅上次导入的节点，同时保留手动添加的节点；下载失败时保留当前节点并在 1 小时后重试。
- 订阅导入或自动刷新后全部节点均不可用时，仍会保存本次解析到的全部新节点，自动切换为直连，并尝试通过 Telegram Bot 发送降级通知。
- 存在多个节点时，每个节点都会显示独立序号和脱敏说明；选择序号即可将其设为待使用节点，不会覆盖其他节点。
- 新增节点会临时通过该节点访问 Telegram Bot API，预热后测量 3 次平均往返延迟并发送测试消息；全部成功才加入节点列表，失败则丢弃本次新增内容。无论成功或失败，当前直连、代理或正在使用的节点都不会被切换。
- 选择第 1 项直连时会立即检测 Telegram 直连；检测成功后直接切换并保存，检测失败则保留原连接方式。切换直连不会删除已保存节点。
- VLESS 支持 TLS、Reality、TCP、WebSocket、gRPC、HTTP 和 HTTPUpgrade 常用参数。
- VMess 支持 TCP、WebSocket 和 gRPC 常用参数；Trojan、Hysteria2、TUIC 和 AnyTLS 支持各自常用 TLS 连接参数。
- 节点模式使用 [SagerNet/sing-box](https://github.com/SagerNet/sing-box) 作为协议核心，支持 Linux amd64、arm64、armv7 和 386。
- 首次使用节点模式时会下载固定版本的官方 sing-box，并核对内置 SHA-256 后安装。
- sing-box 仅监听随机的 `127.0.0.1` 回环端口，只代理 Telegram 请求；阿里云 API 继续直连。
- 节点列表、UUID、密码和代理凭据只保存在权限为 `600` 的配置中；菜单仅显示协议、备注或服务器，敏感内容会从日志错误中隐藏。
- 使用代理或节点时，Bot 通知末尾会显示 `Telegram 连接`；节点优先显示链接备注，代理只显示主机和端口，不显示凭据。
- 选择第 8 项测试时，会先预热一次，再通过“待保存方式”执行 3 次 `getMe`，显示到 Telegram Bot API 的平均往返延迟，并发送包含延迟的测试通知。
- 直连测量“本机 -> Telegram Bot API”；节点模式测量“本机 -> 所选节点 -> Telegram Bot API”；SOCKS5、HTTP 和 API 反代同样测量各自完整请求路径，不再只测节点服务器端口。
- 从节点模式切换到其他方式时会要求明确确认；所有已保存节点仍保存在本机，之后可从节点列表直接切回。
- 第 7 项放弃本次修改；第 8 项只检测当前选择且绝不保存，检测结果显示后会等待按回车再重绘菜单；第 9 项确认当前待保存方式的 `getMe` 和 `sendMessage` 都成功后提交配置。

## 从 GitHub 更新

例如当前发布版本为 `v1.8.6`。若网页更新失败，先在服务器终端执行 `sudo /opt/aliyun-guard/control.sh update` 查看具体错误；Docker 部署请在 Compose 目录执行 `docker compose up -d --build`。

```sh
aliyun-guard update
```

更新确认页面会同时显示当前版本和 GitHub 最新版本；确认提示会带上目标版本号。如果构建指纹一致，则显示 `当前版本已经是最新版本了。` 并直接返回，不重复下载安装。网页“系统”页使用同一更新检查和 SHA-256 校验流程，并显示下载、校验、写入、恢复配置、重启和验证阶段的实际进度。

更新流程：

1. 每次打开面板时从 GitHub Latest Release 下载小型 `version.json`，用版本号与构建指纹判断是否有新版本。
2. 用户确认更新后，从对应 `vX.Y.Z` Release 下载固定版本的 `install.sh`。
3. 从同一个 Release 下载 `install.sh.sha256` 并校验文件完整性，避免分支文件缓存错配。
4. 校验失败立即退出，不覆盖当前程序。
5. 保留 `config.json`、`state.json` 和日志。
6. 更新代码与依赖，然后自动重启后台服务。

更新前安装器会临时保护 `config.json`、`state.json` 和本机 sing-box；更新后恢复原配置，因此网页登录设置、每日开关机计划、Telegram 连接方式、代理地址和全部已保存节点都会保留。

从不带更新菜单的早期版本升级时，可重新执行一键安装命令，在已有配置菜单中选择“更新程序并保留配置”。完成这一次升级后，后续即可直接使用菜单或 `aliyun-guard update`。

## 每日定时开关机

执行 `aliyun-guard`，选择 `9) 定时开关机设置`，再选择目标实例。面板会显示服务器当前时间、当前计划时段和下一次开机或关机时间，可执行以下操作：

```text
1) 启用或修改计划
2) 关闭计划
3) 返回
```

时间使用 24 小时制 `HH:MM`，并按服务器本地时区执行。例如：

- `08:30` 开机、`23:15` 关机：每天白天运行。
- `22:30` 开机、`06:15` 关机：跨午夜运行，次日 `06:15` 关机。

每个实例拥有独立计划。主面板“查看监控实例”会显示计划时段，`aliyun-guard status` 会显示已启用计划数量和下一次动作。关闭计划只取消时间约束，不会立即改变 ECS 当前状态；暂停实例则会同时暂停流量、账单、状态查询和全部自动开关机。

旧版本升级到 `v1.2.8` 后，已有实例的计划默认关闭，不会因更新突然开机或关机。设置计划后，后台会在 1 分钟内读取新配置，无需手动重启服务。

## 停机模式

阿里云 ECS 的 `StopInstance` 支持两种停机模式。Aliyun Guard 的所有自动关机（流量阈值、定时计划）与手动关机（网页、CLI、Telegram Bot）都会按所选模式调用 `StopInstance`，参数为 `StoppedMode`：

| 配置值 | 名称 | 说明 |
|---|---|---|
| `KeepCharging` | 普通停机（默认） | 停止后保留全部资源并继续计费；重启速度快、成功率高，公网 IP 不变。 |
| `StopCharging` | 节省停机 | 停止后回收 vCPU、内存、GPU 等计算资源，相关费用暂停；系统盘、数据盘、EIP 等继续计费。重启需重新申请计算资源，可能因库存不足失败，且固定公网 IP 可能变化。 |

配置方式：

- **全局默认**：终端 `aliyun-guard` → `13) 修改全局设置`，或网页“设置”页的“默认停机模式”。
- **实例覆盖**：终端添加或编辑监控实例时选择，或网页实例编辑对话框的“停机模式”下拉框（“跟随全局默认 / 普通停机 / 节省停机”）。
- 实例未单独设置时跟随全局默认。升级后默认值始终为 `KeepCharging`，不会因升级突然改变现有停机方式；停机模式会显示在网页实例卡片与终端“查看监控实例”列表中。

注意事项：

- `StopCharging` 仅对按量付费（含抢占式）实例生效；包年包月、本地盘等不支持节省停机的实例类型调用后不会报错，会按普通模式正常停机。
- 节省停机适合“较长时间内不需要运行”的场景；短暂停机后立刻开机建议使用普通停机，避免公网 IP 变化与重启失败。
- 停机模式无法在停止状态下直接切换，需要先启动实例后再以新模式停止。

## 暂停和恢复实例

维护、锁定或暂时不希望自动开关机时：

1. 执行 `aliyun-guard`。
2. 选择“暂停/恢复监控实例”。
3. 选择目标实例。

暂停后，该实例不会调用 CDT、ECS、BSS 或自动开关机 API；其他实例继续正常检测。

## 文件与服务

```text
/opt/aliyun-guard/
├── aliyun_guard.py      # 检测、保活、账单和通知核心
├── manager.py           # 交互式管理面板
├── web_actions.py       # 网页管理动作、校验和安全载荷
├── web_panel.py         # 网页认证、API、控制与服务生命周期
├── web_panel.html       # 自包含响应式网页界面
├── telegram_proxy.py    # Telegram 代理、节点解析和 sing-box 管理
├── telegram_control.py  # Telegram 命令轮询、授权与二次确认
├── backup_manager.py    # 加密数据备份与程序快照回滚
├── s3_backup.py         # S3 协议、自动上传、保留清理与云端恢复
├── watchdog.py          # 独立心跳检查、重启与失联通知
├── control.sh           # aliyun-guard 命令入口
├── bin/sing-box         # 仅在使用节点链接时安装
├── config.json          # 配置文件，权限 600
├── state.json           # 最近检测状态，权限 600
├── telegram-control-state.json # Bot 更新偏移，权限 600
├── heartbeat.json       # 主服务最新心跳，权限 600
├── watchdog-state.json  # 连续失败与通知状态，权限 600
├── s3-backup-state.json # 最近 S3 尝试、成功与错误状态，权限 600
├── service_backend      # 当前调度后端
├── backups/             # 加密备份与更新前程序快照
├── logs/guard.log       # 主日志
├── logs/instances/      # 选择性启用的单实例独立日志
├── logs/web.log         # cron 回退环境的网页进程日志
└── venv/                # Python 虚拟环境
```

常见服务名：

```sh
systemctl status aliyun-guard.service   # systemd
systemctl status aliyun-guard-watchdog.timer # systemd 看门狗
rc-service aliyun-guard status          # OpenRC
crontab -l | grep aliyun-guard          # cron 回退
```

## 故障排查

先执行：

```sh
aliyun-guard status
aliyun-guard logs
aliyun-guard dry-run
```

| 错误 | 常见原因 | 处理方法 |
|---|---|---|
| `MissingAccessKeyId` | AccessKey 为空或配置损坏 | 进入管理面板编辑实例 |
| `InvalidAccessKeyId.NotFound` | AccessKey 已删除，或 BSS 国内/国际站点选错 | 重新创建 AccessKey，并检查账单站点 |
| `NoPermission` | RAM 权限不足 | 补充 ECS、CDT 或 BSS 只读/操作权限 |
| `chat not found` | Chat ID 错误，或尚未与 Bot 建立会话 | 向 Bot 发送 `/start` 并重新测试 |
| `Conflict: terminated by other getUpdates request` | 同一 Token 被其他 Bot 程序同时轮询 | 停止旧控制 Bot，确保只有 Aliyun Guard 使用 `getUpdates` |
| Bot 回复“无权限” | 当前 Telegram 用户 ID 不在管理员名单 | 在网页 Telegram 页面或终端第 5 项填写自己的用户 ID |
| `reset by peer` / TLS 超时 | Telegram 或出口网络临时异常 | 保持 IPv4 优先，检查代理/防火墙；程序会自动重试 |
| `SOCKSHTTPSConnectionPool` / 代理连接失败 | SOCKS5 或 HTTP 代理地址不可达 | 检查代理监听地址、端口、账号和密码 |
| `sing-box 节点配置校验失败` | 节点链接参数不完整或传输类型不支持 | 重新复制完整单节点链接，或改用本机 SOCKS5 |
| `AccessDenied` / `403`（S3） | IAM Role/密钥权限不足，或 Bucket/前缀不匹配 | 检查 `ListBucket`、`PutObject`、`GetObject`、`DeleteObject` 与前缀策略 |
| `NoCredentialsError`（S3） | 未绑定 EC2 IAM Role，也未保存 S3 密钥 | 绑定实例角色，或填写专用 S3 Access Key |
| S3 Endpoint 连接失败 | R2/MinIO Endpoint、Region、证书或寻址方式错误 | 测试连接，MinIO 尝试改为路径寻址 |
| `未安装 sing-box` | 节点模式所需核心被删除或安装失败 | 进入 Telegram 配置，第 4 项重新输入节点并选择第 8 项测试安装 |
| `未找到实例` | Region 或 Instance ID 不匹配 | 在 ECS 控制台核对 Region ID 和实例 ID |

### 历史版本升级问题

以下条目仅适用于升级旧版本时的兼容场景：

<details>
<summary>展开历史升级故障</summary>

| 版本 | 现象 | 处理方法 |
|---|---|---|

</details>

日志会明确使用 `CDT 流量查询失败`、`ECS 实例查询失败`、`BSS 账单查询失败` 或 `Telegram ... 失败` 标注来源，避免一条模糊错误掩盖其他已成功的检查。

网页更新日志位于 `/opt/aliyun-guard/logs/web-update.log`，可执行 `tail -n 100 /opt/aliyun-guard/logs/web-update.log` 查看下载、校验和安装结果。

## 卸载

```sh
aliyun-guard uninstall
```

卸载器会提示 `确认卸载？输入 Y/N :`；输入 `Y` 执行，输入 `N` 取消。确认后还会询问是否先把 `config.json` 备份到 `/root`，随后移除服务、cron 任务、命令链接和 `/opt/aliyun-guard`。

## 开发与验证

调度层与云端交互分离：`cdt_engine.py` 只有纯决策逻辑（分配、踢出、模式判定、执行排序），`aliyun_rpc.py` 与 `ddns.py` 负责真实请求，`cdt_panel.py` 用注入的客户端把两者串起来，因此分配与切换规则可以在不调用阿里云的情况下完整测试。新增模块与对应测试：

```text
src/cdt_engine.py       决策：分配、阈值踢出、三种模式、执行排序    tests/test_cdt_engine.py
src/aliyun_rpc.py       ECS / CDT / VPC-EIP / BSS 签名与调用        tests/test_cdt_cloud.py
src/ddns.py             Cloudflare Zone / Record 同步               tests/test_cdt_cloud.py
src/cdt_panel.py        刷新、对账、执行、DDNS、换 EIP 与回滚       tests/test_cdt_panel.py
src/cdt_actions.py      网页/Bot/终端共用的管理操作                 tests/test_cdt_panel.py
src/cdt_bot.py          Telegram 视图与回调                         tests/test_cdt_panel.py
src/notify_templates.py 日报与事件模板                              tests/test_cdt_engine.py
```

```sh
python3 -m unittest discover -s tests -p 'test_*.py'
```

源码结构：

```text
src/                         运行源码
src/telegram_proxy.py        节点解析与 sing-box 生命周期
src/telegram_control.py      Telegram Bot 单消息导航、计划、授权与确认
src/backup_manager.py        AES-256-GCM 数据备份与程序快照
src/s3_backup.py             AWS S3 与兼容存储自动备份
src/web_actions.py           网页管理动作与脱敏 API 载荷
src/web_panel.py             网页认证、API 与进程管理
src/web_panel.html           响应式网页控制台
docker/entrypoint.sh         Docker 命令入口与网页监听规范化
docker-install.sh            Docker 检测、安装、配置、构建与更新脚本
packaging/install.template.sh 安装器模板
packaging/build_installer.py  单文件安装器构建器
Dockerfile                    Docker 镜像定义
docker-compose.yml            数据持久化与本机端口映射
requirements.txt              Docker Python 依赖
tests/test_guard.py           行为测试
tests/test_telegram_control.py Telegram Bot 单消息、计划与确认流程测试
tests/test_web_panel.py       网页认证与 API 测试
tests/test_web_actions.py     网页配置、校验与凭据防泄漏测试
tests/test_s3_backup.py       S3 调度、上传、保留、脱敏与配置测试
install.sh                    构建后的单文件安装器
install.sh.sha256             安装器校验文件
version.json                  当前版本号与构建指纹
```

运行测试：

```sh
python3 -m unittest discover -s tests -v
shellcheck -s sh install.sh docker-install.sh src/control.sh src/uninstall.sh packaging/install.template.sh
```

重新构建单文件安装器：

```sh
python3 packaging/build_installer.py ./install.sh
```

## 与参考项目的区别

| 项目 | `10000ge10000/aliyun_monitor` | Aliyun Guard |
|---|---|---|
| 安装兼容 | 主要针对 Debian/RHEL，并包含 Alpine/VNC 扩展 | 支持六类包管理器和三种调度后端 |
| 通知方式 | 异常通知与定时日报 | 默认每轮合并通知，可切换通知模式 |
| 账单错误 | 可能与其他查询混在同一错误中 | BSS 独立显示，失败不阻断保活 |
| 日常管理 | 重跑安装器，另有可选 Telegram 控制 Bot | 网页、终端、Telegram Bot 和统一 `aliyun-guard` 命令 |
| 更新方式 | 重跑安装器下载运行文件 | 菜单自更新，并执行 SHA-256 校验 |
| Telegram 控制 | 可选远程开关机控制 | 默认启用管理员私聊，危险操作确认并记录来源 |

## 安全提醒

- 不要把真实 Bot Token、AccessKey ID 或 AccessKey Secret 提交到 GitHub。
- 一旦凭据出现在聊天、终端录屏或公开日志中，应立即在 BotFather 和阿里云 RAM 控制台撤销并重新创建。
- 使用 RAM 子账号和最小必要权限，不要使用主账号 AccessKey。
- 配置文件虽然限制为 root 可读，仍应配合服务器磁盘、备份和 SSH 权限管理。
- Bot 管理员应使用个人 Telegram 用户 ID，不要把控制权限授予群组或不可信账号。
- 本工具不能替代阿里云费用中心的预算告警和消费限额。

## 免责声明

1. 本项目仅供学习与技术交流使用。
2. 作者不对因脚本异常、API 变更、依赖故障、网络阻断或配置错误造成的流量损失、服务中断或费用承担责任。
3. 强烈建议同时在阿里云费用中心设置预算告警和兜底限额，并定期人工核对账单。

## 致谢

感谢 [10000ge10000/aliyun_monitor](https://github.com/10000ge10000/aliyun_monitor) 提供 CDT 流量守护、国内/国际账单适配和多实例管理的项目思路，也感谢 [wang4386/CDT-Monitor](https://github.com/wang4386/CDT-Monitor) 提供按实例每日开关机与运行时段保活的面板设计参考。本项目在此基础上结合实际部署问题重新设计了安装、运行、错误处理、通知与更新流程。

如果这个项目对你的多节点管理或流量止损有帮助，欢迎 Star 本仓库并提交 Issue 反馈实际运行环境与错误日志。
