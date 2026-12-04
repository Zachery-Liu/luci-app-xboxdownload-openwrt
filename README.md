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
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0--only-blue" alt="AGPL-3.0-only"></a>
</p>

<p align="center">
  <a href="https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/releases">下载安装包</a>
  &nbsp;·&nbsp;
  <a href="https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki">使用文档（Wiki）</a>
  &nbsp;·&nbsp;
  <a href="https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/issues">问题反馈</a>
</p>

## 项目介绍

在 OpenWrt 路由器上为指定设备管理 Xbox 游戏和应用下载线路。插件通过 DNS 解析与 HTTP 302 跳转，将相关下载请求引导至选定的 CDN 节点，设备直接连接 CDN 下载。

所有设置均可通过 LuCI 完成，包括设备选择、线路配置、节点测速、IPv6 策略和运行状态查看。

## 功能特性

- **按设备加速** · 支持最多 8 台设备，分别管理 IPv4 地址、MAC 地址、IPv6 策略、DNS 上游和 CDN 线路。
- **下载线路管理** · 提供「DNS + HTTP 302」和「仅 DNS 选点」两种模式，支持 Xbox、微软商店、PlayStation、Nintendo 和 EA 等下载线路。
- **CDN 节点测速** · 支持在线导入和手动添加节点，查看下载速度、ICMP 延迟、TCP 建连时间和 TTL，并从结果中选用节点。
- **状态与日志** · 显示运行时长、启用设备数、DNS 查询、HTTP 跳转、DNS 回退和异常重启统计，并提供请求日志与插件运行日志。
- **故障恢复** · 支持本地 DNS 健康检查、上游回退和异常退出时的防火墙清理。

## 快速开始

参见 Wiki 中的 [快速开始](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/%E5%BF%AB%E9%80%9F%E5%BC%80%E5%A7%8B)

建议优先使用新版 OpenWrt。通过 SSH 以 root 执行下方命令，脚本会识别固件的包管理器，从最新正式版的 Release 安装清单选择 APK 或 IPK，核对公钥及安装包的 SHA-256，并验证项目签名。APK 安装时会导入项目公钥，IPK 安装时由 `opkg` 补齐依赖。

**可用版本** · APK 已支持一键安装。IPK 一键安装、LuCI 内升级和固定地址安装清单从 `v1.3.0` 正式发布后可用。

如果路由器还没有 `curl`，使用 `apk` 的固件先执行 `apk update && apk add curl`，使用 `opkg` 的固件先执行 `opkg update && opkg install curl`。已有 `curl` 可以直接执行安装命令。

```sh
apk update && apk add curl
```

```sh
installer=$(mktemp /tmp/xboxdownload-installer.XXXXXX) &&
curl -fsSL -o "$installer" https://raw.githubusercontent.com/Zachery-Liu/luci-app-xboxdownload-openwrt/main/install.sh &&
sh "$installer"
```

**jsDelivr 备用入口**

GitHub Raw 访问失败时，可以通过 jsDelivr 下载 `main` 分支的安装脚本。分支链接有缓存，脚本刚更新时优先使用上面的 GitHub Raw 命令。安装包和公钥仍从 GitHub Release 下载，两种包均会验签。

```sh
installer=$(mktemp /tmp/xboxdownload-installer.XXXXXX) &&
curl -fsSL -o "$installer" https://cdn.jsdelivr.net/gh/Zachery-Liu/luci-app-xboxdownload-openwrt@main/install.sh &&
sh "$installer"
```

也可以从 GitHub Releases 下载对应的签名包和校验文件后手动安装。APK 将核对过的公钥放入 `/etc/apk/keys/` 后，用 `apk add` 验签并安装。IPK 先用 OpenSSL 验证独立的 `.ipk.sig`，再用 `opkg install` 安装。完整命令见 [Wiki 首次安装指南](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/%E5%BF%AB%E9%80%9F%E5%BC%80%E5%A7%8B#2-%E5%AE%89%E8%A3%85%E6%8F%92%E4%BB%B6)。安装 v1.1.0 等旧版时，请参照对应 Release 的说明。

1. 在 LuCI 打开「服务 → Xbox 下载助手」，在「设备」页添加 Xbox，点击「保存并应用」，再点击「启动服务」。建议给 Xbox 配置 DHCP 静态租约，避免换 IP 后加速失效。
2. 在 Xbox 打开「设置 → 常规 → 网络设置 → 高级设置 → DNS 设置」，选择「自动」，并确认主机收到了这台路由器的 DNS。
3. 要手动选节点，可在「测速」页导入并测试节点，点「选用」填入下载线路，再点「保存并应用」使其生效。
4. APK 从 1.2.0 起、IPK 从 1.3.0 起，可以在「关于」页检查并安装更新。路由器校验包的 SHA-256 和项目签名后安装，并保留现有配置。

cn1、cn2 使用上游的 IPv4 节点名单。「Akamai IP (IPv6)」可选 Xbox com 等 Akamai 测速目标。「DNS + HTTP 302」模式下，符合条件的 `.com` HTTP 请求跳转到国内 CDN，同域名的 HTTPS 仍连接原站。手动指定 Xbox com 节点后，设备直接连接对应节点。

## 运行统计与故障排查

「服务」页的累计次数从路由器开机算起，数据保存在路由器内存中。本次服务运行时长从监督进程启动计时。DNS 次数包含插件处理的普通查询，HTTP 跳转次数记录插件发出的 302。两项都排除路由器自检。DNS 回退每次切至系统 DNS 计一次，异常重启统计监督进程在同一服务实例内自动重新启动的次数。

「日志 → 插件日志」显示启动失败、DNS 回退、恢复接管与异常重启等事件，下方可直接打开 OpenWrt「状态 → 系统日志」。在「日志 → 日志设置」中，可分别设置转发日志的记录范围和插件日志的显示条数。也可以用 SSH 执行 `logread -e xboxdownload_openwrt` 查看插件记录。在线升级的安装输出在「关于」页。

## 界面预览

以下是 `main` 分支在 Argon 深色主题下的界面预览，页面数据为示例。

### 服务管理

查看服务状态、运行统计和已选设备。

![服务管理](docs/screenshots/service.png)

### 设备管理

按设备配置加速地址与 IPv6 策略。

![设备管理](docs/screenshots/devices.png)

### CDN 节点测速

导入和测试 CDN 节点，查看测速结果并选择下载线路。

![CDN 节点测速](docs/screenshots/speed-test.png)

### 插件日志

查看服务启动、DNS 回退和恢复接管等运行记录。

![插件日志](docs/screenshots/logs.png)

### 日志设置

设置转发日志的记录范围和插件日志的显示条数。

![两栏日志设置](docs/screenshots/log-settings.png)

### Xbox 下载实测

![Xbox 游戏下载](docs/screenshots/xbox-download.jpg)

## 下载与文档

- **[GitHub Releases](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/releases)**：获取 OpenWrt 安装包和校验文件。
- **[项目 Wiki](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki)**：安装说明、配置教程及常见问题。

## 致谢与开源协议

项目参考了 [skydevil88/XboxDownload](https://github.com/skydevil88/XboxDownload) 的下载加速方案、域名规则与测速资源，并针对 OpenWrt 实现 LuCI 管理界面和相关服务逻辑。

本项目采用 [AGPL-3.0-only](LICENSE) 开源协议。

Xbox 是 Microsoft 集团公司的商标。本项目为独立开发的开源软件，与 Microsoft 无隶属、赞助或认可关系。
