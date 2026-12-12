# AiBox

自用 iOS AI 聊天客户端，功能风格类似 Chatbox：多会话、多服务商、流式回复、Markdown 渲染。

- **App**：SwiftUI，iOS 17+
- **模型接入**：任何 OpenAI 兼容的云端接口（OpenAI、DeepSeek、月之暗面 Kimi、智谱 GLM、SiliconFlow、OpenRouter、Ollama 等）
- **模型发现**：添加服务商时可点「获取模型」，请求 `/models` 后**多选**模型加入模型库；聊天页「模型」选择中可直接使用
- **聊天体验**：SSE 流式输出、Markdown / 代码块渲染、复制消息、重新生成、停止生成
- **模型选择**：聊天页顶部「模型」按钮，可为当前会话单独切换模型
- **AI 自动命名**：首条回复完成后自动生成简短会话标题
- **提示词模板**：设置页管理角色卡，聊天页菜单一键插入
- **会话人设**：每个会话可设独立 system prompt
- **连通性测试**：服务商编辑页一键测试 /models 与对话接口
- **语音对话**：回合制语音模式（类似 DeepSeek）——轻点麦克风进入语音模式并显示「按住说话」按钮，按住说话、松开发送，AI 回复自动朗读，朗读中可按住按钮打断插话，点 × 结束
- **回复朗读**：默认微软 Edge 神经网络音色（晓晓/云希等，接近真人，可在设置切换系统语音），统一外放播放，断网自动回退；助手消息下「朗读」按钮手动播放（自动去除 Markdown 标记）
- **文件问答**：输入栏文件按钮，支持 PDF / TXT / Markdown / JSON / CSV 等，提取文字进输入框
- **图片上传**：输入栏或语音模式卡片上的照片/相机按钮添加图片（最多 6 张），文字或语音消息均可带图发送，需选择支持视觉的模型（如 gpt-4o、GLM-4V）
- **会话管理**：新建、重命名、删除、清空，历史保存在本机
- **安全**：API Key 存进 iOS 钥匙串，不写入代码或配置文件
- **编译**：Windows 下用 GitHub Actions 的免费 Mac runner 打包未签名 `.ipa`，再用 SideLoadly 签名安装

## 目录结构

```
App/            SwiftUI 入口 + AppIcon
Core/           数据模型、钥匙串、OpenAI 兼容客户端、状态存储
Features/Chat/  会话列表、聊天界面、Markdown 与气泡渲染
Features/Settings/ 服务商管理、temperature、system prompt
.github/workflows/ios.yml  CI 打包流水线
project.yml     XcodeGen 工程定义（CI 上自动生成 .xcodeproj）
```

## 一、功能概览

1. **对话**：点右上角「新建对话」，输入消息后自动流式生成回复。
2. **服务商**：设置页可添加多个服务商，点击任意一个将其设为当前服务商。
3. **参数**：可调整 temperature（0–2）和全局 system prompt。
4. **会话操作**：左滑可删除 / 重命名；聊天页右上角菜单可「重新生成回复」或「清空消息」。
5. **消息操作**：长按消息可复制；代码块自带复制按钮。
6. **模型选择**：聊天页顶部显示当前服务商·模型，点「模型」可获取模型列表并为该会话切换模型，也可恢复服务商默认模型。
7. **图片上传**：输入栏点照片图标选择图片（最多 6 张），发送后以视觉消息格式提交给支持多模态的模型。

## 二、配置服务商

打开 App →「设置」→「添加服务商」：

- 选择预设（OpenAI / DeepSeek / Kimi / 智谱 / SiliconFlow / OpenRouter），或选「自定义」
- 填写 **Base URL**、**API Key**，然后点「获取模型」拉取模型列表并选择；也可手动填写模型名称
- 点击服务商行，把它设为当前服务商

程序会自动在 Base URL 后拼 `/chat/completions`，所以 Base URL 一般写到 `/v1` 为止，例如：

| 服务商 | Base URL | 示例模型 |
| --- | --- | --- |
| OpenAI | `https://api.openai.com/v1` | `gpt-4o-mini` |
| DeepSeek | `https://api.deepseek.com/v1` | `deepseek-chat` |
| Kimi | `https://api.moonshot.cn/v1` | `moonshot-v1-8k` |
| 智谱 GLM | `https://open.bigmodel.cn/api/paas/v4` | `glm-4-flash` |
| SiliconFlow | `https://api.siliconflow.cn/v1` | `deepseek-ai/DeepSeek-V3` |
| OpenRouter | `https://openrouter.ai/api/v1` | `openai/gpt-4o-mini` |

本地 Ollama 示例：Base URL 填 `http://192.168.1.10:11434/v1`，模型填 `qwen2.5:7b`，API Key 可留空（Info.plist 已允许 HTTP）。

> 注意：如果服务商返回格式不是 OpenAI 兼容的 `/chat/completions`，需要修改 `Core/AIService.swift`。

## 三、编译未签名 IPA（Windows → GitHub Actions）

1. 在 GitHub 新建一个**私有**仓库。
2. 在本目录初始化并推送：

```powershell
cd D:\aibox
git init
git add .
git commit -m "init AiBox"
git remote add origin https://github.com/你的用户名/aibox.git
git push -u origin main
```

3. 打开 GitHub 仓库 → **Actions** → `Build iOS (unsigned)`：
   - push 到 `main` 会自动触发；
   - 也可点 `Run workflow` 手动触发。
4. 构建完成后下载 artifact `AiBox-unsigned-ipa`（即 `AiBox-unsigned.ipa`）。
5. 用 SideLoadly 以免费 Apple ID 签名安装到 iPhone；免费签名一般每 7 天需重签。

### 本机 Mac 编译（可选）

```bash
brew install xcodegen
xcodegen generate
open AiBox.xcodeproj
```

## 四、数据与隐私

- API Key：iOS 钥匙串（`com.winad.aibox`）
- 会话：`Application Support/AiBox/chats.json`
- 设置：UserDefaults（`aibox.settings.v1`）
- 请求直接发往所选服务商，没有中转服务器

## 五、后续可扩展

- 预设提示词 / 角色卡（Chatbox 的 prompt 功能）
- 单个会话独立 system prompt 编辑界面
- 文件 / 图片上传与多模态模型
- Claude 原生协议（Anthropic Messages API）
- 会话导出、导入、iCloud 同步
- 表情/头像与主题定制

