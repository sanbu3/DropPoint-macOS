# 版本迭代与发布检查

## 版本及兼容性

每次交付修复使用新的补丁版本及递增 build，不覆盖已发布标签。`project.yml` 的 `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` 必须与 `Resources/Info.plist` 一致；修改后运行 `xcodegen generate`。保持应用 bundle ID `io.github.sanbu3.droppoint.macos`、最低 macOS 14 和既有偏好键稳定。

升级保留用户显式设置和固定/最近文件架数据。首次新安装采用默认值；迁移只执行一次。用户仍可将文件架主快捷键切回显示/隐藏。固定/最近记录保存路径，源文件被移走后需重新指定。

## 验证和构建

```bash
python3 scripts/verify-release.py
xcodebuild -project DropPointNative.xcodeproj -scheme DropPointNative \
  -configuration Debug -derivedDataPath .build/Debug test
xcodebuild -project DropPointNative.xcodeproj -scheme DropPointNative \
  -configuration Release -derivedDataPath .build/Release \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build
```

有新功能或修复时先验证相应回归，再跑全量。2026-11-12 的 2.0.7 共运行 119 项测试，118 项通过，1 项因屏幕录制未授权跳过。Universal Release 构建覆盖 arm64 与 x86_64，本机执行测试覆盖当前架构和系统。

## 绑定源码和安装包

先提交经过测试的应用源码，再给构建产物写入对应提交及源码指纹，然后签名。不要在写入指纹后修改应用输入或资源。

```bash
python3 scripts/verify-release.py --stamp .build/Release/Build/Products/Release/DropPoint.app
scripts/sign-local-release.sh .build/Release/Build/Products/Release/DropPoint.app
```

本机签名脚本沿用当前已安装版本的 Apple 签名身份。首次签名时可通过 `DROPPOINT_SIGNING_IDENTITY` 指定有效证书身份。

退出旧版后，运行 `scripts/install-local-update.sh /path/to/DropPoint.app`。安装前会验证新版是否满足旧版的签名要求。检查失败时中止更新，现有安装继续可用。旧版备份保存为 `~/Library/Application Support/DropPoint/Update Backups` 下的 ZIP。只检查而不安装可加 `--check`。迁移签名身份时，明确接受可能需要重新授权后，可用 `--allow-signing-change` 执行一次覆盖安装。

```bash
python3 scripts/verify-release.py --app /Applications/DropPoint.app \
  --reference .build/Release/Build/Products/Release/DropPoint.app
```

本机可继续使用当前安装版的 Apple Development 身份。对外分发应固定使用同一 Developer ID Application 身份并公证。切换身份后，macOS 可能要求为当前安装副本重新授权。

推送使用普通 fast-forward 更新，保留历史；先确认云端主分支没有新提交。版本标签应指向同一已验证提交，不强制改写旧标签。发布二进制发行包是独立动作，代码推送本身不会更新 GitHub Releases 下载资产。

## 尚需实机验证

- 系统授权后的实际连续截图及授权撤销/重新授予。
- Finder 和浏览器的真实拖入、拖出，以及拖放期间关闭文件架。2.0.6 已在 macOS 27.3 实测 Codex 输入框图片拖入。
- 物理键盘左右 Command、全局晃动和修饰键唤出。
- 多显示器布局、设置窗口移动、浅/深桌面材质和 macOS 14 等旧系统。

自动化覆盖应用自身的生命周期、导入、帧时长、命中检测、文件不覆盖和设置迁移，不宣称所有第三方服务与硬件组合均已无缺陷。
