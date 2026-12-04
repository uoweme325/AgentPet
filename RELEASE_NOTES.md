## v1.7.0 更新

- **云朵对话气泡**。随机台词改为有机云枕轮廓与一体弯月尖尾（随左右朝向自动镜像指向角色），配有微倾主题贴纸名牌、左下角同步角色印章（浮雕 / 线稿）与独立底行跳动 `▼` 换句按钮。支持按句长自适应高度、基于系统 ICU 字素分段的逐字打字机效果与点击正文即刻补全，140% 大字号下正文清晰无重影、零蹭边。
- **反重力提问与并发提醒**。修复同会话数据库领先于会话记录时的旧等待滞留、运行中 `GENERIC` 误解除等待，以及提问工具报错（`GENERIC / ERROR` 或数据库 `status=7`）后的错误态展示与防迟到结果覆写。并发双会话出现新提问时即时切换主气泡与提醒，并通过统一提问标识避免跨源交接重复响铃。
- **Codex 离线额度回退**。离线读取对齐 `codex` 额度桶识别，支持跨多份近期会话按事件时间戳筛选 7 天内有效快照，过滤无时间戳与未来时间异常记录。
- **工作气泡底色与回归覆盖**。修复闲聊切回工作模式时的卡片底色恢复；新增状态机场景 19 / 20 与 WPF Case 24b 自动化回归用例，全量 10 组回归通过。
- **运行环境**。推荐 Node.js 24 LTS。使用 Node.js 22 LTS 读取 DSH 的 `.zstd` 压缩会话日志时，须为 22.15.0 或更新的 22.x。

### 下载

| 用途 | 文件 | 校验 |
| --- | --- | --- |
| Windows 便携版 | [AgentPet_v1.7.0.zip](https://github.com/uoweme325/AgentPet/releases/download/v1.7.0/AgentPet_v1.7.0.zip) | [SHA-256](https://github.com/uoweme325/AgentPet/releases/download/v1.7.0/AgentPet_v1.7.0.zip.sha256) |
| 源码与测试 | [AgentPet-v1.7.0-GitHub.zip](https://github.com/uoweme325/AgentPet/releases/download/v1.7.0/AgentPet-v1.7.0-GitHub.zip) | [SHA-256](https://github.com/uoweme325/AgentPet/releases/download/v1.7.0/AgentPet-v1.7.0-GitHub.zip.sha256) |
