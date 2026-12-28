<p align="center">
  <img src="docs/assets/logo.svg" width="112" alt="Xbox 下载助手图标">
</p>

<h1 align="center">Xbox 下载助手 for OpenWrt</h1>

<p align="center">
  运行在 OpenWrt 路由器上的 Xbox 下载加速插件，通过 LuCI 网页界面管理下载线路、加速设备和 CDN 节点。
</p>

<p align="center">
  <a href="https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/actions/workflows/build-apk.yml"><img src="https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/actions/workflows/build-apk.yml/badge.svg?branch=main" alt="Build"></a>
  <a href="https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/releases"><img src="https://img.shields.io/github/v/release/Zachery-Liu/luci-app-xboxdownload-openwrt?label=Release" alt="GitHub Release"></a>
  <img src="https://img.shields.io/badge/OpenWrt-25.12-00A3E0?logo=openwrt&logoColor=white" alt="OpenWrt 25.12">
  <img src="https://img.shields.io/badge/OpenWrt-24.10-00A3E0?logo=openwrt&logoColor=white" alt="OpenWrt 24.10">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0--only-blue" alt="AGPL-3.0-only"></a>
</p>

<p align="center">
  <a href="https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/releases">下载安装包</a>
  &nbsp;·&nbsp;
  <a href="https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki">使用文档（Wiki）</a>
  &nbsp;·&nbsp;
  <a href="https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/issues/new/choose">问题反馈</a>
</p>

## 功能

- 为最多 8 台设备分别配置 DNS、IPv6 策略和 CDN 下载线路。
- 支持「DNS + HTTP 302」和「仅 DNS 选点」，可在 LuCI 导入、测速并选用节点。
- 默认按设备避让 UU 加速。可选用试验性兼容模式，为 OpenClash、Nikki、PassWall 和 PassWall 2 添加 Xbox 下载直连规则。
- 支持单独更新签名规则包，可开启每日 04:00 自动检查，也可回退或恢复内置规则。
- 在 LuCI 查看服务状态、运行统计和转发日志，也能导出启动诊断日志和备份配置。

## 快速开始

在路由器 SSH 中以 root 执行。安装脚本按固件的包管理器选择签名 APK 或 IPK。仓库已在 OpenWrt 25.12 和 24.10 验证。

如果路由器缺少 `curl`，使用 `apk` 的 OpenWrt 或 ImmortalWrt 先执行 `apk update && apk add curl`，使用 `opkg` 的固件执行 `opkg update && opkg install curl`。

```sh
installer=$(mktemp /tmp/xboxdownload-installer.XXXXXX) &&
curl -fsSL -o "$installer" https://raw.githubusercontent.com/Zachery-Liu/luci-app-xboxdownload-openwrt/main/install.sh &&
sh "$installer"
```

<details>
<summary>GitHub Raw 无法访问时使用 jsDelivr</summary>

```sh
installer=$(mktemp /tmp/xboxdownload-installer.XXXXXX) &&
curl -fsSL -o "$installer" https://cdn.jsdelivr.net/gh/Zachery-Liu/luci-app-xboxdownload-openwrt@main/install.sh &&
sh "$installer"
```

</details>

安装后打开 LuCI「服务 → Xbox 下载助手」，添加 Xbox、保存并应用，再启动服务。把 Xbox 的 DNS 设为「自动」，先用默认线路试下载。

## 使用文档

- [快速开始](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/快速开始) · 安装插件、添加设备、核对 Xbox DNS 和试下载
- [手动安装签名版](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/安装与更新#手动安装签名版) · 下载附件、校验和验签
- [更新和卸载](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/安装与更新#升级与卸载) · GitHub 签名版可在「关于」页更新，iStore 管理的版本在 iStore 更新
- [规则更新](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/规则更新) · [加速器避让](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/加速器避让) · [透明代理兼容模式](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/透明代理兼容模式)
- [故障排查](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/状态与故障排查) · 启动失败、端口冲突、DNS 和日志
- [编译进固件](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/编译进固件) · 从源码 feed 把插件内置到 OpenWrt 或兼容的 LEDE 固件

## 界面预览

界面截图采用 Argon 3 深色主题，使用示例数据。

### 服务管理

查看服务状态、运行统计、已选设备和默认线路。

![服务管理](docs/screenshots/service.png)

### 监听端口

修改插件的内部监听端口，并核对实际端口与设备。

![监听端口](docs/screenshots/listener-ports.png)

### 设备管理

按设备配置加速地址与 IPv6 策略，查看哪些设备已避让 UU。下图为开发版。

![设备管理](docs/screenshots/devices.png)

### 下载链路诊断（开发版）

在「设备」页点击「[下载链路诊断](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/下载链路诊断)」。路由器按该设备已应用的线路和当前规则检查 Xbox IPv4 解析、SRV 记录及 HTTP 跳转，再向 CDN 请求 1 KiB 样本。仅 DNS 直连时跳过跳转，手动暂停或正在避让 UU 时跳过诊断。

![下载链路诊断](docs/screenshots/download-diagnostics.png)

### CDN 节点测速

导入和测试 CDN 节点，查看测速结果并选择下载线路。

![CDN 节点测速](docs/screenshots/speed-test.png)

### 插件日志

查看服务启动、DNS 回退和恢复接管等运行记录，并按启动轮次导出诊断日志。

![插件日志](docs/screenshots/logs.png)

### 日志设置

设置转发日志的记录范围和插件日志的显示条数。

![两栏日志设置](docs/screenshots/log-settings.png)

### Xbox 下载实测

![Xbox 游戏下载](docs/screenshots/xbox-download.jpg)

## 致谢与开源协议

项目参考了 [skydevil88/XboxDownload](https://github.com/skydevil88/XboxDownload) 的下载加速方案、域名规则与测速资源，并针对 OpenWrt 实现 LuCI 管理界面和相关服务逻辑。

感谢 [kk0808-pixel](https://github.com/kk0808-pixel) 为本项目开发的 Web 开关管理面板 [xboxdownload-switch](https://github.com/kk0808-pixel/xboxdownload-switch)。

本项目采用 [AGPL-3.0-only](LICENSE) 开源协议。

Xbox 是 Microsoft 集团公司的商标。本项目为独立开发的开源软件，与 Microsoft 无隶属、赞助或认可关系。
