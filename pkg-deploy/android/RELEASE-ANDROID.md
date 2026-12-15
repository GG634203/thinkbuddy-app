# ThinkBuddy Android 发布手册

> 适用对象：ThinkBuddy 安卓端（`com.thinkbuddy.app`），应用内更新走
> `https://thinkbuddy.hanyoai.com/update/`，发布用 `pkg-deploy/android/publish-android.sh`。
>
> 本文所有行号对应当前 master 工作区。改动相关文件后请顺手更新本文件。

---

## 0. 三个不可逆的前提（先读这一节）

| 事项 | 现状 | 为什么不可逆 |
|---|---|---|
| **包名** `com.thinkbuddy.app` | 已改（`build.gradle.kts:36`） | 包名是应用的身份。上线后再改，系统视为另一个应用：老用户收不到更新、看不到自己的数据、无法覆盖安装 |
| **签名密钥** | **本机没有**，`android/key.properties` 与 `*.jks` 都不存在 | 只有同一把密钥签的包才能覆盖安装。中途换钥 = 全体用户卸载重装，本地数据全丢 |
| **更新目录** `/var/www/app/static/update` | 线上**目前全部 404**（curl 实测），目录里还没有文件 | 文件落进去才有 `200`。404 不是"路由没配"，因为返回的不是首页 HTML |

发布第一版之前，下面两件事必须先有答案，否则任何"打包上传"都做不成：

1. **密钥从哪来**：要么你手上已有 keystore（放密码管理器 / U 盘），要么现在生成一把并离线备份两份。
   没有密钥时 `flutter build apk --release` 会**直接失败**——这是故意的闸门
   （`build.gradle.kts:85-93`，Cline 已经把"缺 key.properties 就退回 debug 签名"的回退删掉了）。
2. **ctl1 怎么连**：脚本需要 `DEPLOY_HOST` / `DEPLOY_USER`，以及本机能登 ctl1 的 ssh key
   或密码。`10.8.65.1:22` 实测可达（2026-12-15 复测），本机 `~/.ssh` 为空，所以走密码登录，
   首次连接要确认指纹 —— 这一步必须在你自己能交互的终端里跑，远程协助代输不了密码。

---

## 1. 代码中需要与"下载路径 / 包名"同步的位置

### 1.1 下载路径：唯一源是 `AppBrand`，但有三条隐性契约

| 位置 | 当前值 | 说明 |
|---|---|---|
| `lib/core/branding/app_brand.dart:52` | `https://thinkbuddy.hanyoai.com/update/release.json` | 清单地址。客户端每次带 `?t=<毫秒>` 防缓存（`update_source.dart:96-98`） |
| `lib/core/branding/app_brand.dart:61-63` | `https://thinkbuddy.hanyoai.com/update/thinkbuddy.apk` | 安装包地址，由 `androidPackageFileName` 拼出 |
| `lib/core/branding/app_brand.dart:40` | `androidPackageFileName = 'thinkbuddy.apk'` | **固定别名**。脚本每次用硬链接覆盖它 |
| `lib/core/branding/app_brand.dart:67` | `https://thinkbuddy.hanyoai.com/` | "打不开安装包时"跳转的下载页 |
| `pkg-deploy/android/publish-android.sh:32` | `DEFAULT_BASE_URL` 同上 | 脚本侧默认值，改了要跟着改，否则自检验的是错地址 |

**除了这几个常量，全项目没有第二处硬编码域名**（已 grep 验证：`hanyoai` 只出现在
`app_brand.dart`、`provider_oauth.dart:13`（tokengine 后端，与应用内更新无关）和发布脚本里）。

三条隐性契约，改路径/改文件名时必须一起满足：

1. **文件名三方一致**：`AppBrand.androidPackageFileName` == 服务器上的固定别名 ==
   `release.json` 里的 `filename`。`update_manifest.dart:202-215` 对 Android 直接返回
   `AppBrand.androidPackageFileName`，而 `update_provider.dart:76` 的 `invalidPackage`
   会拿它和清单里的 `filename` 比对；不一致会被判成"包有问题"，把用户引到浏览器下载页。
   我们脚本写清单时 `filename` 写的就是 `ALIAS_NAME`，天然对齐。
