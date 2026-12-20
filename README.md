# luci-app-wifirelay

OpenWrt / ImmortalWrt 的 **无线中继** 插件（LuCI JS + rpcd-ucode，无编译步骤，`Architecture: all`）。

把本机设为无线中继：终端连本机的下行 Wi-Fi，**IP 由上级路由统一分配（与上级同网段）**，本机只做二层/伪桥接，不再 NAT 一层。

## 两种模式

| 模式 | 原理 | 适用 | 限制 |
|---|---|---|---|
| **relayd 伪桥接**（通用） | STA（`wwan`，DHCP 客户端）+ AP（`lan`）+ `relayd` 在 `lan` 与 `wwan` 之间代理转发 ARP / DHCP | 上级是任意品牌路由、原厂固件 | 用户态转发；**IPv6 不通**；单频中继同信道半速 |
| **WDS 真桥接**（4 地址） | STA 设 `wds=1` 直接并入 `br-lan`，AP 也在 `lan`；真正的二层桥 | 上级也是 OpenWrt/ImmortalWrt（或支持 4addr 的 WDS AP） | 上级 AP 也必须 `wds=1`；建议 WPA2-PSK；部分驱动/原厂固件不互通 |

两种模式共同的落地配置：

- 无线：`wireless.wifirelay_sta`（上行 STA）+ 可选的下行 AP `wireless.wifirelay_ap`（`network=lan`）；
  下行默认**不新建**（`down_enable=false`，沿用本机原有 AP），也可选择新建/覆盖一个独立 SSID 的下行 AP
- 网络：`lan` 改静态同网段地址（`ipaddr` 用 CIDR，如 `192.168.10.2/24`），`gateway` / `dns` 指向上级网关；删掉旧 `netmask`
  - relay 模式额外建 `network.wifirelay_wwan`（`proto dhcp`）与 `network.wifirelay_relay`（`proto relay`，`network` = `lan` + `wifirelay_wwan`），并把 `wifirelay_wwan` 加入防火墙 `wan` 区域
  - wds 模式不建 wwan / relay 接口
- DHCP：`dhcp.lan.ignore=1`，并把 `dhcpv4/dhcpv6/ra` 设为 `disabled`
- 接口停用规则：上行射频上原有的 STA/AP 一律停用（避免与 STA 抢信道）；**只有新建下行 AP 时**才停用所选下行射频上原有的 AP，
  「不设置下行」时其它射频上的原有 AP 全部保持原样（如 2.4G 原来的 OWRT-2.4G 继续广播，终端连它即可上网）；
  每次应用都会把非本插件接口的 `disabled` 状态先还原成首次应用前备份里的值，再套用上述规则（多次切换不会留下残留禁用）
- **首次应用前自动备份** `/etc/config/{wireless,network,dhcp,firewall}` 到 `/etc/wifirelay/stock/`，页面「还原为应用前配置」一键恢复

## 页面功能

菜单：**网络 → 无线中继**

- 顶部状态卡：当前模式、上级连接（SSID / 信号 / BSSID）、上级分配给 `wwan` 的地址、`relayd` 进程、本机管理地址与 LAN DHCP 状态、是否有备份、告警
- 任务进度：应用/还原由后台脚本执行，页面轮询并实时显示日志（管理 IP 变化后当前页面会断开，用新地址登录即可）
- 中继模式选择：两张模式卡片（relayd / WDS）
- ① 上行：上行射频、上级 SSID、**扫描附近 Wi-Fi**（`iwinfo <ifname> scan`，自动带出加密方式建议）、加密方式、密码
- ② 下行（可选）：处理方式下拉——**不设置下行（沿用本机现有 AP，默认）** 或 新建下行 AP（下行射频、SSID、加密方式、密码）
- ③ 管理地址：上级网关 IP、本机管理 IP、子网掩码（前缀选择）
- 只在 WDS 模式下出现的卡片：**允许 WDS 接入（本机作为上级）** —— 给本机所有启用的 AP 接口加/删 `wds=1`，方便上级也是 OpenWrt 时一键配对
- 操作：应用并重启网络 / 还原为应用前配置 / 刷新状态

## 目录结构

