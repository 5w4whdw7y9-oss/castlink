# 出一个能装的包（换包名、换名字）

想把它和作者那份装在同一台手机上，或者只是想让桌面上的图标分得出哪个是自己的，改两处就够了：

| 改什么 | 在哪 | 这一份里的值 |
|---|---|---|
| 包名 | `App/CastLink.xcconfig` 的 `CASTLINK_BUNDLE_PREFIX` | `com.castlink.media` → 包名 `com.castlink.media.CastLink` |
| 桌面上那个名字 | 同文件的 `CASTLINK_DISPLAY_NAME` | `CastLink 媒体键` |

包名必须和作者那份（`org.castlink.example.CastLink` 一类的默认值）**不一样**：同名装第二份，系统要么当作
升级把旧的那份换掉，要么因为签名不同直接拒绝安装。前缀用自己独有的就行；用免费 Apple ID 签名也一样能装。

## 两条路，选一条

**一、有 Mac：一条命令**

```sh
Tools/xcode/package-ipa.sh                       # 不签名，装的时候自己重签
Tools/xcode/package-ipa.sh signed --team ABCDE12345   # 用你的团队签名导出
```

第一条给的 `.ipa` 在 `build/ipa/CastLink-<提交号>-unsigned.ipa`，形状是 `Payload/CastLink.app`，
Sideloadly、AltStore、TrollStore 都认。它自带一遍发布前检查（`Tools/xcode/check-release-package.sh`）：
里面有配件私钥或者描述文件就当场拒绝，不会悄悄打出来。

带不带配件身份（`~/.mfi-cert` 那三个文件）由 `--with-identity` 决定。不带的话，装上之后在 App 的
「设置 → MFi 证书」里导入，效果一样；带的话包里就有私钥，**那份只能自己用**。

**二、没有 Mac：GitHub Actions 上打**

`.github/workflows/ipa.yml` 是手动触发的：fork 一份、在自己仓库的 Actions 里点 Run workflow，
跑完这一次运行页面底部有 `CastLink-ipa` 压缩包，里面就是 `.ipa`。它只打不签名的包（不需要任何密钥）。
包名前缀和桌面名字都能在触发时填。

三件容易踩的事：

1. **这个工作流文件得在默认分支上**，Actions 里才出现得了 Run workflow 那个按钮。换句话说起见，把改动推到
   `main`：`git push origin media-keys:main`。另开一个分支推上去，按钮不会出现。
2. fork 之后要先在 Actions 页面点一次「I understand my workflows, go ahead and enable them」。
3. 公开仓库的 macOS 分钟数不计费。`macos-26` 是正式版镜像（2026 年 2 月起 GA），跑不通先看日志里
   `error:` 那几行；换成 `macos-15`（Xcode 16.4 / Swift 6.1）多半会撞上并发检查那一条编译错误，所以留在 26。

## 装到手机上

- **7 天限制**：免费 Apple ID 签出来的 App 七天后过期，重签一次即可；付费开发者账号一年。
- **Sideloadly / AltStore**：把 `.ipa` 拖进去，填自己的 Apple ID。工具会用你给的包名重签，
  所以这里的包名只影响「装上去之后能不能和原来那份并存」——两边不一样就并存。
- **TrollStore**：不用签名，直接装，不过要 iOS 14–16.6.1（或 17.0）那一档的系统。
- 装完打不开就去看手机的「设置 › 隐私与安全性 › 开发者模式」有没有开。

## 怎么确认装上去的是这一版

App 的「设置 › 版本」显示的是包里的提交号和编译时间（`Tools/xcode/build-stamp.sh` 写进 Info.plist 的）。
`git log --oneline` 里对得上的那一位，就是手机上这一份。诊断记录的开头也写着同样两行。

## 出问题看哪里

- 编不过：`build/ipa/archive.log`；签名导不出：`build/ipa/export.log`。
- 「两步都哑」这类方向盘问题，看 `docs/MEDIA-KEYS.md` 里那张判断表。
