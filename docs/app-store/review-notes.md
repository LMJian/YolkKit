# App Review 说明

中英说明已填入 App Store Connect 审核草稿，私有审核电话使用开发者账户登记联系方式。当前支持与隐私页面已部署并回读核对。付费会员已启用，正式构建已上传并处理完成，Apple 审核已批准，2026-11-22 用户授权完成手动发布。中国大陆实际供应受缺少 ICP 备案号限制，当前有效供应地区为 0。

## 中文说明

皮蛋是一款免费的 iPhone 工具，提供滚动截图、多图拼接和中国调休闹钟。无需注册或登录，没有广告、内购、订阅、付费解锁或远程执行代码。首发地区为中国大陆，最低系统版本 iOS 27。

三个标签分别为“滚动截图”“多图拼接”“调休闹钟”。各功能页面右上角“帮助”提供 App 信息和隐私入口，多图拼接的使用方法直接位于选择图片下方。正式构建包含全部功能及 WidgetKit 控制扩展，不包含内部诊断/素材注入入口。

### 滚动截图

1. 在“滚动截图”页查看使用方法，按提示授予仅添加照片权限。
2. 将“皮蛋”和“皮蛋 · 接下一页”添加到控制中心。
3. 打开可供测试的自有网页或其他有权截取的内容，停在起点，从控制中心点“皮蛋”。
4. 在 Apple 系统面板确认共享整个屏幕，等待系统提示和控制面板收起后，保持同一方向轴缓慢滚动。
5. 需要换页时用“接下一页”暂停，切换页面后继续。到达终点后，点击或展开灵动岛中的皮蛋实时活动，点击“完成”。
6. App 在本机自动拼接并保存到系统「照片」，成品在「照片」中查看。确认全部图片已保存后，App 清理本地图片和采集素材。权限被拒绝时可在滚动截图首页重试，写入结果待确认时 App 保留素材并提示检查系统「照片」。

使用 ScreenCaptureKit 的系统授权流程，录制期间系统显示录屏指示。仅处理画面，不采集或保存音频，不规避受保护内容或系统限制。录屏素材不上传服务器。后台模式用于正在进行的屏幕采集、完成本地处理和系统允许的任务调度。

### 多图拼接

在“多图拼接”选择 2–20 张图片，进入编辑页，调整顺序、裁剪、间距或背景后生成。预览结果，点击保存或系统分享。使用系统照片选择器，仅获取主动选中的图片；向相册写入时才使用添加照片权限。

### 调休闹钟

在“调休闹钟”点左上角“+”创建规则并授予 AlarmKit 授权。支持不重复、法定工作日、每天、自选星期，并支持为重复规则设置单日例外。在“年度安排”查看随包年度信息，并可手动下载更新。

所有闹钟时间使用北京时间（Asia/Shanghai）。已下载数据及已成功排程的闹钟可离线使用。有连续年度安排时，皮蛋会按日期尽量提前排程。达到系统容量上限时保留已确认的闹钟，打开皮蛋或停止响铃时会尝试补排。后台刷新不保证执行。首页显示系统回读确认的实际次数和最后日期。缺少某年度安排时，界面显示缺失，不猜测该年法定工作日。

审核现场响铃可创建“每天”的短时规则；法定休息日跳过和周末补班规则可在年度数据中查看。不要通过更改整个设备日期制造假验证。测试结束后删除测试闹钟。请勿将 App 隐藏或设置单独 Face ID／密码锁，系统可能限制此类 App 的闹钟。

年度更新可手动触发，也可在开启自动检查且满足间隔条件时触发。年度文件为公开 HTTPS JSON，数据来源记录在每个年度文件中；客户端校验版本及 SHA-256，失败继续使用已有有效数据。下载只更新日历数据，不下载执行代码或改变 App 功能。GitHub Pages 可能记录必要的请求日志，隐私政策有说明。

## English review notes

皮蛋 is a free iPhone utility for scrolling screenshots, image collages, and workday alarms based on China's published holiday calendar. It requires iOS 27 or later. No account, ads, in-app purchases, subscriptions, or paid feature unlocks are used. The launch territory is China mainland.

The three tabs are Scrolling Capture (滚动截图), Collage (多图拼接), and Workday Alarms (调休闹钟). The submission includes all three features and a WidgetKit control extension; internal operator tools are disabled.

For scrolling capture, follow the in-app guide to add the 皮蛋 and next-page controls to Control Center. Open content you are permitted to capture, tap the capture control, and accept Apple's system screen-sharing prompt. Wait for the system overlays to dismiss before scrolling on one axis. Use the next-page control to pause/resume across pages. Tap or expand the app's Live Activity in the Dynamic Island, then tap Finish. Images are reconstructed locally and added to Photos with permission. The app never records audio or uploads captured content. It does not bypass protected content or system recording restrictions.

For collages, select 2–20 images through the system photo picker, edit their order/crop/spacing/background, generate a result, then save or share it. Only selected images are read; saving uses add-only Photos permission.

For alarms, create a rule on the alarm tab and allow AlarmKit. To observe an immediate alert, use a one-time alarm a few minutes in the future and check that the rule is off after stopping it. The holiday data screen shows bundled years and provides a manual update action. All alarm times use Asia/Shanghai, even while traveling. The app schedules up to the next 64 occurrences within a 90-day horizon, displays the system-confirmed coverage, and attempts replenishment when reopened, after stopping an alarm, and during permitted background refresh. It does not promise indefinite offline replenishment. Missing calendar years are shown instead of inferred. Hiding or locking the app may prevent system alarms.

Holiday updates can be requested manually or checked automatically when enabled and the check interval has elapsed. They contain JSON data only, with version and hash verification. They do not deliver executable code. Existing valid data remains usable if a request fails. GitHub Pages may retain network request information for security, as disclosed in the privacy policy.
