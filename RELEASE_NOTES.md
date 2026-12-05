## v1.7.0 更新

- **云朵对话气泡**：随机闲聊改用云朵轮廓与一体弯月尖尾（随角色朝向自动镜像指向角色），搭配微倾角色名牌、左下角同步印章（浮雕 / 线稿）与独立底栏 `▼` 换句按钮。支持逐字打字机显示（含完整表情字符、点击正文可立即补全），并在 140% 大字号下保持文字清晰无重影、零遮挡。
- **反重力提问与并发提醒**：修复提问回答后、工具执行报错或运行中步骤引起的「等待回答」状态滞留与误切；多会话并发提问时即时将主气泡切换至最新提问并提醒，同题在数据源交接期间不重复响铃。
- **Codex 离线额度回退**：在线查询不可用时，离线路径仅采纳属于 Codex 的额度数据，并支持向近期会话检索 7 天内时间戳有效的最新快照，排除空时间或未来时间记录。
- **工作气泡底色**：修复从闲聊切回「思考中」等工作气泡时正文底色变透明的问题，完整恢复角色主题底色。
- **运行环境**：推荐 Node.js 24 LTS。使用 Node.js 22 LTS 读取 DSH 的 `.zstd` 压缩会话日志时，须为 22.15.0 或更新的 22.x。

### 下载

| 用途 | 文件 | 校验 |
| --- | --- | --- |
| Windows 便携版 | [AgentPet_v1.7.0.zip](https://github.com/uoweme325/AgentPet/releases/download/v1.7.0/AgentPet_v1.7.0.zip) | [SHA-256](https://github.com/uoweme325/AgentPet/releases/download/v1.7.0/AgentPet_v1.7.0.zip.sha256) |
| 源码与测试 | [AgentPet-v1.7.0-GitHub.zip](https://github.com/uoweme325/AgentPet/releases/download/v1.7.0/AgentPet-v1.7.0-GitHub.zip) | [SHA-256](https://github.com/uoweme325/AgentPet/releases/download/v1.7.0/AgentPet-v1.7.0-GitHub.zip.sha256) |
