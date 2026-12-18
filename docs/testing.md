# 验证

## 固定的滚动截图主流程

目标 App 内容起点 → 控制中心点击「皮蛋」→ 确认系统全屏共享并返回内容 → 滚动 → 点击或展开灵动岛中的皮蛋实时活动并点击「完成」→ 自动保存到系统「照片」→ 相册查看。

这是用户于 2026-11-20 确认的使用和验收路径。用户已确认实际使用正常。上架准备沿用该确认，具体问题先用留存输入在 Mac 上复现和回归。再次从控制中心停止等其他路径须经用户明确要求才纳入范围，其测试结果不作为当前上架阻塞项。手机操作遵守 [AGENTS.md](../AGENTS.md) 的单独授权和累计时限。

## 本地自动化

所有默认检查不需要私人素材或历史 Harness 状态。需要 macOS、Xcode 27、Swift 6 和 Python 3。命令行构建不会安装应用或操作 GUI。

```sh
python3 scripts/generate_project.py
python3 scripts/check_public_tree.py
python3 scripts/prepare_store_site.py --check
python3 scripts/check_store_materials.py
bash scripts/check.sh unit
bash scripts/check.sh config
python3 scripts/check_alarm_data.py
swift scripts/generate_icon.swift --check
bash scripts/check.sh device-build
python3 scripts/check_store_mode.py
bash scripts/check.sh store-archive
python3 scripts/check_release.py --mode local --app .build/StoreArchive.xcarchive/Products/Applications/ScrollStitchStore.app
```

`unit` 包含 Swift 核心、图像测试及 Python 发布检查的负例。重点验证：拼图排序/裁剪/导出像素和元数据、取消与事务恢复、往返滚动和换页重建、失败缓存重试、Photos 写入账本、2026 年每一天规则、2027 年放假与补班、跨年排程及缺年保护、单次闹钟的日期边界与停止后重启、下载完整性与版本优先级、年度修正后的取消/补排及离线重启。单次闹钟到点时保留系统仍持有的排程，成功回读确认排程消失后自动停用；授权等待期间收到停止操作时，即使回读失败也必须保留停用状态。相册和 AlarmKit 适配器使用测试替身，不把替身成功当作系统响铃或真实相册写入。

闹钟回归还覆盖已有 1024 条归属时的跨日恢复、在系统仍确认排程或无法读取时保留归属，以及重启去重和其他来源闹钟的保护。使用 AlarmKit 替身验证按年度排到 2027 年末、容量不足时保留已排项目、停止一项后的续排，以及实际最后日期之前存在未确认项目时的计数。

可单独运行变化相关场景，例如：

```sh
swift test --scratch-path .build/tests --filter CapturePipelineTests
swift test --scratch-path .build/tests --filter VerticalCardCaptureTests
swift test --scratch-path .build/tests --filter Workday
swift test --scratch-path .build/tests --filter ProductInformationTests
bash scripts/check_holiday_endpoint.sh
```

最后一个命令使用生产下载代码读取真实 GitHub Pages 入口，在临时目录缓存并校验年度文件，然后重新打开离线缓存；不修改博客或手机。它需要网络，属于可选在线检查，失败不会被解释为离线功能失败。

`VerticalCardCaptureTests` 使用与本轮真机相同的 1206×2622 帧尺寸，包含 36 张重复布局、不同编号的浅色卡片，以及变速拖动轨迹。通过实际 JPEG 归档和 CapturePipeline，核对输出完整高度、每行原始 RGB 像素和编号区域，避免仅凭状态为 complete 或总高度判定通过。Harness 另记录 83 帧工作负载的精细对齐窗口数与处理耗时预算。开头恢复回归在两段有效画面间插入无法匹配的过渡帧，要求继续回溯并恢复完整首屏。末尾画面没有重叠的纵向回归要求返回可恢复失败并保留全部原帧。

