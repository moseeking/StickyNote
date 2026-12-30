# StickyNote 更新配置

StickyNote 默认使用 [moseeking/StickyNote 的 GitHub Releases](https://github.com/moseeking/StickyNote/releases)。Sparkle 读取 [最新正式版的 appcast.xml](https://github.com/moseeking/StickyNote/releases/latest/download/appcast.xml)，核验清单签名、应用标识和更新包签名。首个正式版上传清单之前，此链接会返回 404。自动检查默认关闭，开启后约每天检查一次，安装前需要用户确认。

## 签名和独立构建

工程里的 `STICKYNOTE_UPDATE_PUBLIC_KEY` 是可以公开的验证公钥。正式发布使用 macOS 钥匙串中账户名为 `StickyNote` 的 Sparkle 密钥。请在受信任的发布机上单独做好加密备份，切勿把私钥或令牌放入仓库、日志、构建配置或发布附件。构建和测试无需私钥。

独立发行分支时，更换应用标识、更新仓库和公钥，避免安装上游更新。可以按 [Sparkle 官方说明](https://sparkle-project.org/documentation/#signing-your-updates) 用 `generate_keys --account 自己的账户名` 生成自己的密钥，再将公钥配置到发行目标。也可以清空仓库和公钥来关闭更新。保留有效仓库但未配置公钥时，「关于」只提供 GitHub 发布页链接。

```xcconfig
STICKYNOTE_UPDATE_REPOSITORY = OWNER/REPOSITORY
STICKYNOTE_UPDATE_PUBLIC_KEY = BASE64_PUBLIC_KEY
```

## 发布新版本

1. 递增应用的 `CURRENT_PROJECT_VERSION`，更新用户看到的 `MARKETING_VERSION`。保留应用标识和更新公钥。检查成品 Info.plist 内的 `SUFeedURL`、`SUPublicEDKey`、`CFBundleVersion`。
2. 用 Developer ID 签名并公证 Release 应用，完成装订后再制作最终 ZIP。保留应用内部的符号链接和执行权限。不要发布 `.app-dist` 中的本地调试包。
3. 将 ZIP 放到独立的空目录中。可加入同名的 Markdown 更新说明。用这次发布的实际仓库、标签和附件目录生成清单。先设置 `TAG` 为这次的 GitHub 标签、`RELEASE_DIR` 为附件目录。下载地址固定到具体标签，避免新旧版本混用。

```sh
REPO=moseeking/StickyNote
tools=.derivedData/SourcePackages/artifacts/sparkle/Sparkle/bin
"$tools/generate_appcast" --account StickyNote --maximum-deltas 0 \
  --download-url-prefix "https://github.com/$REPO/releases/download/$TAG/" \
  --release-notes-url-prefix "https://github.com/$REPO/releases/download/$TAG/" \
  "$RELEASE_DIR"
"$tools/sign_update" --account StickyNote --verify "$RELEASE_DIR/appcast.xml"
```

4. 在同一 Release 草稿中加入生成的 `appcast.xml`、ZIP 和清单引用的说明文件。签名后修改文件须重新生成清单。正式发布时确认该 Release 是 Latest，匿名下载地址可用。用上一版验证检查、稍后再说、安装及重启后的草稿恢复。

如果还有未保存编辑、同步冲突或本机历史异常，先处理这些问题，再从「通用 → 关于」重新检查更新。