2. **必须 HTTPS + 200 + 不能是 HTML**：`UpdateHttp` 拒绝非 https（`update_source.dart:30-32`）；
   `_json()` 非 200 直接抛 `HttpException`（`:77-80`）；
   `UpdateHttp.missing()` 把 `404` 和 `200 + content-type: text/html` 都当作"包不存在"
   （`:59-65`）。站点若把 404 兜底成首页，客户端表现为"检查更新失败"而不是"没有新版本"。
3. **必须支持 Range / 返回精确的 Content-Range**：断点续传要求 `206` 且
   `Content-Range: bytes <start>-<total-1>/<total>` 严格匹配（`update_downloader.dart:115-122`）。
   nginx 静态文件默认满足；用对象存储/CDN 时要确认分片返回格式。

### 1.2 包名：`applicationId` 改了，但 `namespace` 故意没改

| 位置 | 值 | 要不要动 |
|---|---|---|
| `android/app/build.gradle.kts:36` | `applicationId = "com.thinkbuddy.app"` | ✅ 已改，**上线后冻结** |
| `android/app/build.gradle.kts:10` | `namespace = "com.psyche.kelivo"` | ❌ **不要动**。它决定 `R` 类和 Kotlin 包路径，改了要搬 `android/app/src/main/kotlin/com/psyche/kelivo/**` 六个目录，且与运行行为无关 |
| `android/app/src/main/AndroidManifest.xml:138` | `android:authorities="${applicationId}.workspace.documents"` | ✅ 自动跟随，无需改 |
| `.../workspace/WorkspaceDocumentsProvider.kt:30` | `context.packageName + ".workspace.documents"` | ✅ 自动跟随，无需改 |
| `lib/utils/kelivo_file_uri.dart:162-166` | 白名单已含 `com.thinkbuddy.app` | ✅ 已同步。**这是最容易漏的一处**：漏了会导致历史沙盒文件路径识别失败 |
| `AndroidManifest.xml:108` | `android:scheme="psyche.kelivo"`（OAuth 回调） | ❌ **不要改**。这是 tokengine 服务端注册过的 `redirect_uri`，跟包名无关，改了 OAuth 直接断 |
| `android/app/src/main/res/values/strings.xml` | `app_name = ThinkBuddy` | ✅ 桌面图标名走这里，与包名无关 |

**潜在影响与遗漏风险**

- 若**曾经**有人装过 `applicationId = com.psyche.kelivo` 的内测包：新包在系统里是另一个应用，
  既不能覆盖升级、也读不到旧数据（`allowBackup=false`，系统备份也帮不上）。这类机器必须先卸载。
  同一套逻辑还有另一个副作用：老内测包是 `1.3.7+89`，新版本 `1.0.0+1`，**版本号更小**，
  `UpdateManifest.compareTo`（`update_manifest.dart:148-151`）返回负数 → 它永远看不到"有新版本"。
- 桌面端更新入口被 `appUpdatesEnabled => Platform.isAndroid`（`app_brand.dart:36`）限定，
  Windows/macOS/Linux 不显示更新 UI，PC 走原有的 `publish-installers` 那条链路，两条链路互不干扰
  （我们的脚本不读也不写 `latest.json`）。
- `AndroidManifest.xml:47` 的 `usesCleartextTraffic="true"` 建议后续收紧，但它跟更新链路无关，
  不在首版阻塞项里。

---

## 2. 每次版本更新上线要做什么

### 阶段 A：定版本号（三处必须一致）

| 要改的地方 | 规则 |
|---|---|
| `pubspec.yaml:19` `version:` | `主.次.修+构建号`，如 `1.0.0+1` → `1.0.1+2`。构建号按 1、2、3 往上数 |
| 发布命令 `VERSION=` | 与 pubspec 的营销版本一致；`BUILD=` **不用传**（见下） |
| 下载页文案 / `notes.json` | 展示用，跟着写 |

- **构建号（`+N`）必须严格递增**。Android 只允许 versionCode 更大的包覆盖安装，
  客户端也只有在 `build` 变大时才认为可装（`update_manifest.dart:143-151` 的注释写明了这点）。
