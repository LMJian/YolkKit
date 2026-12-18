# 代码结构

| 模块 | 主要入口 | 负责内容 |
| --- | --- | --- |
| App | `ScrollStitchApp`、`ScrollCaptureHome`、`CollageWorkspace`、`WorkdayAlarmViews` | 三个功能的导航和交互 |
| 控制与原生采集 | `Controls/`、`Shared/`、`ScrollCaptureCoordinator`、`ScrollNativeCapture` | App Intent、控制中心、Live Activity、ScreenCaptureKit 生命周期 |
| Core | `Sources/ScrollStitchCore/` | 文件事务、状态机、编辑、导出记录、年度规则和排程协调 |
| Imaging | `Sources/ScrollStitchImaging/` | 图片校验、布局、拼接、渲染 |
| 验证 | `Tests/`、`Tools/`、`scripts/` | 合成场景、真实生产 API 测试、可选外部素材回放、构建检查 |

## 滚动截图数据路径

`ScrollCaptureCoordinator` 持有会话，不依赖视图存活。`ScrollNativeCapture` 通过系统全屏共享选取屏幕，串行接收 ScreenCaptureKit 帧；只接收屏幕，不接收音频。`ScrollFrameArchive` 按采样间隔写入 JPEG、时间戳及显式换页边界，忽略本 App 前台画面，封存后才交给计算。

常规采样间隔为 250 毫秒。间隔内只保留最新的有效画面，后续正常采样会替换它，不做额外编码。暂停换页或正常结束时补写与上一帧不同的末帧，补写失败不能发布已截取的前半段。点「完成」时先封闭采样队列，再更新实时活动。每帧 JPEG 已转正，帧记录中的原始方向只用于识别画面变化。`CapturePipeline` 从已校验的帧记录读取尺寸和方向，按连续相同的画面规格分组，再交给 `FrameStitcher`。每组保留显式换页边界，所有组成功后才通过 `CaptureResultSet` 原子发布。预处理、重叠估计、水平表格匹配和位置去重共同决定输出，渲染分块受资源预算限制。

手动删除失败素材时，先取得采集和导出锁，重新核对会话、唯一任务和全部照片记录。状态变化、记录不可读或存在成功或待确认写入时拒绝删除。

恢复与重试先核对整个截图任务的照片写入账本，再判断是否有可复用的完整结果。写入未确认或成功页与当前结果无法对应时停止自动保存。已确认的页不会重复写入。只有确认占用已释放、采集已停止时，才将损坏的结果记录隔离，保留原始素材和账本。

纵向对齐在低分辨率预估后，对两个方向中分数接近的独立峰值进行原始高度像素校验。精细评分保留全局像素约束，减少重复卡片编号被局部裁剪共识忽略的情况。静止与往返位置复用同时检查整体及局部像素差异。从滚动种子回溯开头时跳过无法匹配的过渡帧，保留最后一个有效参考继续恢复。光标等极小的局部变化不计为额外的滚动。首尾有效画面有任一端无法对齐时返回可恢复失败。纵向渲染仅在首屏有干净纯色边缘、后续观察到等高且移动的系统滚动条时复用该边缘。派生结果配方版本变化后，新计算使用新结果身份，已确认成功的 Photos 账本仍按原结果保留。

App Group 下 `Library/ScrollStitch/scrolls/<session>` 为每次滚动截图保存独立 TaskStore。会话已标记保存、完整结果的每一页都在 Photos 写入账本中确认成功，且账本没有待确认写入时，TaskStore 持有采集与导出锁，归档结果描述并移除本地图片、采集素材和派生缓存。保留会话和写入账本，清理中断后可继续。打开 App 时按同样条件检查旧缓存。系统录制中断、保存失败或记录不足时保留素材。已写入完整封存记录的素材在中断后可以继续整理。

## 拼图数据路径

`PickerBatchLoader` → `ImageImporter` → `TaskStore` 导入事务 → `EditSnapshot` → `LayoutEngine` → `ImageRenderer` → `ResultManifest` → `PhotoExportController` / 系统分享。

`TaskStore` 使用文件锁、原子写入、版本检查和占用租约，防止旧任务覆盖新编辑或清理仍在使用的文件。渲染不复制原图 EXIF/GPS 字典。Photos 保存意图先落盘，再写入相册并记录完成；未确认完成的写入不会自动重试。

拼图工作区只打开当前 v2 编辑快照。拼图与滚动截图分别维护工作区，皮蛋不会搬移调试期目录或自动清理未知格式的作品。滚动截图的输入由原始帧快照和封存元数据共同确认。

## 闹钟数据路径

`WorkdayAlarmService` 负责 App 生命周期和 UI；`WorkdayHolidayStore` 在内置与缓存中逐年选最高有效版本。HTTPS 下载索引及不可变年度文件，完成校验后原子替换缓存；失败保留旧版本。

`WorkdayPlanner` 从当前北京时间起按日期生成候选，覆盖已验证的连续年度。缺少当前年度时，每天、自选星期及明确的单日选择沿用最多 90 天和 64 次的排程窗口。`WorkdayAlarmEngine` 撤销过期配置，分批持久化待提交事件的稳定 ID，然后按序调用 `WorkdayAlarmSystem`。原生实现遇到 AlarmKit 容量上限时停止本轮提交，保留已成功的排程，再回读系统确认实际次数和日期。停止响铃回调标记已消费的事件，打开 App、停止响铃或系统允许的后台刷新会再次核对和补排。

核对前先读取系统排程，仅清理已确认不存在的历史归属，再合并新计划并检查 1024 条上限。读取失败时保留未确认归属。后续取消和补排前仍先持久化归属，操作后再次回读，支持归属达到上限后的跨日恢复。

## 构建边界

Xcode 项目由 `scripts/generate_project.py` 生成。开发版和 Store 版均嵌入 `ScrollControls`，保留滚动截图、拼图、AlarmKit 与随包年度数据。Store 模式通过 `SCROLLSTITCH_STORE` 关闭内部操作工具，主 App 与扩展版本一致；不会依据启动参数或偏好开启内部入口。Swift Package 在 macOS 上验证 Core/Imaging，不代表 iPhone 系统授权、后台执行或实际响铃通过。
