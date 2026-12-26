# 透明代理共存

助手沿用原来的 HTTP 302，Xbox 自己连接 CDN。插件不转发游戏数据，不修改代理订阅、控制器或 DNS 嗅探设置。普通 nginx 和 uhttpd 仍可处理 302。

## 规则范围

已启用、未暂停的设备 IPv4（单个 /32）、TCP、目标端口 80 和精确下载域名必须同时匹配。当前目标为 assets1、assets2、dlassets、dlassets2 对应的 xboxlive.cn 域名。规则来自当前启用的跳转表，订阅更新验签成功并应用后自动重新生成。局域网 IP 仅在本机使用，建议固定设备的 DHCP 租约。

同域名的普通 HTTP 文件也会直连。HTTPS、UDP、登录、商店、其他设备和相似域名继续按原策略处理。规则不区分 URL 和安装包后缀。Mihomo 使用本地文件。PassWall 的 Xray 和 sing-box 使用单独的分流规则。

## PassWall（Xray 和 sing-box）

1. 进入「关于 → 透明代理共存（PassWall）」，点击「检测 PassWall」。检测只读取配置。当前全局 TCP 节点须为 Xray 或 sing-box 分流节点，支持新版 node 和旧版 tcp_node。插件不切换节点，不改访问控制，不操作 PassWall 2。
2. 核对节点、设备 /32 地址和域名。助手只匹配透明代理入口的 TCP 80。内核需要能识别 HTTP Host。**部分 PassWall 版本会从分流规则生成内核 DNS 规则，其他设备访问同一下载域名时的解析也可能改变。** 如果要求 DNS 完全不变，请仅展开「只查看路由片段」，将片段合并到自行维护的路由配置，核对入口和 direct 标签。不要直接编辑 PassWall 临时生成的 JSON。
3. 若接受上述 DNS 行为，点击「追加助手分流规则」。助手只在当前分流节点加一条指向直连的映射，并在原有规则末尾添加 XboxDownloadOW。原有拒绝、代理和直连规则保持原顺序，优先命中的规则仍会生效。如果前面已有全匹配规则，助手的直连可能不生效。不会写全局直连名单。
4. 在 PassWall 中应用配置后，用新连接核对下载和普通流量。助手不会重启 PassWall。该规则为手动同步的快照，设备暂停、地址变更、订阅更新或停用助手后不会自动撤回。需要重新检测并更新或移除，然后在 PassWall 中应用。卸载助手前也请先移除规则。

写入前会检查待提交的 UCI 更改、同名配置、分流节点类型、生成器能力和检测后的配置变化。显式启用 Xray 或 sing-box DNS 分流时不提供写入。候选配置在临时目录解析，扣除助手自己的规则和映射后必须与原 UCI 配置及顺序一致。手动修改了助手规则时将拒绝覆盖或删除，请在 PassWall 内检查该项。

## Mihomo 找到配置

进入「关于 → 透明代理共存（Mihomo）」并点击「重新检测」。助手按运行进程列出工作目录（-d）和启动配置（-f）。相对路径以进程启动时使用的工作目录为准。仅有 -d 时显示默认 config.yaml。内联配置、进程不可见、内核改名或控制器切换配置时，启动信息可能不足以确认当前配置，请核对代理管理界面。

| 运行方式 | 持久设置入口 | 规则文件 |
| --- | --- | --- |
| OpenClash 以 /etc/openclash 为工作目录 | OpenClash 自定义覆写，合并规则提供者和规则 | /etc/openclash/xboxdownload_openwrt.yaml |
| Nikki 以 /etc/nikki/run 为工作目录 | Nikki 混入设置的规则提供者与规则 | /etc/nikki/run/xboxdownload_openwrt.yaml |
| 自定义目录或未识别的实例 | 启动器指定的持久配置或覆写 | /var/run/xboxdownload_openwrt/mihomo/xbox.yaml |

## 一次性接入

1. 启动助手。在检测到的标准实例下点击「开启规则文件同步」。只会创建或更新带助手标识的独立文件。已有同名用户文件、符号链接会被跳过。不要直接编辑代理生成的运行 YAML，更新订阅时它可能被覆盖。
2. 在代理的持久覆写中合并以下两项。保留已有的 rule-providers 和 rules，直连规则放在需要优先执行的拒绝规则之后、可能提前匹配的代理规则及 MATCH 之前。Nikki 可在混入界面添加同名 file 类型提供者和 RULE-SET 规则，启用对应混入选项。

```yaml
rule-providers:
  xboxdownload:
    type: file
    behavior: classical
    format: yaml
    path: ./xboxdownload_openwrt.yaml
rules:
  - RULE-SET,xboxdownload,DIRECT
```

3. 首次保存并重新加载代理，检查规则提供者及连接记录。若代理只看到目标 IP，需要让 Mihomo 能识别 HTTP Host。启用 80 端口 HTTP 嗅探时建议保留原始目标 IP（override-destination 为 false），避免覆盖助手选定的 CDN。检查助手的 DNS 和 302 入口是否先被透明代理接管。
4. 切换设备或暂停助手，用新连接验证。支持文件监听的 Mihomo 会自动重载。暂停、停止或关闭同步时，助手写入永不匹配的占位规则，防止内核保留旧规则。已有连接不受影响。异常断电后若代理先启动，持久文件可能暂时沿用上次的设备列表。卸载前请移除代理中的引用，再关闭同步。

### 非标准目录

使用同样的配置片段，将 path 改为 `/var/run/xboxdownload_openwrt/mihomo/xbox.yaml`。此文件由助手直接维护，不需要开启标准目录同步。若内核限制文件路径，将 `/var/run/xboxdownload_openwrt/mihomo` 加入启动器的 SAFE_PATHS，保留已有目录，重启内核。确保助手在内核加载文件前启动，容器内还需只读挂载整个规则目录。插件不会根据进程传入的任意路径写入文件。

## DNS 端口

默认 DNS 起始端口为 `25353`，避免与使用 `15353` 的 ChinaDNS-NG 冲突。升级保留手动设置。原来已指定 `15353` 且冲突时，请在「设置」中选择空闲端口。冲突提示识别接口前缀和排除条件，例如 `iifname "br-*"` 和 `iifname != "br-lan"`。

### 配置在 /tmp 或规则有误时

例如内核以 `-d /opt/core -f "/tmp/profiles/my config.yaml"` 启动，启动配置位于 /tmp，提供者的相对路径仍按 /opt/core 解析。生成该配置的覆写脚本或持久配置可能在别处。不要把片段直接追加到运行文件，也不要重复定义顶层 rules。首次合并后先用该实例的工作目录和候选配置执行 `mihomo -t -d /opt/core -f "/tmp/profiles/my config.yaml"`，成功后再应用。若 /tmp 随重启清空，请在生成配置的持久入口保留引用。

主配置格式错误或引用了不允许的路径可能阻止内核启动。助手只读启动路径，不写主配置，不调用重载接口。外部规则内容并不一定经过 -t 检查，因此助手在同一目录生成临时文件，校验匹配条件、域名、地址和规则组合，再原子替换。同步校验失败不会用坏文件覆盖原文件。若助手无法生成有效规则，将尝试写入不命中任何流量的占位规则。目录不可写时旧文件可能仍在生效，请检查系统日志和代理连接记录。