- **但清单里的 `build` 是 `2000+N`，不是 `+N`**：Flutter 3.50.1 产出 APK 时会把 `+N`
  偏移成 `2000+N`（实测 `1.0.0+1` → `2001`，`1.3.7+89` → `2089`）。客户端拿
  `package_info` 的 `buildNumber`（就是 versionCode）和清单的 `build` 比，两边必须是同一个数。
  所以 CI 和本地脚本都**直接从 APK 读**，不要按 pubspec 手填 —— 一旦不同源，
  「同版本号热修」会被判成"线上更旧"，更新提示永远不出现。
- 只改营销版本、不改 `+N` → 用户能看到"有新版本"但装不上 → 这是最难查的一类工单。

### 阶段 B：配置检查（1 分钟，别跳）

- [ ] `android/key.properties` 存在，且 `storeFile=key.jks`（CI 里由 Secrets 落到 `android/app/key.jks`）
- [ ] 用的是**同一个**上传密钥，不是新生成的
- [ ] `K8S_POD` 指向 `geekai-*` 的 API Pod（**别用 `K8S_SELECTOR` 裸跑**，同前缀还有 `geekai-tika` / `geekai-web`）
- [ ] `POD_UPDATE_DIR` 仍是 `/var/www/app/static/update`（PVC 持久化目录）
- [ ] `BASE_URL` 没被环境变量意外覆盖

### 阶段 C：构建与测试

**首选 `.github/workflows/release-android.yml`**（它内部复用 `build-apk.yml` 的构建步骤，
所以签名闸门、内置镜像校验、proot 校验、ABI 校验、体积上限都在）：

```
Actions → release-android → Run workflow
  publish = false  → 只构建，产物是 Artifacts 里的 android-release
                      （thinkbuddy.apk + release.json + notes.json + certs.txt）
  publish = true   → 构建完直接推到更新目录（需要自托管 runner，见 3.4 说明）
```

它对发布多做了四件事，都是本地脚本没有的：

1. 从 `pubspec.yaml` 读营销版本并校验；`build` 则从 APK 的 `versionCode` 读，
   并校验它等于 `2000 + pubspec 的 +N`（Flutter 的偏移规则一变就红，不让错配的清单上线）
2. 拉线上 `release.json` 比对，**新版本不大于线上就直接红**（防止发一个客户端不认的版本）
3. 用 jq 生成与本地脚本字段完全一致的 `release.json`，并用客户端那套约束回验
4. 把版本 / 大小 / SHA-256 / 证书指纹写进 run 摘要，直接可复制到下载页

本地构建（需要 `android/key.properties`）：

```bash
flutter build apk --release --split-per-abi --target-platform android-arm64
# 产物：build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
```

> **本机不要构建，这不是环境洁癖**：`android/gradle.properties` 里 CI 用的
> `-Xmx8G -XX:MaxMetaspaceSize=4G` 是 GitHub runner（16G/4C）验证过的组合。
> 这台 15.7G 的机器开着 IDEA（常驻 2~3G）时提交上限只剩约 5GB，构建跑到
> `assembleRelease` 就会 OOM：控制台只有 `Gradle build daemon disappeared unexpectedly`，
> 根因在 `android/hs_err_pid*.log`（`Native memory allocation (mmap/malloc) failed`）。
> 2026-12-14 晚实测 4 次（8G / 4G / 3G 堆）全部失败，最后连 Dart 工具自己也 OOM 了（`EXIT=127`）。
> **结论：构建一律走 CI。** 真要在本地试，把 jvmargs 临时改成
> `-Xmx3G -XX:MaxMetaspaceSize=768m` 并加 `org.gradle.workers.max=2`，且**先关掉 IDEA**，
> build 完改回 8G。
> 构建中途想手动清理：`cd android && ./gradlew --stop`。

- [ ] `dart analyze` 无 error
- [ ] `flutter test`（本机曾因 MSVC/native assets 报错，改用 CI 跑）
- [ ] 装到真机，冷启动进主界面（更新逻辑本身不阻塞启动）
- [ ] 设置里能看到"检查更新"，点一次，无更新时提示"已是最新"

