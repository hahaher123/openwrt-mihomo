# OpenWrt-Mihomo

> Fork/改造自 [douglarek/mihomo-openwrt](https://github.com/douglarek/mihomo-openwrt)：mihomo 包主体与 CI 构建流程引自该项目，本仓库新增 LuCI 管理界面并合并为单仓库扁平结构。上游功能未做删改。

> [!IMPORTANT]
> **本插件需配合 mosdns / oxidns 这类分流 DNS 使用**（本插件自身不做 DNS 分流）：CN 域名走普通 DNS 解析出真实 IP，不进代理；代理域名走 mihomo 的 **Fake-ip DNS** 解析出 `198.18.0.0/16` 假 IP，被透明代理的 `proxy_ip` 规则捕获进入代理。二者配合透明代理设置才能实现「国内直连、代理域名走 mihomo」的分流代理，具体配置见 [透明代理](#透明代理nft-redirect--tproxy-混合模式) 一节。

## 仓库内容

```
openwrt-mihomo/
├── mihomo/            # mihomo 包：/usr/bin/mihomo、/etc/init.d/mihomo、/etc/config/mihomo
│                      #             /etc/mihomo/example.yaml 与 Country.mmdb（打包时自动下载）
└── luci-app-mihomo/   # LuCI 管理界面（依赖 mihomo 包，编译时自动先编译 mihomo）
                       # 辅助脚本装在 /usr/share/mihomo/：
                       #       config.sh     （「配置文件」页的导入/更新辅助脚本）
                       #       log.sh        （「状态」页的日志查看/清空辅助脚本）
                       #       autoupdate.sh（定时更新的计划任务管理脚本）
                       #       autorestart.sh（定时重启服务的计划任务管理脚本）
                       #       ui.sh        （外部面板下载安装器）
                       #       tproxy-gen.sh（「透明代理」页参数 → 生成 tproxy.sh / clash.nft）
                       # 透明代理规则文件在 /etc/mihomo/（由 tproxy-gen.sh 从 uci mihomo.tproxy 生成）：
                       #       tproxy.sh    （fwmark 策略路由脚本）
                       #       clash.nft    （nft 规则，独立表 inet clash）
```

`.ci/prune-releases.sh` 是发版后裁剪旧 Release 的脚本（只保留最新 5 个），由 `build.yml` 自动调用。

面向 OpenWrt 25 的原生 mihomo 构建（APK 包格式），自带 procd init 脚本与 uci 配置；打包时自动下载 [Loyalsoldier](https://github.com/Loyalsoldier/geoip) 的 `Country.mmdb`，安装即含，无需首次运行在线下载。

## 安装

前置要求：OpenWrt 25.12.2+，并了解 [mihomo 配置](https://wiki.metacubex.one/config/) 的基本写法。

两个包需配套安装（LuCI 界面直接操作本项目的 uci 配置、init.d 命令与透明代理脚本，不兼容其他来源的 mihomo）：

```
$ apk add --allow-untrusted mihomo-1.19.34-r2_x86_64.apk luci-app-mihomo-1.1-r10.apk
```

APK 会自动安装 kmod-tun、kmod-inet-diag、kmod-netlink-diag 等内核依赖；luci-app-mihomo 与架构无关（文件名不带架构后缀），两个架构通用。全部版本见 [Releases](https://github.com/hahaher123/openwrt-mihomo/releases)。

## Country.mmdb

`/etc/mihomo/Country.mmdb` 在打包时从 [Loyalsoldier/geoip](https://github.com/Loyalsoldier/geoip) 下载并随包发布，安装即含，无需首次运行在线下载；之后由 mihomo 自己按 `geo-auto-update` 更新。`geodata-mode: false`（默认）时 GEOIP 规则读的就是它。

## LuCI 界面

服务 → Mihomo，五个页面：

| 页面 | 功能 |
| --- | --- |
| 运行状态 | 服务状态 / PID / 开机自启 / 程序版本（5 秒刷新）；一键启停；运行日志面板（最新 200 行、可逐页上翻回查到日志开头、日志存放位置与文件大小、可清空、可改上限） |
| 运行参数 | 编辑 `/etc/config/mihomo`：enabled、conffile、workdir、user、ifaces、日志开关、dashboard；保存并应用即重启生效 |
| 透明代理 | 开关透明代理（启动前加载策略路由与 nft 规则，停止时移除）；关键参数表单（REDIRECT/TPROXY 端口、fwmark、路由表号、代理 IP 段、私有 IP 段）一键应用/重置为初始设置，规则文件由参数自动生成；一键检查规则状态 |
| 配置文件 | 列出 / 编辑 / 校验 / 切换 / 删除 workdir 下的配置文件；远程导入订阅；上传本地配置文件；模版转换与 per-profile 覆写；更新订阅与定时更新订阅 |
| 后台管理 | 内嵌 external-ui 仪表盘（metacubexd / yacd 等），默认走同源反代 `/mihomo-ui/`（nginx locations 随包自带，http/https 自适应，https 下不被浏览器混合内容策略拦截）；可在「运行参数」页改回直连地址（如 `http://<路由器>:9090/ui`） |

**启动输出与排障**（`/etc/init.d/mihomo`）：

- 进度走 stdout、错误走 stderr，手工执行直接可见；被脚本 / cron 调用时可自行 `2>&1 | logger -t xxx`
- 错误同时写 syslog（标签 `mihomo`），开机阶段 stdout 无去处时也能在 `logread` 里查到
- **mihomo 进程输出默认写入日志文件**（`log_file`，默认 `/var/log/mihomo.log`），不写系统日志（`log_stdout`/`log_stderr` 默认 0）：mihomo 每个连接都打一行 info 日志，转发会刷满 `logread`。写文件还能保留历史，重启 LuCI 或换浏览器登录后仍可回查
- 默认路径 `/var/log/mihomo.log` 在 `/tmp`（内存盘）上：重启后清空、不磨损 flash；要跨重启保留可改到 `/etc/mihomo/` 下的路径（会写 flash，慎用）
- 日志面板默认显示最新 200 行；点「加载更早的日志」逐页前插，可一直翻到日志开头，「回到最新」恢复跟随。翻历史时自动暂停刷新（否则新写入的日志会把正在看的内容顶走），日志被裁剪后自动退回最新
- 日志文件超过 `log_max_kb`（默认 1024 KB）时只保留最新部分：服务启动时裁剪一次，日志面板每次刷新也会检查一次。清空与改上限都在「运行状态」页的日志面板里操作，改上限不重启服务
- 想彻底不落盘：把 `log_file` 设为 `/dev/null`（启动命令会退回直连启动，不再经过 `sh -c` 重定向）
- **启动失败返回非 0**（经 `service_started` 钩子带出，rc.common 不会再把它吃成 0），因此 `restart && 后续动作` 与 cron 判断都可信
- 启动前用 `mihomo -t` 校验配置：失败只打印 mihomo 的错误行并放弃启动，避免 procd 反复 respawn 刷屏；临时跳过校验 `uci set mihomo.main.config_test=0`（或环境变量 `MIHOMO_SKIP_CONFIG_TEST=1`）
- `/etc/init.d/mihomo diag`：一次打印二进制版本、uci 全部取值、关键文件（含缺失项）、procd 状态与最近日志
- 二进制可用环境变量 `MIHOMO_BIN` 顶替，便于拿开发版试启动

**配置文件页要点**：

- **校验先行**：保存 / 保存并重启 / 远程导入都先用 `mihomo -t` 校验（参数与服务启动一致，在 `/tmp` 进行），不通过不写盘；配置文件权限 `0600`（含订阅凭据）
- **远程导入**：下载到 `/tmp` → 校验 → 安装，任何一步失败不落盘、不覆盖同名文件；gzip / base64 订阅自动解码
- **上传与删除**：上传本机 `.yaml` 走与保存相同的分块暂存 + 校验链路，同名覆盖前先确认；删除在页面确认后执行，当前生效的配置一律拒删，文件与其订阅链接记录一并移除
- **模版转换（订阅转换）**：每个配置文件可绑定一份「模版」（`config.sh template`，随包内置五份（经典分组 / 完整分流 ACL4SSR 增强 / 流媒体与 AI 分流 / 负载均衡 / 精简分组），也可放 `<workdir>/templates/` 自建）。应用模版 = 保留服务器（proxies / proxy-providers）与 dns / sniffer 等其余段落，把 `proxy-groups` / `rules` 整体重写成模版定义的分组与规则——地区组用 `include-all: true` + 正则 `filter` 自动收节点；dns 里 `#组名` 出站后缀同步重写为模版主组（防 DNS 环路）。**注意 `rule-providers` 段：模版含该段则整体替换，模版不含则把目标原有的 `rule-providers` 删除**（因为模版规则不使用它）——如果原配置依赖 rule-provider 规则，请改用自带 `rules` 的模版或提前合并到覆写里。页面点「应用模版」时会**自动写入模版绑定**（`template_map`），这样下次「更新订阅」也按同一模版重写组与规则，不会出现"应用后一更新就被冲掉"；只想改绑定不改当前文件可单独点「保存模版绑定」。转换与手动更新走同一套校验链路，`mihomo -t` 不通过不落盘。内置模板的规则统一按「gfw 被墙域名置顶 → 私有网络直连 → 广告拦截（成人内容不拦截）→ 国内可直连前置（游戏下载/国区游戏/BT/系统更新/NTP）→ 业务分流 → 国内域名与 IP 直连 → 漏网之鱼兜底」排序，全部为 GEOSITE/GEOIP 内联、无外部 ruleset 依赖；所用 tag 均为设备 `v2ray-geosite.dat` 实存项（缺项会被 mihomo 静默跳过，故新增规则前须比对本地 geosite.dat 白名单）
- **per-profile 覆写（Verge Merge 语义）**：每个配置文件可有一份独立覆写文件 `<workdir>/overrides/<配置名>.yaml`（LuCI 页面直接编辑）：`<键>` 整段替换、`prepend-<键>` 插到列表最前、`append-<键>` 追加到列表最后（注意 rules 以 MATCH 结尾时追加在其后的条目不会生效；覆写条目与目标已有同内容条目自动去重，重复应用不会翻倍；插入时缩进自动重排到目标列表的缩进）。留空保存即停用。覆写在模版之后执行、优先级最高，结果同样过 `mihomo -t`。「保存覆写」后点「应用覆写」可立即生效（不拉订阅、不做模版转换，直接改写该配置并按需重启）——这是无订阅链接的本地配置让覆写生效的主路径
- **更新订阅 / 定时更新订阅**：按订阅重拉后只提取 `proxies`（订阅只提供服务器），组与规则按来源生成——绑定了模版的配置走模版转换，未绑定的沿用订阅自带 `proxy-groups`（旧行为）；最后应用该配置的覆写文件。与本地一致时不写盘不重启，有变化才写入并重启服务。订阅链接记录在 `<workdir>/sources`，更新无需重填。定时更新即把同一流程挂为 cron（只写在页面管理的标记块里，不影响手工 crontab）；**目标固定为当前生效配置**（`uci mihomo.main.conffile`），计划任务只写一个 `@current` 标记，运行时解析出当时的生效配置——切换「设为当前配置」后定时更新自动跟随，不会出现「更新了 A、服务却跑 B」的错配。订阅链接按生效配置的文件名从 `sources` 取，切换配置时来源自动跟随；目标没有记录链接时拒绝启用。结果写入系统日志（标签 `mihomo-autoupdate`）
- **定时重启服务**：低峰时段自动 `restart` mihomo（释放连接状态与内存），同一套 cron 标记块机制，不影响手工 crontab 与定时更新任务

> [!NOTE]
> 导入 / 更新依赖路由器能直连订阅地址；若订阅需经代理访问，请先配置好网络出口。下载优先用 `curl`（超时与重试内置），失败原因会归纳为一句中文提示；若返回的是网页或 `ss:// vmess://` 节点列表，请改用机场的 Clash 订阅地址（常见做法是链接后加 `&flag=clash`）。

### HTTPS 环境说明（后台管理完整功能）

完整功能 = LuCI「后台管理」页的内嵌仪表盘在 http/https 下都能直接用并连上 API，依赖 **nginx 链路**（`nginx-ssl` + `luci-nginx`）：

- **本包自带反代**：`/etc/nginx/conf.d/luci-app-mihomo.locations` 把 `/mihomo-ui/` 反代到 `127.0.0.1:9090/ui/`，并把 mihomo 的 REST/WS 根端点（`/version`、`/configs`、`/proxies`、`/traffic`、`/logs` 等）转发到 9090——后者是必需的：metacubexd 面板的后端地址留空时回落 `window.location.origin`，API 请求会直接打到 nginx 根路径。文件被 `_lan` server 的 `include conf.d/*.locations` 引入，80 / 443 同份生效；uci-defaults 在安装/升级后自动 restart nginx。
- **默认入口**：uci-defaults 首次安装把 `mihomo.main.dashboard` 设为 `/mihomo-ui/`（已在「运行参数」自定义过则不动；uhttpd 环境没有 nginx，跳过不写）。
- **面板内连后端**（一次即可，面板存在 localStorage）：metacubexd「设置」→ 后端地址填 `https://<路由器地址>`（走 nginx 443，**不要填 `:9090`**——external-controller 只讲 HTTP 不讲 TLS，`https://…:9090` 握手必败），密钥填 `/etc/mihomo/config.yaml` 里的 `secret`。
- **uhttpd 链路**：反代与默认值均不生效，dashboard 保持默认 `http://<路由器>:9090/ui` 直连，页面走 http 时内嵌可用；走 https 会被浏览器混合内容拦截，属预期。

## 透明代理（nft REDIRECT + TPROXY 混合模式）

**不使用 TUN 模式**，不需要 `tun:` 配置块与 `auto-redirect`：init.d 在 mihomo 启动前加载 `/etc/mihomo/clash.nft`（独立表 `inet clash`），服务停止时自动移除，转发流量与路由器自身流量均覆盖：

| 流量 | 处理方式 | 落点 |
|---|---|---|
| 转发 TCP（prerouting） | nat 链 `redirect` | `redir-port` **7893** |
| 转发 UDP（filter prerouting） | `tproxy` + fwmark `0x100` | `tproxy-port` **7894** |
| 本机 TCP / UDP | 同上，经 output 链进入 | 7893 / 7894 |

`/etc/mihomo/config.yaml` 必须同时启用两个入口端口，且与 `clash.nft` 保持一致：

```yaml
redir-port: 7893    # TCP REDIRECT 入口
tproxy-port: 7894   # UDP TPROXY 入口（两端口不能相同，绑同口会报 Address already in use）
```

- **不要启用 `tun:`**，也不要保留旧版 fw4 include `/etc/nftables.d/11-clash.nft`——都会与独立表重复改写路由 / 流量
- 分流由 `proxy_ip` 集合决定：默认含 fake-ip 段 `198.18.0.0/16`，配合 `dns.enhanced-mode: fake-ip` 自动捕获；按真实 IP 分流需在「透明代理」页把目标网段加入代理 IP 段
- 规则文件由「透明代理」页参数自动生成（uci `mihomo.tproxy`）：手工修改 `tproxy.sh` / `clash.nft` 会被「应用参数」覆盖；`block_ip6`（v6 封锁段）不开放编辑
- 排查：nft 加载是**整体原子操作**，任意一行报错则整个文件不生效；`nft list table inet clash` 的 packets 计数为 0 说明流量未匹配

### 分流 DNS 配置方式（透明代理的前提）

透明代理只认目标 IP：CN 域名若也被解析成 fake-ip，会被错误地推进代理。因此需要 mosdns / oxidns 等分流 DNS 把「哪个域名问谁」分好，再由 fake-ip + `proxy_ip` 集合完成捕获：

```text
客户端 ──→ 分流 DNS (oxidns/mosdns)
            ├── CN 域名        → 普通 DNS (运营商/公共 DNS)，返回真实 IP → 不匹配 proxy_ip → 直连
            └── 代理域名(gfw列表) → mihomo Fake-ip DNS，返回 198.18.x.x → 命中 proxy_ip → 进代理
```

需要的三处配置：

1. **mihomo**（config.yaml）：开启 Fake-ip DNS 并监听一个供分流 DNS 转发的端口

   ```yaml
   dns:
     enable: true
     enhanced-mode: fake-ip
     fake-ip-range: 198.18.0.0/16   # 须与 clash.nft 的 proxy_ip 集合对应
     listen: 0.0.0.0:1053           # 分流 DNS 转发代理域名到这里
     fake-ip-filter:                # 不该拿假 IP 的域名按需排除
       - '+.lan'
   ```

2. **分流 DNS**（oxidns 为例）：代理域名列表（如 gfw 列表）转发到 mihomo 的 DNS 监听端口，CN/默认流量走普通 DNS。mosdns 同理，把 gfw 队列的 forward 指向 `mihomo DNS 端口` 即可

3. **透明代理**：确认「透明代理」页的代理 IP 段含 fake-ip 段 `198.18.0.0/16`（默认已含）；REDIRECT/TPROXY 端口与 mihomo 的 `redir-port` / `tproxy-port` 一致（页面「应用参数」即生成并加载规则）

更多用法见原作者的 [gist 笔记](https://gist.github.com/douglarek/99fb8d7f30fac2a6d2e9a32a47296e30)。

## 构建

本仓库不在任何 feed 中，用 git clone 取源码，在 OpenWrt 25.12.2 SDK 中构建（与 CI 步骤一致）：

```sh
git clone https://github.com/hahaher123/openwrt-mihomo
# 下载对应架构的 SDK（https://downloads.openwrt.org/releases/25.12.2/targets/）并解压，进入 SDK 根目录

./scripts/feeds update -a
./scripts/feeds install -a
cp -a /path/to/openwrt-mihomo/mihomo /path/to/openwrt-mihomo/luci-app-mihomo package/
make defconfig    # 或用发行版 targets 页的 config.buildinfo 作为 .config

make package/mihomo/{download,check} FIXUP=1 V=s   # 预取地理数据库（Download/ 块）
make package/luci-app-mihomo/compile V=s           # 硬依赖 +mihomo，自动先编译 mihomo
```

> [!IMPORTANT]
> 2024 年 11 月起 OpenWrt 默认使用 apk 包管理器，本仓库仅支持构建 APK 包，不再支持 IPK。

## 发布

推送 main 且**任一 Makefile 的版本号**（`PKG_VERSION` / `PKG_RELEASE`）变化时，自动构建并发布 Release（按 tag 判重，同版本不重复构建）；也可在 [Actions → Build and release Mihomo APK](https://github.com/hahaher123/openwrt-mihomo/actions/workflows/build.yml) 手动 Run workflow 重跑（勾选 force 可在版本未变时强制重建并覆盖资产）。产物含 x86_64 与 aarch64_generic 两个架构。

- **tag 规则**：`v<mihomo 版本>-r<修订>-luci<LuCI 版本>-r<修订>`，当前对应 `v1.19.34-r2-luci1.1-r10`
- **版本号约定**：修 bug / 调整已安装文件只升 `PKG_RELEASE`；新增功能或跟进上游版本升 `PKG_VERSION` 并把 `PKG_RELEASE` 重置为 `1`；只改文档或 CI 不动版本号
- **Release 保留策略**：只保留最新 **5** 个 Release，更旧的连同其 APK 资产自动删除（git tag 保留，故历史版本仍可追溯、可按 tag 自行构建）。清理由每次发版后自动执行，无需人工干预；需要单独补跑时用 [Actions → Prune old releases](https://github.com/hahaher123/openwrt-mihomo/actions/workflows/prune-releases.yml)（不触发构建，可指定保留数量）
- **上游自动跟进**：每周一 10:17（北京时间）探测 MetaCubeX/mihomo 的最新正式版，高于当前 `PKG_VERSION` 时自动升版本、推送并触发构建发布

上游原版构建产物见 [douglarek/vanilla-mihomo releases](https://github.com/douglarek/vanilla-mihomo/releases)。
