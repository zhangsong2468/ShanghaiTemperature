# Nature 鸟类照片附属窗口

- 展开主窗口设置区域后，Nature 行右边缘新增仅显示 ⚙ 的按钮，沿用原设置按钮样式。
- 70 × 70 pt 独立 NSPanel，离主窗口右边缘 2 pt，跟随按钮中心。主窗口不变宽。
- 首次展开按物种随机洗牌，随机播放该物种内所有尚未播放的照片，每张 60 秒。全局按彩照 SHA-256 去重（物种内及跨物种）；每组播放完才换物种，所有唯一照片播完才重新洗牌。收起及 App 重启后从当前轮次剩余照片继续；彩灰切换不计为新照片。点击照片切换彩色／灰度；收起时取消播放任务。关闭、隐藏、最小化主窗口或收起主设置区时同时收起附属窗口。
- 鼠标移入照片时显示无边框、无阴影的 42pt 圆形放大镜，沿箭头方向（默认左上方）紧贴鼠标。以当前照片显示坐标的 13pt 直径区域为采样范围，放大约 3.23 倍；边缘不足区域使用 Nature 原底色。移动时仅更新浮窗位置，停留 0.5 秒后更新采样；首次进入使用当前图片；鼠标静止时锁定放大镜内图片，轮播或彩灰切换不主动刷新，实际移动时采集当时的新图并在停留 0.5 秒后显示；移出照片或关闭窗口立即隐藏。不改变原有点击和悬浮提示。
- Nature 主栏原有 36 × 36 pt 鸟、鱼、植物图片及通用图标也使用同一放大镜；仅图片区域响应，文字及展开按钮保持原功能。13pt 采样、42pt 圆形浮窗、0.5 秒定位消抖均与附属窗口相同；主栏灰图保持原始透明度，同样仅在鼠标进入或实际移动后更新放大镜图片。
- 当前 Nature 目录已包含 18 个物种级记录及一个独立雁群观察组，全部有完整描述。照片按白鹡鸰物种级整理，不把不同亚种强行归为黑背亚种。通过配置 alternateNames 数组提供多个已核对的俗称；未收录的显示“未收录”。
- 没有导入照片时，可以直接用原图鉴 最多 18 种彩照预览（前提是本地资源存在）；使用整图即时灰度预览。导入任意一组专用照片后，只显示专用照片，不混用旧图。

## 导入

将每种鸟的 任意数量原图放在一个目录中，例如：

    ~/Desktop/NaturePhotos/
        001_矶鹬/
            01.jpg
            02.jpg
        002_白鹡鸰/
            01.png
        003_夜鹭/
            01.jpg
        ...

从工程根目录执行：

    python3 -m pip install pillow
    python3 scripts/prepare-nature-photo-gallery.py ~/Desktop/NaturePhotos

单物种图片数量不设固定上限，大雁群使用独立观察组 ID 而非虚构物种。目录支持三位编号前缀；编号应与 species.json 的 number 一致。初次使用少量物种测试时可加 `--allow-partial`。可选 `--max-side 512` 仅限制工程中的展示副本尺寸，保留原始图片全部画面和比例，原图不变。此脚本会整体替换生成目录 App/Resources/Nature/PhotoGallery/Images，原图和现有 Nature 数据及 ART 不受影响。每张图片输出一对 PNG（彩色和灰色），默认保留显示方向及尺寸、透明通道，不裁剪、不去背景、不识别主体。灰度透明度由界面统一控制为 85%。

如照片将随应用发布，请确认拥有对应使用和分发权限。原 Nature 已有彩照的授权仍由原 ART.json 维护；专用照片的来源及授权由导入者管理。

## 检查

    python3 scripts/test-nature-photo-gallery.py
    python3 scripts/validate_project.py
    xcodebuild -project ShanghaiTemperature.xcodeproj -scheme ShanghaiTemperature -configuration Debug CODE_SIGNING_ALLOWED=NO build

Nature 目录已作为 Xcode folder reference 打包，无需单独添加图片到项目。专用照片目录应随代码提交，才能在 GitHub Actions 打包时使用。
