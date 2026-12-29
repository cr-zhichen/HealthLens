# 健康透镜 · HealthLens

健康透镜是一个自托管、面向 AI 的个人健康与生活上下文数据中心。它通过原生 iOS 应用按需同步 Apple Health 与可选第三方穿戴数据（如 OPPO 健康）、位置环境、系统日历与提醒事项、系统闹钟及快捷指令信号，并在用户自己的 Cloudflare 账号中提供数据看板与远程 MCP 服务。不同的 AI 应用可在授权范围内查询健康与日程状态、在数据过期时请求手机刷新，并在获得写入授权后向手机写入日程、待办或系统级闹钟。项目由服务端（`packages/server`）和 iOS 客户端（`ios`）组成，适合希望完全掌控个人数据并与 AI 持续协作的用户。

## 服务端部署

### 一键部署

点击下方按钮，将健康透镜服务端直接部署到你自己的 Cloudflare 账号。部署向导会自动创建所需的存储资源，并引导你设置管理员密钥。

[![Deploy to Cloudflare](https://deploy.workers.cloudflare.com/button)](https://deploy.workers.cloudflare.com/?url=https://github.com/cr-zhichen/HealthLens/tree/main/packages/server)

### Fork 仓库自动部署

1. Fork 本仓库到你的 GitHub 账号。
2. 在 Cloudflare 控制台新建 Worker 并连接该仓库。
3. 将 **Root directory** 设为 `packages/server`，**Build command** 设为 `pnpm run build`，**Deploy command** 设为 `npx wrangler deploy`，生产分支设为 `main`。
4. 在 Worker 的环境变量中配置下表所需的密钥。

`packages/server/wrangler.jsonc` 已预置空的 `"previews": {}`，非生产分支的 Cloudflare 预览构建可直接通过且不连接生产存储资源，预览地址仅提供前端静态页面。

## 快速开始

1. 访问服务端 `/admin`，使用 `ADMIN_KEY` 登录管理台并创建个人用户账号（或按下方配置开启邮箱自助注册，直接在首页注册账号）。
2. 使用创建的账号登录首页并完成首次密码修改（自助注册账号可直接进入控制台）。
3. 在「设备与同步」中点击「添加设备」，打开 iPhone 上的「健康透镜」扫描二维码完成配对，随后选择需要同步的健康分类并授权 Apple 健康读取权限。

## 接入 AI 应用

在控制台「AI 应用」页面复制远程 MCP 地址（`https://<你的域名>/mcp`），在支持标准远程 MCP 与 OAuth 的客户端（如 Claude、ChatGPT、Gemini、Claude Code、Cursor）中添加连接，并在授权页勾选允许读取的数据分类、主动刷新权限及可选的日程与闹钟写入权限。

不支持 OAuth 的客户端可在「AI 应用」页面展开「生成带密钥的专属地址」获取一次性专属连接器地址。

## 配置项

在 Cloudflare Worker 的 **Variables and Secrets** 中设置以下项目：

| 名称                 | 作用                                                                          | 默认值                |
| -------------------- | ----------------------------------------------------------------------------- | --------------------- |
| `ADMIN_KEY`          | 登录管理页 `/admin` 的管理员密钥，必填                                        | 无                    |
| `EMAIL_FROM`         | Cloudflare Email Sending 发件地址，留空关闭邮箱验证与找回密码                 | 无                    |
| `ALLOW_REGISTRATION` | 设为 `true` 且已配置 `EMAIL_FROM` 时开放邮箱自助注册                          | `false`               |
| `APNS_KEY`           | Apple 推送通知 `.p8` 私钥内容，启用 AI 主动请求同步及远程下发日程、闹钟时填写 | 无                    |
| `APNS_KEY_ID`        | Apple 推送密钥 ID                                                             | 无                    |
| `APNS_TEAM_ID`       | Apple 开发者团队 ID                                                           | 无                    |
| `APNS_TOPIC`         | iOS 客户端 Bundle ID                                                          | `cn.ccrui.healthlens` |

## 更新

通过 Fork 自动部署的实例，在 GitHub 同步上游更新到 `main` 分支后，Cloudflare 会自动构建并发布新版本。

## 许可证

本项目基于 [MIT License](./LICENSE) 开源。
