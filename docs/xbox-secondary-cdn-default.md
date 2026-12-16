# Xbox 2 号线路的默认节点

自 1.4.0 起，默认线路和设备自定义线路分别应用以下规则。

- 未填写 2 号 IP 时，2 号线路沿用同组的 1 号 IP。`main2_ip` 沿用 `main_ip`，`legacy2_ip` 沿用 `legacy_ip`。
- 已填写 2 号 IP 时优先用该值。两个 IP 都留空时继续由 DNS 自动选点。
- 这个决定只涉及 IP 选点。HTTP 302 仍按编号跳转，2 号入口仍使用 `assets2.xboxlive.cn` 或 `dlassets2.xboxlive.cn`。拆分前这两个入口会跳向同组的 1 号域名，因此沿用 IP 只能恢复原来的选点方式。