### 阶段 D：发布

两条路，二选一。

**路线 1：CI 直接发（推荐，前提是有自托管 runner）**

```
Actions → release-android → Run workflow → publish 勾上 → Run
```

`publish=true` 那个 job 跑在 `[self-hosted, thinkbuddy-deploy]` 上，要求那台机器
**能访问 ctl1**。ctl1 是 `10.8.65.1`（内网地址），GitHub 托管 runner 在公网，SSH 根本到不了——
这是这条路唯一的硬门槛。runner 上需要 `bash/ssh/scp/curl/sha256sum/kubectl/jq/flock`。

需要的 secrets（`DEPLOY_SSH_KEY` / `DEPLOY_KNOWN_HOSTS` / `DEPLOY_HOST` / `DEPLOY_USER`，
可选 `DEPLOY_PORT` / `K8S_NAMESPACE` / `K8S_POD` / `K8S_CONTAINER`）写在
`release-android.yml` 文件末尾的注释里。

**路线 2：CI 构建 + 本地发布（没有 runner 时）**

```bash
# 1) 从 run 页面下载 Artifacts 里的 android-release，解出 thinkbuddy.apk / release.json / notes.json
# 2) 在能连 ctl1 的机器上：
VERSION=1.1.0 \
DEPLOY_HOST=<ctl1> DEPLOY_USER=ht \
NOTES_FILE=notes.json \
K8S_POD=<geekai-api pod 名> \
bash pkg-deploy/android/publish-android.sh thinkbuddy.apk
```

> VERSION 与 pubspec 的营销版本一致即可，**BUILD 不用传** —— 脚本会从 APK 里读
> versionCode（`1.0.0+1` 读出来是 `2001`），和 CI 生成的 `release.json` 同源。
> 万一机器上没有 aapt2，才需要显式补 `BUILD=<versionCode>`。
>
> `release.json` 由脚本在 ctl1 上重新生成，
> CI 那份用于让你先核对内容，不要手工覆盖线上文件。

脚本做的事，以及为什么这个顺序不能改：

1. 本地校验 APK 魔数是 `PK`（防把 HTML 当 APK 发出去）
2. 上传到 ctl1 的临时目录（`/tmp/thinkbuddy-android.XXXXXXXXXX`），由 ctl1 上的 `jq` 生成 `release.json`
3. `flock` 互斥，防止两个人同时发
4. `kubectl cp` 进 Pod 内 `.release-XXXXXXXXXX` 暂存目录
5. **先落 APK → 再落固定别名 → 最后落 `release.json`**。反序会出现"客户端查到新版本、下载到的还是旧包"
6. 旧清单备份成 `release.json.bak`
7. 公网自检：归档包 200 / Content-Type 非 html / Content-Length 对齐 / Range 206、别名 200、清单是 JSON 对象

注意：`VERSION` 只决定归档文件名 `ThinkBuddyAndroid-dt<version>.apk`，**客户端只读
`thinkbuddy.apk` 这个别名**。所以顺序绝不能反过来（先改清单、后换别名）。

### 阶段 E：验证

- [ ] 脚本最后打印"公网自检通过"
- [ ] 手机打开 `https://thinkbuddy.hanyoai.com/update/release.json`，`version`/`build` 是新值
- [ ] 上一版 App 点"检查更新" → 出现更新提示 → 下载进度正常 → 系统安装器弹出 → 覆盖安装成功
- [ ] 安装后"关于"里版本号正确，且**本地数据还在**（沙盒路径白名单没被破坏）
- [ ] 断点续传：下载中途杀进程，重进应能续传（`Range` 206）

### 阶段 F：回滚

三档，从轻到重：

1. **发 hotfix**：`build` 再 +1，这是唯一能让已升级用户回到正常状态的手段。
2. **撤下更新提示**：把 `release.json` 恢复成 `release.json.bak`（上一版）。
   效果是新用户只会下载到旧包，**已经升级的用户不会被降级**（客户端只升不降）。
