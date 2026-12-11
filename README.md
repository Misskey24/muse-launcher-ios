# Muse Launcher for iOS

一个 SwiftUI + WKWebView 的 Muse 多账号启动器。每个账号使用独立的 `WKWebsiteDataStore`，Cookie、网页存储和缓存互不共用，可在同一台 iPhone 上切换多个 muse.ai 登录状态。

## 功能

- 多账号隔离登录 `https://muse.ai`
- 底部账号栏切换，切换时保留各账号页面状态
- 新增、重命名、删除账号；删除时清理该账号的网页数据
- 后退、前进、刷新、在 Safari 打开
- 加载进度条、下拉刷新
- Google / Apple 等登录跳转保留在应用内
- `tel:`、`mailto:` 等链接交给系统打开
- 仅支持 iPhone，最低 iOS 17.0

本项目不包含 Windows 版的合并会话、每账号代理等功能。

## 云端编译

仓库包含 XcodeGen 配置和 GitHub Actions 工作流。把项目推送到 GitHub 的 `main` 分支后，工作流会自动运行；也可以在 GitHub 的 **Actions** 页面手动运行 **Build unsigned iOS IPA**。

工作流会：

1. 在 `macos-15` runner 上安装 XcodeGen。
2. 根据 `project.yml` 生成 `MuseLauncher.xcodeproj`。
3. 以 Release 配置构建未签名的 iPhone 应用。
4. 打包为 `MuseLauncher-unsigned.ipa`。
5. 上传 Actions artifact，并发布到名为 `latest` 的 GitHub Release（同名文件覆盖更新）。

本地有 Mac 时也可以手动构建：

```bash
brew install xcodegen
xcodegen generate
open MuseLauncher.xcodeproj
```

## 使用 AltStore 签名安装

GitHub Actions 产出的是**未签名 IPA**，不能直接安装，需要先用自己的 Apple ID 签名。

1. 按 AltStore 官方说明，在电脑上安装 AltServer，并在 iPhone 上安装 AltStore。
2. 确保 iPhone 与电脑位于同一 Wi-Fi，或按 AltStore 要求使用数据线连接。
3. 从 GitHub Release `latest` 下载 `MuseLauncher-unsigned.ipa` 到 iPhone。
4. 打开 AltStore，进入 **My Apps**，点左上角 `+`，选择刚下载的 IPA。
5. 按提示输入 Apple ID 完成签名和安装。建议使用 AltStore 官方推荐的登录方式，不要把 Apple ID 密码发给任何人。
6. 首次打开如提示不受信任，按 iOS 提示到 **设置 → 通用 → VPN 与设备管理** 中信任开发者。

免费 Apple ID 签名的应用有效期为 **7 天**。AltStore 和 AltServer 正常工作、且手机与电脑能互通时，AltStore 可在到期前自动续签；也可以在 AltStore 的 **My Apps** 中手动刷新。免费账号同时可签名的自装应用数量有限，超过限制时需要先停用或删除其他自装应用。

## 说明

- Bundle ID：`com.misskey24.muselauncher`
- 版本：`1.0`
- 账号名称、颜色和当前选择保存在 `UserDefaults`；网页登录数据由 WebKit 按账号隔离保存。
- 本项目与 Meta / muse.ai 官方无关，请遵守目标服务条款。
