# 家里路由器 NAT 故障排查与修复

> 2026-11-01/02 定案。iStoreOS 内核 NAT bug 导致全家设备连不上自建 ZeroTier 行星服务器。
> 本文记录根因分析、修复方案全量代码、证伪清单与维护指南。

## 1. 现象

- 家里 WiFi 下所有设备（iOS / Android / Linux / 路由器自身）的 ZeroTier 客户端卡在"连接服务器"状态，`zt listpeers` 中 PLANET 行 latency 为 `-1`（从未收到行星回复）
- 蜂窝网络下一切正常
- 间歇性发作，与设备型号、源端口无关

环境拓扑：

```
光猫(桥接) → iStoreOS 24.10.8 (QEMU VM on N100, 拨号+DHCP+fullcone NAT)
           → WiFi AP (桥接模式) → 全家设备
行星 = 腾讯云 Lighthouse 124.222.91.224 (9993/28884/53447/UDP)
```

## 2. 根因分析

### 2.1 直接原因

iStoreOS 24.10.8 内核编译进了 **Broadcom BCM-NAT 硬件加速 patch** 和 fullcone patch（直接编入 nf_nat 核心，无模块、无运行时开关）。该 patch 对**发往 `124.222.91.224` 的 9993/28884/53447 端口组合**的新建 UDP 流做 SNAT 端口预分配时，因五元组空间已有"污染"结构而分配失败，此时**空翻译放行**——包不做任何 NAT 直接从 WAN 口发出：

```
正常流: 192.168.8.116:9993 → planet:9993   出 WAN 后源 = 122.193.195.143:x  ✓
坏流:   192.168.8.116:9993 → planet:9993   出 WAN 后源 = 192.168.8.116     ✗ 私网源直出公网
```

行星收到源地址为私网 IP 的包，回包无从投递 → 路由器上表现为 `[UNREPLIED]` 坏表项 → 客户端永远收不到 HELLO 回复。

### 2.2 为什么规则层无解（关键链路）

坏流的 conntrack 表项带 `helper=BCM-NAT` 标记，且 **patch 在 prerouting 阶段就已置 NAT_DONE**——这意味着：

- 后续**所有** nat 链（fw4 的 dstnat/srcnat，以及任何自建 nft 表、任何优先级的显式 snat 规则）全部被跳过
- nftrace 实测：全新五元组流的显式 SNAT 规则 **0 命中**，包照旧空翻译
- 被 helper 引用（`use>0`）的坏表项 `conntrack -D` 删不掉

### 2.3 受控实验证据

| 实验 | 泄漏率 | 结论 |
|---|---|---|
| A: 发往 planet:9993 | 27/45 流泄漏 | 触发 |
| B: 发往 planet:40000 | 0/45 | 同 IP 不同端口不触发 |
| C: 发往 1.1.1.1:9993 | 0/45 | 同端口不同 IP 不触发 |

→ 触发条件是 **目的 IP + 目的端口组合**，间歇性，与源设备/源端口无关。电信线路、光猫、WiFi AP、设备本身全部洗清（此前"电信清洗 UDP"的结论系误判）。

### 2.4 案中案：`.220` IP 冲突（独立故障，同晚排除）

删 DHCP 保留后 dnsmasq 把仍在被占用的 `.220`（旧租约未过期）重新分配给另一台 VM，两台设备抢答 ARP 导致局域网分裂。与 NAT bug 无关。修复：删除多余 VM + 死租约清理 + 重新加 DHCP 保留。

## 3. 解决方案：三层自愈系统

既然 NAT 引擎对该方向不可救药，就**完全绕开它**——用 nftables filter 链手写 NAT（filter 链不受 NAT_DONE 影响），配合自动发现监控。

### 3.1 架构

```mermaid
flowchart LR
    subgraph 出向
        A[设备 9993/9994] -->|prerouting -300<br/>notrack 跳过坏引擎| B[postrouting -150<br/>改源为 WAN IP<br/>sport→固定映射端口]
        B --> C[planet]
    end
    subgraph 回向
        C -->|回包 WAN:映射端口| D[prerouting -300<br/>改目标为设备 IP:原端口]
        D --> E[ztnat forward -10<br/>accept]
        E --> F[fw4 forward<br/>ztnat-planet-return 规则 accept]
        F --> G[设备]
    end
    H[ztnat-watch<br/>cron 每分钟] -.扫描 conntrack 坏流<br/>自动登记新设备.-> B
```

### 3.2 `/etc/ztnat.sh`（手写 NAT，rc.local 自启）