```
luci-app-wifirelay/
├── src/                              ← 唯一源码（改这里）
│   ├── Makefile                      OpenWrt 包 Makefile（云编译用）
│   ├── README.md
│   ├── root/                         -> 安装到 /
│   │   ├── usr/share/luci/menu.d/luci-app-wifirelay.json
│   │   ├── usr/share/rpcd/acl.d/luci-app-wifirelay.json
│   │   └── usr/share/rpcd/ucode/luci.wifirelay.uc     (rpcd ucode 后端)
│   └── htdocs/                       -> 安装到 /www/
│       └── luci-static/resources/
│           ├── wifirelay.css
│           └── view/wifirelay.js                      (LuCI JS 视图)
├── files/                            ← 生成：IPK 直装布局（tools/make_pkg.py 同步）
├── pkg/luci-app-wifirelay/           ← 生成：GitHub 仓库根 = 包目录（推送它）
├── cloud-build/                      ← 云编译接入说明与 Scripts/Packages.sh 片段
├── dist/                             ← 生成的 .ipk 与 SHA256SUMS
└── tools/
    ├── make_pkg.py                   src → files/ 与 pkg/
    ├── build_ipk.py                  本地构建 .ipk（不依赖 OpenWrt SDK）
    ├── rsh.py / scp.py               开发用：SSH 执行命令 / 上传文件到测试机
```

## 本地构建与测试

```sh
python tools/make_pkg.py
python tools/build_ipk.py --version 2026.12.20-r7
# 产物：dist/luci-app-wifirelay_2026.12.20-r7_all.ipk
```

依赖：`relayd`、`luci-proto-relay`；扫描用系统自带的 `iwinfo` 命令行（LuCI 环境默认已有）。`rpcd-mod-iwinfo` 不是必需的。

测试机上安装后：

```sh
ubus list | grep luci.wifirelay                 # ubus 对象已注册
ubus call luci.wifirelay status                 # 状态 JSON
ubus call luci.wifirelay scan '{"device":"radio0"}'
# 命令行自测（不经过 rpcd）：
ucode /usr/share/rpcd/ucode/luci.wifirelay.uc status
ucode /usr/share/rpcd/ucode/luci.wifirelay.uc preview '{"mode":"relay", ...}'   # 只返回将执行的脚本
```

## 云编译接入

`pkg/luci-app-wifirelay/` 就是仓库根（把它的**内容**推到 `github.com/xchxtom/luci-app-wifirelay` 的 `main` 分支），
云编仓库 `OpenWRT-CI-VIKINGYFY` 里已接入（详见工作区 `cloud-build/README.md`）：

```bash
# Scripts/Packages.sh
UPDATE_PACKAGE "wifirelay" "xchxtom/luci-app-wifirelay" "main"
FIX_CRLF ./package/luci-app-wifirelay
# 校验 ./package/luci-app-wifirelay/Makefile 含 luci.mk 与 PKG_VERSION:=，否则 exit 1

# Config/GENERAL.txt
CONFIG_PACKAGE_luci-app-wifirelay=y

# .github/workflows/WRT-CORE.yml
#   Verify Plugins 与 manifest 校验列表各加 luci-app-wifirelay
```

依赖 `+relayd +luci-proto-relay` 由 `make defconfig` 自动选中；`LUCI_PKGARCH:=all`，无编译步骤。

## 注意事项

- 首次应用会改 `lan` 的 IP 并重启无线/网络，**当前管理连接会断**，请用表单里填的「本机管理 IP」重新访问
- 管理 IP 不能与上级网关、网内其它设备冲突，也不能是网络地址/广播地址
- relayd 模式：上级密码不要用 WPA3-SAE（选 WPA2-PSK 或混合）；IPv6 无法中继
- WDS 模式：上级 AP 要对同一 SSID 开 `wds=1`；两端都用 WPA2-PSK；若上级是 OpenWrt，用本插件「允许 WDS 接入」卡片最省事
- 双频机建议上行、下行分属不同射频（如 2.4G 连上级、5G 发终端）
- 卸载插件不会改动当前无线配置，`/etc/wifirelay/stock/` 的备份也会保留（可手工拷回 `/etc/config/`）