3. **彻底下架**：nginx 把 `/update/` 返回 403/404。客户端会显示"检查更新失败"，
   不影响已安装版本继续使用（更新是可选路径，不阻塞启动）。

**做不到的事**：让用户"降级"到旧版本。Android 不允许 versionCode 回落覆盖安装，
所以别指望回滚能修复一个有数据损坏 bug 的版本——那种情况只能 hotfix 前滚。

---

## 3. 首版（1.0.0+1）可直接执行的清单

> 完成标准都写成"可观测的结果"，不要凭感觉打勾。

### 3.1 准备阶段

| # | 事项 | 完成标准 |
|---|---|---|
| P1 | 确认 `com.thinkbuddy.app` 不会再变 | 团队内一句话确认；本文第 0 节的两个"不可逆"已读过 |
| P2 | 生成/取出 release keystore | `keytool -list -keystore <文件> -v` 能列出条目，`有效期` > 25 年。**2026-12-14 已在 `C:\Users\70391\thinkbuddy-signing\thinkbuddy-release.jks` 生成一把（别名 `thinkbuddy`，密码与指纹见同目录 `README-密钥说明.txt`）**；若你们另有正式密钥，用你们的并删掉这把 |
| P3 | keystore 离线备份两份 | 两份不在同一物理位置；密码与文件分开存；能凭备份复原（演练一次） |
| P4 | 配 4 个 GitHub Secrets | `SIGN_KEYSTORE_BASE64` / `KEYSTORE_PASSWORD` / `KEY_ALIAS` / `KEY_PASSWORD` 在仓库 Settings → Secrets 里可见（值不可见即正确）。**没配的话 CI 会在「签名状态」那步直接红**，这是故意的 |
| P5 | 拿到 ctl1 的登录方式 | 本机 `ssh <user>@<host> 'kubectl get pod -n thinkbuddy'` 能出结果 |
| P6 | 记下目标 Pod 名 | `kubectl get pod -n thinkbuddy` 里那个 `geekai-xxxx-xxxxx`（Running） |
| P7 | （只在想用 CI 发布时才需要）部署 secrets + 自托管 runner | `DEPLOY_HOST`/`DEPLOY_USER`/`DEPLOY_SSH_KEY`/`DEPLOY_KNOWN_HOSTS` 已配；`Settings → Actions → Runners` 里有一台带 `thinkbuddy-deploy` 标签的机器，且它能 `ssh` 到 ctl1、能 `kubectl get pod -n thinkbuddy` |

### 3.2 代码与配置检查

| # | 事项 | 完成标准 |
|---|---|---|
| C1 | `pubspec.yaml` 版本 | `version: 1.0.0+1` |
| C2 | `applicationId` | `grep applicationId android/app/build.gradle.kts` → `com.thinkbuddy.app` |
| C3 | `namespace` 未被误改 | 仍是 `com.psyche.kelivo`；`android/app/src/main/kotlin/com/psyche/kelivo/` 目录未重命名 |
| C4 | 更新三个 URI | `grep -n hanyoai lib/core/branding/app_brand.dart` → 3 处均指向 `thinkbuddy.hanyoai.com`，路径含 `/update/` |
| C5 | 固定别名 | `androidPackageFileName == 'thinkbuddy.apk'`，且与脚本 `ALIAS_NAME` 一致 |
| C6 | 沙盒白名单 | `lib/utils/kelivo_file_uri.dart` 的 `_knownBundleIds` 含 `com.thinkbuddy.app` |
| C7 | 更新说明按钮 | `showReleaseNotesLink = false`（决定长期保持，勿改） |
| C8 | 桌面端不受影响 | `appUpdatesEnabled => Platform.isAndroid` |
| C9 | 签名闸门 | 本地 `flutter build apk --release` 在**没有** `key.properties` 时报错（而不是偷偷用 debug 签名） |

### 3.3 构建与测试