```sh
#!/bin/sh
# 绕过 iStoreOS 内核 BCM-NAT patch 的 planet 方向 SNAT 空翻译 bug
# 机制: raw(-300) notrack 跳过坏引擎; 出向 postrouting(-150) 改写源
#       (prerouting 改源会触发 martian 检查被丢); 回向 prerouting 改写目标
# 维护: 新增设备 = 底部加一行 add_dev <lan_ip> <wan_a> <wan_b> (端口全局唯一)
#       ztnat-watch 会自动发现受害设备并追加登记; WAN 重拨经 hotplug 重建

WAN_IP=$(ip -4 addr show pppoe-wan 2>/dev/null | grep inet | awk '{print $2}' | cut -d/ -f1)
[ -z "$WAN_IP" ] && exit 1
PLANET=124.222.91.224

nft delete table inet ztnat 2>/dev/null
nft add table inet ztnat
nft "add chain inet ztnat prerouting { type filter hook prerouting priority -300 ; }"
nft "add chain inet ztnat postrouting { type filter hook postrouting priority -150 ; }"
nft "add chain inet ztnat forward { type filter hook forward priority -10 ; }"

add_dev() {
    lan_ip=$1; wan_a=$2; wan_b=$3
    # 出向 notrack: 跳过坏 NAT 引擎
    nft add rule inet ztnat prerouting iif "br-lan" ip saddr "$lan_ip" ip daddr $PLANET udp sport "{ 9993, 9994 }" udp dport "{ 9993, 28884, 53447 }" notrack counter
    # 出向改写: 9993->wan_a, 9994->wan_b
    nft add rule inet ztnat postrouting ip saddr "$lan_ip" ip daddr $PLANET udp sport 9993 oifname "pppoe-wan" ip saddr set $WAN_IP udp sport set "$wan_a" udp checksum set 0 counter
    nft add rule inet ztnat postrouting ip saddr "$lan_ip" ip daddr $PLANET udp sport 9994 oifname "pppoe-wan" ip saddr set $WAN_IP udp sport set "$wan_b" udp checksum set 0 counter
    # 回向改写: 按 wan 端口送回设备对应源端口
    nft add rule inet ztnat prerouting iif "pppoe-wan" ip saddr $PLANET ip daddr $WAN_IP udp sport "{ 9993, 28884, 53447 }" udp dport "$wan_a" ip daddr set "$lan_ip" udp dport set 9993 udp checksum set 0 notrack counter
    nft add rule inet ztnat prerouting iif "pppoe-wan" ip saddr $PLANET ip daddr $WAN_IP udp sport "{ 9993, 28884, 53447 }" udp dport "$wan_b" ip daddr set "$lan_ip" udp dport set 9994 udp checksum set 0 notrack counter
    # notrack 回包不匹配 ct established, 需独立放行
    nft add rule inet ztnat forward iif "pppoe-wan" ip saddr $PLANET ip daddr "$lan_ip" udp dport "{ 9993, 9994 }" counter accept
}

add_dev 192.168.8.223 50013 50003   # vivo (planet-port, sport 9994)
add_dev 192.168.8.123 50015 50005   # iPhone 16 (planet-port, sport 9994)
# ... 其余设备由 ztnat-watch 自动追加 (50020 起自动分配)
```

### 3.3 `/etc/ztnat-watch.sh`（自愈监控，cron 每分钟）

```sh
#!/bin/sh
# 自动发现 bug 受害设备, 登记进 ztnat 并清坏表项。日志: /tmp/ztnat-watch.log
# 坏表项特征: planet 方向 UDP 流 second tuple dst 为私网(未做 SNAT);
#             已 notrack 的设备流不进 conntrack, 天然免检

PLANET=124.222.91.224
ZTNAT=/etc/ztnat.sh
LOG=/tmp/ztnat-watch.log
PORT_BASE=50020   # 自动分配区(手工区 50003-50019)

log() { echo "$(date +%m-%d\ %H:%M:%S) $*" >> $LOG; }

WAN_IP=$(ip -4 addr show pppoe-wan 2>/dev/null | grep inet | awk '{print $2}' | cut -d/ -f1)
[ -z "$WAN_IP" ] && exit 1

registered() { grep "^add_dev [0-9]" $ZTNAT | awk '{print $2}'; }

bad_ips=$(grep "dst=$PLANET" /proc/net/nf_conntrack 2>/dev/null | grep " udp " | grep -v "dst=$WAN_IP" | grep -oE "src=192\.168\.8\.[0-9]+" | sed 's/src=//' | sort -u)

[ -z "$bad_ips" ] && exit 0

for ip in $bad_ips; do
    if ! registered | grep -qFx "$ip"; then
        # 找未占用的 wan 端口对 (9993->a, 9994->b)
        port_a=$PORT_BASE
        while grep "^add_dev [0-9]" $ZTNAT | grep -qw "$port_a"; do port_a=$((port_a+2)); done
        port_b=$((port_a+1))
        while grep "^add_dev [0-9]" $ZTNAT | grep -qw "$port_b"; do port_b=$((port_b+2)); done
        awk -v new="add_dev $ip $port_a $port_b" '
            /^add_dev [0-9]/ { devs = devs $0 "\n"; next }
            { head = head $0 "\n" }
            END { printf "%s", head devs new "\n" }
        ' $ZTNAT > $ZTNAT.new && mv $ZTNAT.new $ZTNAT
        chmod +x $ZTNAT
        $ZTNAT >/dev/null 2>&1
        log "registered $ip -> wan:$port_a/$port_b (ztnat rebuilt)"
    fi
    # 清坏表项 (被 BCM-NAT helper 引用的删不动, 记 WARN 提示设备侧重启 ZT)
    before=$(grep -c "src=$ip dst=$PLANET" /proc/net/nf_conntrack 2>/dev/null)
    conntrack -D -s $ip -d $PLANET -p udp >/dev/null 2>&1
    after=$(grep -c "src=$ip dst=$PLANET" /proc/net/nf_conntrack 2>/dev/null)
    [ "$after" != "0" ] && [ "$after" = "$before" ] && log "WARN: $ip has $after ct held (BCM-NAT), ZT restart on device may help"
done
```

