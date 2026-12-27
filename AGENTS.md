# 发布与安装文档

- README 和 GitHub Wiki 的「快速开始」安装章节都要保留使用 `curl` 的安装命令。说明使用 APK 的 OpenWrt 或 ImmortalWrt 在缺少 `curl` 时应先执行 `apk update && apk add curl`。
- 每次发布 GitHub Release 时，在说明中添加直达 [Wiki 首次安装章节](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/%E5%BF%AB%E9%80%9F%E5%BC%80%E5%A7%8B#2-%E5%AE%89%E8%A3%85%E6%8F%92%E4%BB%B6) 的链接。
- 用户要求检查安装流程时，先报告发现。修改 README 或 Wiki 安装入口前，确认用户已授权对应改动。

# LuCI 界面

- 新增或修改插件界面时，必须使用 LuCI 原生组件和标准 CBI 控件，沿用当前主题的外观和交互。例如使用 `form.ListValue` 或 `ui.Select` 实现选项、`form.Flag` 实现开关、`cbi-button` 实现按钮、`ui.showModal` 实现对话框。
- 不得用自绘按钮组模拟单选、下拉或开关。自定义 CSS 仅用于必要的布局、间距和响应式适配，不覆盖控件的主题样式。