| # | 事项 | 完成标准 |
|---|---|---|
| B1 | 触发 CI：Actions → **release-android** → Run workflow | 工作流绿，`flutter_version=3.50.1`，`bundle_image=true`，`publish=false` |
| B2 | 产物校验通过 | 日志里出现 `✅ 内置镜像在包里`，无 `::error::`；`manifest` job 打出"版本检查通过"（首次发布显示"线上还没有 release.json"） |
| B3 | 取值 | run 摘要里直接有版本 / 大小 / SHA-256 / 证书指纹，复制即可 |
| B4 | 下载 artifact | `android-release` 解出 `thinkbuddy.apk` + `release.json` + `notes.json`，APK 体积 60~150MB |
| B5 | 真机冒烟 | 安装后能冷启动、能发一条消息、旧数据（沙盒文件）可见 |
| B6 | 静态检查 | `dart analyze` 0 error |

### 3.4 发布操作

| # | 事项 | 完成标准 |
|---|---|---|
| R1 | 先空跑自检 | `bash pkg-deploy/android/publish-android.sh --check` → 现在应报 404（目录还空着），说明域名通、路径对 |
| R2 | 正式发布 | **有自托管 runner**：release-android 勾 `publish=true`，`publish` job 绿；**没有**：本地跑脚本带 `K8S_POD=<P6 记下的名>`，打印 `已更新: ThinkBuddyAndroid-dt1.0.0.apk + thinkbuddy.apk + release.json` |
| R3 | 公网自检 | 打印 `公网自检通过: APK 200/206、固定别名 200、清单是 JSON`（CI 路线里是 `verify` job） |
| R4 | 若 R3 报 `text/html` 或"没有 Content-Type" | 退出码 **3** 表示文件已经进 Pod、只是自检没过（不是发布失败，别重传）：先 `--check` 复跑一次排除本机 CONNECT 代理的偶发空响应；仍报 `text/html` 就去改 nginx 的 `location /update/` 指向 `/var/www/app/static/update`，改完只需重跑 `--check` |
| R5 | 清单缓存 | `curl -sI https://thinkbuddy.hanyoai.com/update/release.json` 建议带 `Cache-Control: no-cache`；没有就加，否则客户端可能读到旧清单 |

### 3.5 发布后验证

| # | 事项 | 完成标准 |
|---|---|---|
| V1 | 清单内容 | 浏览器打开 `release.json`：`version=1.0.0`、`build=2001`（Flutter 把 pubspec 的 `+1` 算成 `2000+1`）、`filename=thinkbuddy.apk`、`notes.zh`/`notes.en` 都非空 |
| V2 | 别名指向 | `curl -sIL https://thinkbuddy.hanyoai.com/update/thinkbuddy.apk` → 200，`Content-Length` 等于本地文件字节数 |
| V3 | 断点续传 | `curl -s -o /dev/null -w '%{http_code}' -r 0-1023 <别名>` → `206` |
| V4 | 归档包可下 | `ThinkBuddyAndroid-dt1.0.0.apk` 返回 200（这是给人下载/回滚用的） |
| V5 | 跨版本升级演练 | 装一个 `build=1` 的包 → 把 CONFIG 的 build 临时调成 2 发一次 → 客户端能提示并装成功 → 再发回真版本 |
| V6 | 下载页 | 首页上的下载按钮指向的也是 `thinkbuddy.apk`，SHA-256 与 B3 一致 |
| V7 | 失败态 | 断网时点"检查更新"只提示失败，不崩、不卡启动 |

---

## 4. 已知缺口（不影响首版，但要知道）

| 缺口 | 影响 | 后续可选做法 |
|---|---|---|
| 客户端**不校验** `sha256` | `release.json` 里的 sha256 只给人核对；服务器文件被手工替换时客户端拦不住 | 在 `update_downloader.dart` 下载完成后算一遍 sha256 再放行（需要引入 crypto 包并改 `UpdateManifest` 解析） |
| 只有一条下载源 | 站点挂掉就完全无法更新（历史 Kelivo 镜像签名不同，故意不用） | 增加第二个自有源，且必须同一把密钥签 |
| `release.json` 无签名 | 清单可被中间人篡改（HTTPS 已挡大部分） | 用固定公钥对清单签名，客户端验签 |
| 版本只能前滚 | 数据损坏类 bug 无法回滚 | 靠灰度 + hotfix 纪律 |