cron 注册（`/etc/crontabs/root`）：

```
* * * * * /etc/ztnat-watch.sh
```

### 3.4 fw4 原生放行规则（回包最终放行点）

**nft 的 accept verdict 只结束当前表，管不住同 hook 后续的 fw4 表**——notrack 回包无 ct 状态，不匹配 fw4 fullcone 放行（要求 `ct status dnat`），会落到 `handle_reject` 兜底被丢（nft monitor trace 实锤）。必须在 fw4 里加原生规则：

```sh
uci add firewall rule
uci set firewall.@rule[-1].name="ztnat-planet-return"
uci set firewall.@rule[-1].src="wan"
uci set firewall.@rule[-1].dest="lan"
uci set firewall.@rule[-1].proto="udp"
uci set firewall.@rule[-1].src_ip="124.222.91.224"
uci set firewall.@rule[-1].dest_port="9993 9994"
uci set firewall.@rule[-1].target="accept"
uci commit firewall && fw4 reload
```

### 3.5 部署位置全景

全部在路由器上，共 5 处：

```
/etc/ztnat.sh                    主修复脚本（nft 规则 + 设备名单）   rc.local 开机自启
/etc/ztnat-watch.sh              自愈监控脚本（shell）              cron 每分钟执行
/etc/crontabs/root               注册一行: * * * * * /etc/ztnat-watch.sh
/etc/hotplug.d/iface/99-ztnat    WAN 重拨（IP 变化）自动重建规则
uci firewall "ztnat-planet-return" 规则                            fw4 原生持久(见 3.4)
/tmp/ztnat-watch.log             watch 运行日志（运行时产物）
```

**watch 工作机制**（每次运行）：

```
读 /proc/net/nf_conntrack（内核连接跟踪表）
  → 找 planet 方向 UDP 流里"没做 SNAT"的坏表项（second tuple dst 是私网 IP）
  → 提取受害设备的内网 IP
     ├─ 该 IP 不在 ztnat 名单 → 自动追加 add_dev 到 /etc/ztnat.sh
     │                        → 重跑脚本重建 nft 规则（该设备从此走 notrack 通道）
     └─ 已在名单 → 跳过登记
  → conntrack -D 清坏表项（删不动的记 WARN，提示设备侧重启 ZT）
```

看它的工作痕迹：`ssh root@192.168.8.1 tail /tmp/ztnat-watch.log`，每行 `registered` 是一次自动纳新，`WARN` 是需要人工介入的信号。

## 4. 无效方案清单（勿再试）

| 方案 | 结果 |
|---|---|
| uci `fullcone=0` | 语义烧在内核，改规则无效 |
| 任意优先级 nat 链显式 snat | patch 在 prerouting 已置 NAT_DONE，全部跳过，0 命中 |
| prerouting 链插 snat 语句 | 内核报 Not supported |
| 删除"污染长流"、单独 `conntrack -D` | 只是重掷骰子，分钟级复发 |
| DNAT 网段级中转（改 dport 到行星 socat 49993→9993） | patch 预分配早于所有 nat 链，DNAT 0 命中，已证伪 |

## 5. 维护指南

### 5.1 新设备接入：无需任何配置

watch 每分钟扫描坏表项，新设备一旦撞上 bug（表现为卡"连接服务器"）会在 **1 分钟内自动登记**进 ztnat 并清除坏表项，随后自动连上。前提仅两条：

- 设备 ZT 客户端使用标准源端口（官方 ZT 绑 9993、planet-port 绑 9994——已覆盖；随机源端口的探测流坏掉无妨，不影响主路径）
- 若 watch 日志出现 WARN（ct 被 BCM-NAT 钉死删不动），在设备上重启一次 ZT 客户端即可