`CapturePipelineTests` 比较短滚动、滚动中停留、末帧展开灵动岛与清晰基线的成品 SHA-256。顶端被遮挡但下方内容不相连时必须报错。尺寸变化或同尺寸旋转时核对每段的输出顺序和尺寸，后一段断帧时不得发布前一段。恢复测试另覆盖索引缺失、账本损坏、共享锁占用和暂时读取失败。

长截图回归另覆盖首屏失联、4 像素宽的闪动光标、末帧仅间隔 100 毫秒、暂停时补帧、末帧写入失败和迟到帧。检查帧时间戳、成品摘要及是否允许保存。对比移动滚动条与固定边缘装饰，验证后者仍然保留。会话测试在用户确认后重新模拟占用、账本变化和损坏，确保待确认的照片不会随失败素材删除。

模拟器可用系统设置页的滚动画面作输入，回放到独立测试工程的采样回调，并比对相册文件和菜单顺序。回放不能验证系统共享和灵动岛触控。关闭实时活动或模拟创建失败时，检查提示以及没有启动采集。闹钟验证可在「未来安排」中关闭一个工作日、重新打开应用核对例外、恢复默认并确认删除测试闹钟。

闹钟账本写满 1024 条后，编辑规则并撤销旧排程，只有系统回读确认旧事件消失才可在本轮补排。回读失败时保留归属，不盲目提交。

`Tools/ScrollReplay` 可回放外部提供的帧目录并比较独立基线；输入不随仓库发布。历史真实素材及作品备份已经移除，默认检查不再引用它们。不要生成“真机通过”收据来替代缺少的设备证据。

本地单元测试和构建不能证明控制中心启动、系统共享确认、后台/锁屏生命周期、实际照片写入、静音/专注下响铃、重启后行为。这些需要明确授权的设备验收。设备安装、证据采集与测试数据清理应单独记录；额外设备矩阵、iCloud Photos 和真实低磁盘/内存压力不是本次本地审查覆盖范围。

滚动截图的本地测试使用合成图片和 Photos 替身，核对所有页确认后才释放媒体、保留写入账本，以及清理中断后的重试。真机应在系统「照片」打开实际长图，并核对皮蛋首页只显示完成提示。验证升级时，分别核对已确认保存的旧缓存和仍待确认的写入记录。

实况拼图回归使用合成的配对 MOV 素材，并解码成品关键帧，核对两段动态同步变化、静态行、裁剪、背景和间距。另校验封面与视频的配对标识、静音、重新打开草稿以及相册写入待确认时的防重复行为。

## Store 模拟器验证

三个标签首页在页面顶部使用左对齐的大标题，右上角显示「帮助」。从拼图编辑或预览返回首页后，核对大标题和系统返回行为。

外观检查应覆盖浅色、深色和最大无障碍字号。核对滚动截图的「查看控制中心用法」和「保留状态栏」，拼图的图片描述、编辑和保存导出，以及调休闹钟的表单、状态提示和年度安排。用 VoiceOver 核对图片身份、排序动作和表单控件的朗读及可操作性。若系统服务在模拟器不可用，保留该步骤的实际结果。

启动模拟器、安装、UI 自动化与截图需要本任务单独授权。使用新建的测试模拟器和自有合成素材，不导入用户作品。模拟器包也需要保留 App Group entitlement；`CODE_SIGNING_ALLOWED=NO` 的构建只适合编译检查，不能作为共享容器可用的运行候选包。下面的临时签名不使用开发者账号，也不生成可分发的真机包：

```sh
xcodebuild -project ScrollStitch.xcodeproj -scheme ScrollStitchStore \
  -configuration Store -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/StoreSimulator \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
  DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= build
```

记录所测包的源码摘要、版本、系统和截图尺寸。UI 检查应走实际照片选择器、编辑、生成和保存路径，核对输出文件内容；不能只断言页面出现。照片选择器的可访问性结构随系统版本变化，定位失败应先检查实际元素，不能改成无条件通过。截图须等待导航动画结束，并保留原始像素。商店截图说明与当前交付状态见 [app-store/screenshots.md](app-store/screenshots.md)。
