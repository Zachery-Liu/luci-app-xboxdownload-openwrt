# TODO

- [x] 旧版 Lua LuCI 界面兼容包（#4），已在 Flippy R25.10.02 虚拟机验证
- [x] 旁路由部署支持（#10），可共用本机 IP 或使用 17 个独立 IP
- [ ] Xbox 真机验证旁路由下的冷启动登录、商店和持续下载（#10）
- [x] nginx HTTP 后端支持（#9）
- [ ] 透明代理兼容性改进（PassWall、Nikki、OpenClash 等）
  - [x] 将默认 DNS 起始端口从 `15353` 改为 `25353`，保留用户显式配置的端口（高优先级，[#13](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/issues/13#issuecomment-7866867778)）。同步更新后端、LuCI、文档和测试。
    - 在 LEDE 24.10.1 / Linux 6.6.87 测试环境中，助手先占用 `15353` 时，PassWall 25.4.20 的 ChinaDNS-NG 无法监听，连通性检查和助手在线导入均超时。PassWall 先启动时，助手提示端口被占用。
    - 临时可停用助手，将 DNS 起始端口改为未占用的 `25353`，保存并应用，重启 PassWall 后再启用助手。v1.4.0 和 v1.4.1 使用 `25353` 时，两种启动顺序均通过测试。
  - [x] 修正 DNS 接管冲突检测对接口名的判断（中优先级）。当 LAN 接口为 `br-lan` 时，对优先于助手执行的 53 端口重定向规则，`iifname "br-*"` 应提示冲突，`iifname != "br-lan"` 应跳过。v1.4.1 在这两种情况下分别漏报和误报。
  - [x] OpenClash、Nikki、PassWall 和 PassWall 2 自动接入与回滚
  - [x] PassWall 和 PassWall 2 的 sing-box 单内核设备 DNS 隔离
  - [ ] 研究原版 Xray 的单内核设备 DNS 隔离，保留精确域名匹配
- [x] 按节点实际地址类型保存测速收藏和备注，兼容旧版误分类的收藏。
- [x] LuCI「运行统计」按服务运行状态和设备暂停设置计算加速设备数。
- [x] 自动避让 UU 正在加速的设备，识别特征随签名规则包更新。
- [x] 按设备诊断 Xbox IPv4 下载链路，使用当前规则并跳过手动暂停或正在避让 UU 的设备。

未完成的事项尚处于规划或可行性评估阶段，不保证最终实现。

## 已知兼容性限制

- 部分固件缺少 IPv6 DNS 接管所需的 nftables FIB 模块，启用「保留 IPv6，接管 DNS」时可能启动失败。v1.4.1 已提示检查 `kmod-nft-fib` 或改用「使用系统设置」。更换 DNS 端口无法解决此问题。
