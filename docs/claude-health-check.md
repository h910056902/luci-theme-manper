# Claude 完整健康检测：实现与参考项目

8080 自动测速页的 Claude 检测由四层组成：

1. **网络与出口**：通用出口 IP、Claude `cdn-cgi/trace` 可见 IP、IP 一致性、国家/ASN、机房/代理/移动网络标记、Cloudflare 挑战页、Claude 服务状态。
2. **浏览器环境**：时区、UTC 偏移、语言、Locale、User-Agent、平台、字体、WebView/无头自动化环境、地区一致性。浏览器信号只在本地计算，不上传指纹。
3. **账号健康**：API Key、网页 `sessionKey`、Claude Code OAuth Token 的只读状态；网页/OAuth 凭据可读取 5 小时与 7 天用量。不会创建会话、发送模型请求或读取聊天内容。
4. **历史与趋势**：保留最近 50 次检测，可观察出口 IP、评分、账号状态变化；使用独立 cron 定时检测（默认 60 分钟），不拖长主测速流程。

## 参考项目

| 项目 | 借鉴内容 | 未采用的部分 |
| --- | --- | --- |
| [yacuo/check-cc](https://github.com/yacuo/check-cc) | 时区、语言、Locale、UA、字体、WebView/设备环境等信号与一致性思路 | 地区特定评分、自动修复/环境伪装 |
| [cljhadream/GutastAI](https://github.com/cljhadream/GutastAI) | 机房、VPN/代理、滥用标记的扣分模型 | 付费 IP 情报服务、代充内容 |
| [meliwanx/ccmiss](https://github.com/meliwanx/ccmiss) | `https://claude.ai/cdn-cgi/trace` 直接观测 Claude 可见出口 | macOS 特权网络服务、按账号代理切换 |
| [hamed-elfayome/Claude-Usage-Tracker](https://github.com/hamed-elfayome/Claude-Usage-Tracker) | `/api/organizations`、`/organizations/{id}/usage`、`/api/oauth/usage` 与 Cloudflare 挑战页区分 | macOS Keychain、多账号自动轮换 |
| [AmazingAng/auth2api](https://github.com/AmazingAng/auth2api) | `auth / forbidden / rate_limit / server / network` 账号状态分类 | 多账号池、凭据轮换、代理转发 |

本项目使用自己的 Lua/Shell/HTML/CSS/JavaScript 实现，仅借鉴检测思路与公开端点，不包含规避风控、指纹伪装、多账号轮换或代理池实现。

## 凭据安全

- API Key、sessionKey、额外 Cookie、OAuth Token 只保存在路由器 `/etc/openclash-helper/claude_credentials`，权限 `0600`。
- 浏览器只接收“是否配置”和末四位，不回显原文。
- 凭据不会写入日志、历史记录或 Git 仓库。
- 8080 是 HTTP 管理页面，请勿暴露到公网；不要在不可信设备上输入凭据。

## 结果边界

检测结果只反映当前可观测信号，不是 Anthropic 官方结论，也不能预测账号是否一定被封。账号限制还可能来自支付信息、使用行为、组织策略、服务条款或其他未公开信号。Cloudflare 挑战页不等于凭据失效，账号正常也不等于出口 IP 无风险。
