# [BUG] [24.10.x] 高性能 FullconeNAT(BRCM) 对特定目标 UDP 新流偶发不做 SNAT，私网源地址直接出 WAN

## 环境

| 项 | 值 |
|---|---|
| 系统 | iStoreOS 24.10.8（BUILD_ID 2026073111） |
| 内核 | 6.6.144（kernel 6.6.144~50daf8372d971124fb3519e8d87e02ae-r1） |
| 平台 | x86_64，QEMU Standard PC（Q35 + ICH9, 2009），宿主机 Intel N100 |
| firewall4 | 2024.12.18~18fc0ead-r2 |
| nftables | 1.1.1（nftables-json 1.1.1-r2） |
| WAN | 中国电信 PPPoE 拨号，公网 IP（无 CGNAT），接口 `pppoe-wan` |
| LAN | br-lan 单网段 192.168.8.0/24，WiFi AP 桥接 |
| NAT 设置 | 默认"高性能"fullcone（fw4 `masquerade fullcone`，uci `firewall.@defaults[0].fullcone='2'`） |
| 其他运行服务 | miniupnpd、docker（172.17.x 网桥）、路由器本机 zerotier-one |

受影响流量特征（受控实验证实）：**`目标 IP = 特定公网 UDP 服务` 且 `目标端口 = 9993/28884/53447`（ZeroTier 根服务器）** 的 LAN 发起新建 UDP 流，约 60% 概率不做 SNAT 直接从 WAN 口发出。

## 现象

LAN 内所有设备（Android / iOS / Linux / 路由器本机）的 ZeroTier 客户端无法连接自建根服务器（124.222.91.224），表现为永远收不到根服务器回包。抓包发现根因是**路由器对部分出站 UDP 流没有做源地址转换**，WAN 口出现 RFC1918 私网源地址（192.168.8.x），对端无法回包。

```
pppoe-wan 抓包（出方向）——正常流 vs 坏流：
  正常: IP 122.193.195.143.40775 > 124.222.91.224.9993   ← SNAT 正常
  坏流: IP 192.168.8.190.9994     > 124.222.91.224.9993   ← 私网源直接出公网!
  坏流: IP 192.168.8.211.9993     > 124.222.91.224.53447  ← 私网源直接出公网!
```

同一台设备、同一时刻，发往其他目标的 UDP 流 SNAT 完全正常（P2P 直连流、DNS、其他业务均不受影响），问题只命中特定目标。

## 受控复现

从 LAN 设备以**每次不同的源端口**向三个目标各发 45 条新建 UDP 流，统计 WAN 口出现私网源的比例：

| 组 | 目标 | 泄漏率 |
|---|---|---|
| A | 124.222.91.224:9993 | **27/45（60%）** |
| B | 124.222.91.224:40000 | 0/45 |
| C | 1.1.1.1:9993 | 0/45 |

复现要点：

1. 触发与**目标 IP + 目标端口组合**相关，与源设备、源端口无关（9993、9994、随机高位端口全部命中过）
2. 间歇性；运行一段时间（conntrack 里已有该方向的表项/长流）后概率明显升高，冷启动初期较难触发——疑似 NAT 表项预分配冲突
3. 复现命令示例（LAN 侧 Linux 设备）：
   ```sh
   for i in $(seq 1 45); do echo x | nc -u -w1 -p $((20000+i)) 124.222.91.224 9993; sleep 0.2; done
   # 同时在路由器上: tcpdump -ni pppoe-wan "udp and dst host 124.222.91.224"
   # 观察 src 为 192.168.x.x 的包
   ```

## 证据

### 1. 坏表项：second tuple 未建立反向翻译

```
ipv4 2 udp 17 54 src=192.168.8.229 dst=124.222.91.224 sport=60743 dport=53447 \
  packets=2 bytes=221 [UNREPLIED] \
  src=124.222.91.224 dst=192.168.8.229 sport=53447 dport=60743 packets=0 bytes=0
                ^^^^ second tuple dst 是私网 = 没有生成 SNAT 反向翻译
```