**注意**：app 长时间连接失败会陷入长退避（零发包的假死状态），表现为"网络好了也连不上"。处理：杀掉 app 重开。判断方法见 5.3。

### 5.2 换路由器

**分两种情况：**

1. **换成无此 bug 的路由器（大概率）**：这套系统是为 iStoreOS 特定内核 patch 打的补丁，新路由没有 bug 就**什么都不用配**。验证方法：新路由上跑
   ```sh
   grep "dst=124.222.91.224" /proc/net/nf_conntrack | grep " udp " | grep -v "dst=<WAN_IP>"
   ```
   若长时间为空，说明 NAT 健康，无需迁移。

2. **换同版本 iStoreOS**：迁移四个组件——
   ```
   /etc/ztnat.sh           (迁移时把自动登记的 add_dev 行一并带上)
   /etc/ztnat-watch.sh
   /etc/crontabs/root      (加一行 * * * * * /etc/ztnat-watch.sh)
   uci firewall 放行规则     (3.4 节命令重跑)
   /etc/rc.local + hotplug  (3.5 节)
   ```
   注意 `WAN_IF` 当前硬编码 `pppoe-wan`，新路由若非 PPPoE 拨号需改接口名。

### 5.3 观察命令（健康检查）

```sh
# 回向规则 counter 是否增长 (增长=行星回包在送达设备)
nft list table inet ztnat | grep "ip daddr set"

# watch 日志 (无 WARN=健康; registered 行=自动纳新)
tail /tmp/ztnat-watch.log

# 当前泄漏坏表项 (应只剩随机探测流, 主路径应为空)
grep "dst=124.222.91.224" /proc/net/nf_conntrack | grep " udp " | grep -v "dst=$(ip -4 addr show pppoe-wan | grep -oE 'inet [0-9.]+' | cut -d' ' -f2)"
```

### 5.4 补丁退役（回退路由版本 / 换路由后）

这套补丁随 bug 而生，bug 消失即应退役。回退 iStoreOS 版本或换路由后：

1. **先验证 bug 是否真的消失**（观察几天，命令应长期为空）：
   ```sh
   grep "dst=124.222.91.224" /proc/net/nf_conntrack | grep " udp " | grep -v "dst=<WAN_IP>"
   ```
2. **验证通过后按清单拆除**（顺序无关）：
   ```sh
   # 删两个脚本
   rm /etc/ztnat.sh /etc/ztnat-watch.sh /etc/hotplug.d/iface/99-ztnat
   # 删 cron 行
   sed -i '/ztnat-watch/d' /etc/crontabs/root && /etc/init.d/cron restart
   # 删 rc.local 里的 /etc/ztnat.sh 行
   # 删 fw4 放行规则
   uci delete firewall.@rule[-1]   # 找到 name=ztnat-planet-return 那条的索引
   uci commit firewall && fw4 reload
   # 清空残留 nft 表
   nft delete table inet ztnat
   ```
3. 拆完后全家设备杀掉 ZT 客户端重开一次（清掉设备侧的退避状态），确认全连即退役完成。

## 6. 踩坑记录（工程细节）

- 源改写不能放 prerouting：源=WAN IP 的包触发 martian 源检查（`accept_local=0`）被丢，必须放 postrouting（路由判定之后）
- `udp checksum set 0`：改写后 UDP 校验和失效，置 0（IPv4 合法）规避
- notrack 回包不匹配 ct established，必须独立 forward 放行
- nft terminal 语句（dnat/accept/snAT）后不能跟 counter/comment；counter 要放前面
- `/proc/net/nf_conntrack` 是多空格对齐格式，grep 模式不能假设单空格（`"^ipv4 2 udp"` 恒不匹配——watch v1 因此静默失效了一整晚）
- awk 重写配置文件的匹配模式必须精确到 `^add_dev [0-9]`，否则误捕函数定义行把脚本写坏
- conntrack 查询严禁 `| head` 截断——会漏关键表项造成误判
- "counter 在涨但 tcpdump 看不到包" → 直接上 `nft monitor trace`，一轮钉死丢包链路
- 行星服务器（腾讯云 Lighthouse）bind 不了公网映射 IP，无法从行星侧模拟回包测试
- zerotierfix 等官方客户端连的是官方 planet（50.7.x.x），不经过 bug 五元组，它"能连"不能作为对照证据

## 7. 长期根治

补丁绕过了 bug 但 bug 本体仍在。根治选项（按成本排序）：

1. 向 iStoreOS 提 issue（证据链：本文第 2 节 + nftrace 输出 + 受控实验数据）
2. 升级 iStoreOS 版本（确认内核 patch 更新）
3. 更换无 BCM-NAT patch 的路由系统（OpenWrt 官方版/ImmortalWrt 标准内核等）
