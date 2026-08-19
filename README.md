# udp_limit — UDP 每客户端出站限速脚本

一个 Bash 脚本，用于在 Linux 服务器上对**指定 UDP 端口**做**出站**限速，
且限速粒度为**每客户端独立**（按目标 IP 区分，每个客户端各自享有一个速率上限，互不影响）。

基于 Linux 自带的 `tc`（HTB 队列）+ `u32` 过滤器实现，不依赖 iptables/nftables。

## 原理

```
UDP 出站流量
  └─ 匹配「源端口 = 目标端口」(u32: ip protocol 17 + ip sport)
       └─ 按「目标 IP」哈希分桶 (hashkey mask 0x3ff at 16, 1024 桶)
            └─ 每个桶一个 HTB 类，速率 = 你设定的上限
```

- 出站（服务器 → 客户端）匹配 `sport`。
- 每客户端 = 按目标 IP 哈希分桶，每个桶独立限速。
- 1024 个桶，客户端较少时碰撞概率极低（两个客户端哈希到同一桶才会共享速率）。

## 依赖

- Linux（内核支持 HTB 与 u32，Debian/Ubuntu/CentOS 均可）
- `iproute2`（提供 `tc` 和 `ip`），Debian 系一般自带
- root 权限

## 安装

```bash
# 下载脚本（或直接把 udp_limit.sh 上传到服务器）
curl -fsSL https://raw.githubusercontent.com/ffhmfd/udp-port-limiter/main/udp_limit.sh -o /usr/local/bin/udp_limit
chmod +x /usr/local/bin/udp_limit
```

## 使用

### 交互式菜单

```bash
sudo udp_limit
```

按提示选择「添加/修改端口限速」，输入端口号和速率即可，可随时更改。

### 命令行

```bash
sudo udp_limit add 8882 125mbps     # 对 8882 端口限速 125Mbps（每客户端）
sudo udp_limit add 8883 125mbps     # 继续添加 8883
sudo udp_limit list                 # 查看当前规则
sudo udp_limit status               # 查看实时限速统计
sudo udp_limit del 8882             # 删除 8882 的限速
sudo udp_limit clear                # 清空所有规则
```

速率格式支持：`125mbps` / `125mbit` / `125M` / `1024kbit` / `1gbit` / `125`（裸数字视为 Mbps）。

## 开机自启（systemd）

脚本会把规则写入 `/etc/udp_limit/rules.conf`。如需重启后自动恢复，创建 systemd 服务：

```bash
cat > /etc/systemd/system/udp-limit.service <<'EOF'
[Unit]
Description=UDP per-client egress rate limiter
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/udp_limit apply

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now udp-limit.service
```

## 注意事项

- 仅限制**出站**（服务器发往客户端）方向；如需限制入站方向需要 IFB，本脚本不包含。
- 每客户端通过「目标 IP 哈希分桶」实现，严格意义上两个哈希到同一桶的客户端会共享该桶速率（1024 桶下概率极低）。
- `add`/`del` 会整体重建 tc 规则，期间有极短暂的瞬时窗口（毫秒级）。
- 运行 `clear` 会恢复系统默认队列（`net.core.default_qdisc`）。
