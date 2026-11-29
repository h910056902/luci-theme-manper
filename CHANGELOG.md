# Changelog

从 `v1.0.1` 起按「大版本节点 + 增量同步」维护：每个大版本打 annotated tag 并创建 GitHub Release，
`git diff <上一个 tag>..<新 tag> --stat` 即为该版本的增量文件清单。

## v1.2.3 — 2026-11-29

### 新增

- 自动测速页新增「Claude 出口风控检测」：通过当前 OpenClash 节点检测出口 IP 的机房/代理标记，
  并访问 claude.ai 判断是否出现 Cloudflare 挑战页，给出 0–100 评分与低/中/高风险建议。
  仅只读探测，不发送账号凭据；**只反映出口 IP 风控状态，不能判断账号是否会被封**。
  参考 cljhadream/GutastAI 的评分思路，数据源改为免 key 的 ip-api.com / ipwho.is。

### 修复

- OpenClash 主页 `.dashboard-btn`（Yacd/Metacubexd 等面板按钮）被全局按钮白色渐变覆盖，
  呈现为白底白字的空方块，现恢复 OpenClash 自带蓝底。
- 自动测速卡片「当前节点」使用了暗色渐变，浅色外壳下泄漏为深色底，已改为白底。

## v1.2.2 — 2026-11-29

### 修复

- 驾驶舱「常用入口」与设置向导「更多设置」里的**软件包**入口在 apk 固件上 404
  （`/admin/system/packages` 只注册了 POST 节点，且未安装 LuCI 包管理器 UI）。
  现改为：检测到 LuCI 包管理器时仍指向软件包页；否则回退到厂商应用商店
  `/cgi-bin/luci/nradioadv/system/store`；两者都不存在时隐藏该入口。

### 验证

- HC-WT9500 实机：驾驶舱与向导页均渲染 `应用商店`，目标页 200，无 Lua 报错。

## v1.2.1 — 2026-11-29

### 修复

- `manper.sh` 的彩色标题函数 `head()` 覆盖系统 `head` 命令，`check_env` 把 `head -n 1` 的输出 `-n`
  误判为「8080 已被其他 uhttpd 实例占用」，导致安装直接失败；函数重命名为 `title()`。
- 8080 调度器内 iStoreRouter 代理的 `SERVER_PORT == 8080` 判断同步改为「必须经 CGI 访问」，
  `MANPER_PORT` 自定义端口下代理也能生效。

### 验证

- HC-WT9500（OpenWrt 25.12-SNAPSHOT，Lua 5.1.5）实机安装成功：
  8080 监听正常、登录页与驾驶舱可打开，页面渲染真实 5G / SIM / 温度数据。

## v1.2.0 — 2026-11-29

### 新增

- **应用商店 v2**：Apple App Store / Linear 风格；OpenClash 与自动测速注册为本地应用（`local=1`），
  不改 `/etc/config/appcenter`，商店自更新不会覆盖。
- **自动测速 ocspeed v3.3**：全量 + 分类测速（视频 / 流媒体 / AI）、备用节点预选、故障切换、WebUI。
- **nradio-genshin（原神启动）适配**：provider 模式改走 `/group/<组>/delay`，
  端口与密钥从 UCI 动态读取，不写死。
- **老固件 ipk 打包**：OpenWrt 21.02 / opkg 可安装的 `ocspeed_3.3_all.ipk`（tar.gz 包装，非 ar）。
- **蜂窝邻区**：展示真实邻区 PCI / 频段 / RSRP，刷新日志与设计样式。

### 修复

- 8080 调度器不再硬编码 `SERVER_PORT == 8080`，`MANPER_PORT=8081` 可正常访问；
  仅保留「必须经 uhttpd CGI 访问」的保护。

### 仓库

- 移除 16 个历史备份文件（`theme-backup40~42`、`luci.bak-*`、`.kpbak`、`.kp-bak` 等），当前文件即最新版本。
- 截图仅保留 README 引用的 14 张；其余 143 张归档到标签 `archive-2026-11-29`。
- `c2000max-ui` 宿主副本同步为实例最新版，消除双份漂移。
- 新增 `CHANGELOG.md`；README 补充 `ocpatch` / 应用商店 / 自动测速章节，更新目录结构与版本说明。

## v1.1.0 — 2026-11-13

### 新增

- **第三套主题 iStoreOS 风格（istore-ui）**：浅色卡片 + 蓝色渐变 + 分组侧栏 + 渐变登录页。
- **单页控制台**：iframe 无刷新换页、地址栏同步、`Ctrl+K` 命令面板、侧栏 72px 图标栏 / 折叠 / 状态记忆。
- **系统进程管理** `/admin/status/procmgr`：CPU / 内存采样、搜索 / 筛选 / 排序、插件服务启停与批量操作。
- **系统日志 + 内核日志查看器**：行号、错误 / 警告分级着色、搜索高亮、自动刷新、下载 `.log`。
- **全局搜索**：从侧栏菜单扩展到已访问页面索引与页内小标题，相关度排序、关键词高亮。
- **蜂窝详情升级**：信号柱、质量条、SVG 趋势、实时上下行速率、SIM 诊断、流量卡占比。
- **35 页深度审计与统一设计层**：进度条 / 表格 / 表单 / 日志统一基线。

### 修复

- 侧栏图标去重、FontAwesome 5 兼容、上行链路按默认路由判定、快捷入口死链、iStore 入口丢参 302、
  侧栏折叠在窄屏失效、主题设置页三套主题卡片等。

## v1.0.1 — 2026-11-01

- 登录 / 退出体验修复。

## v1.0.0 — 2026-11-01

- manper / MYOS UI 双界面首个版本。