健康流对照（同机同时刻、其他目标）：second tuple `dst=122.193.195.143`（WAN IP）且很快变为 ASSURED。

### 2. 坏流上观察到 BCM-NAT helper 绑定

问题持续期间，部分坏表项带 `helper=BCM-NAT` 标记且 `use>0`，此时 `conntrack -D` 无法删除该表项（直到设备停止发包表项超时）。冷启动后新出现的坏表项不一定带 helper 标记，但泄漏行为相同。

### 3. 规则层救不回来：所有 nat 链被跳过

- fw4 默认 srcnat 链：坏流方向的包 **0 命中**
- 新建独立 nft 表、在 postrouting 挂**任意优先级**的显式 `snat ip to ...` 规则：同样 **0 命中**
- nftrace 显示包在 prerouting 之后不再进入任何 nat 链（NAT 已被标记完成）
- 在 prerouting 优先级挂 `snat` 语句：内核直接报 Not supported

结论：该路径上 SNAT 决策发生在用户可配置的 nat 链之前，分配失败时**空翻译放行**而不是回退到常规 nat 链。

### 4. workaround 验证（反向证明 bug 在 NAT 引擎）

对受影响流在 `raw` 表打 `notrack` 跳过连接跟踪后，用 **filter 链 + payload 改写**手工完成 SNAT（postrouting `ip saddr set <WAN_IP>` + `udp sport set` + `udp checksum set 0`），回包用 filter 链 prerouting 反向改写——全链路立即恢复正常且长期稳定。同一套设备、同一目标端口，绕过 conntrack/NAT 引擎后 100% 正常，进一步排除链路/运营商/对端因素。

## 影响

- 受影响流的对外通信完全中断（对端无法回包到私网地址）
- 任何 UDP 业务只要命中该"目标 IP:端口与既有表项冲突"的条件就会中招，ZeroTier 只是典型场景（多客户端长期保持对同一 `IP:端口` 的流，最容易积累冲突）
- 影响所有 LAN 设备与路由器本机流量

## 临时规避（供其他用户参考）

对必须走通的目标方向，用 nftables filter 链手工 NAT 绕过（不影响其他流量）：

```sh
nft add table inet ztnat
nft "add chain inet ztnat prerouting  { type filter hook prerouting  priority -300 ; }"
nft "add chain inet ztnat postrouting { type filter hook postrouting priority -150 ; }"
# 出向: notrack 跳过 NAT 引擎
nft add rule inet ztnat prerouting iif br-lan ip saddr <LAN_IP> ip daddr <DST_IP> \
  udp sport 9993 udp dport 9993 notrack
# 出向改写源 (必须在 postrouting; prerouting 改源会触发 martian 检查丢包)
nft add rule inet ztnat postrouting ip saddr <LAN_IP> ip daddr <DST_IP> \
  udp sport 9993 oifname pppoe-wan ip saddr set <WAN_IP> udp sport set <MAP_PORT> udp checksum set 0
# 回向改写 + notrack 回包需独立放行
nft add rule inet ztnat prerouting iif pppoe-wan ip saddr <DST_IP> ip daddr <WAN_IP> \
  udp sport 9993 udp dport <MAP_PORT> ip daddr set <LAN_IP> udp dport set 9993 udp checksum set 0 notrack
nft add rule inet ztnat prerouting ... # forward accept 链同理
```

## 关联

- [Discussion #2228](https://github.com/istoreos/istoreos/discussions/2228)：24.10 移植 nftables 版 BRCM-FullconeNAT 的说明（本 bug 应与该移植相关）
- [Issue #2879](https://github.com/istoreos/istoreos/issues/2879)：fullcone 对外部新连接 DNAT 行为异常（同样指向 fullcone 引擎表项分配问题）
- [Issue #2636](https://github.com/istoreos/istoreos/issues/2636)：端口转发源 IP 相关

---

*环境与证据均可提供进一步抓包/nftrace 原始输出。*
