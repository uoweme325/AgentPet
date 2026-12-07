## v2.0.0 更新内容

### 新增功能
- **支持 Claude Code**：新增 Claude Code 工作状态监控（思考、执行、等待回答、完成任务）与订阅额度显示，可同时查看 5 小时与每周剩余额度；Codex 或 Claude 额度用尽时将直接提示「耗尽」。
- **点击气泡切回 Agent 窗口**：当 Antigravity、Codex、DSH 或 Claude Code 等待回答、等待确认，或刚完成任务时，点击桌宠气泡即可切回对应窗口，支持还原最小化与唤醒隐藏在系统托盘中的客户端。单任务完成后气泡将延长停留 15 秒方便点击，该功能可在托盘「气泡看板」中自由开关。
- **提醒来源与额度按需开关**：任务完成提示音支持分别控制 Antigravity、Codex、DSH、Claude Code 四个来源；托盘新增「额度显示」选项，可按需开启 Codex、Claude、DeepSeek，未勾选的条目将不再显示与刷新。
- **托盘内置开机自启与检查更新**：在托盘「系统设置」中可直接开关开机自启并检查新版本；检查更新窗口升级为跟随当前角色配色的圆角卡片样式。

### 界面优化
- **托盘菜单精简**：一级菜单由 18 项精简至 11 项，显示与隐藏桌宠合并为单行切换，常用功能保留在第一级，低频设置收归子菜单；右侧新增状态提示，并统一了文字、对勾与箭头的对齐方式。
- **右键菜单简化**：右键桌宠菜单中的快捷入口统一简化为「Codex 额度」「Claude 额度」「DeepSeek 余额」。

### 运行环境
- 推荐使用 **Node.js 24 LTS**（如使用 Node.js 22，建议 22.15.0 及以上版本）。

### 下载

| 用途 | 文件 | 校验 |
| --- | --- | --- |
| Windows 便携版 | [AgentPet_v2.0.0.zip](https://github.com/uoweme325/AgentPet/releases/download/v2.0.0/AgentPet_v2.0.0.zip) | [SHA-256](https://github.com/uoweme325/AgentPet/releases/download/v2.0.0/AgentPet_v2.0.0.zip.sha256) |
| 源码与测试 | [AgentPet-v2.0.0-GitHub.zip](https://github.com/uoweme325/AgentPet/releases/download/v2.0.0/AgentPet-v2.0.0-GitHub.zip) | [SHA-256](https://github.com/uoweme325/AgentPet/releases/download/v2.0.0/AgentPet-v2.0.0-GitHub.zip.sha256) |
