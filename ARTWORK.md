# 蝶梦（Reverie） 艺术资源

主标是一只杏橙上翼、淡紫下翼的剪纸蝶。设置首页和检查 App 的保护状态卡把这只蝶放进同一泓水里。开启保护时，应用眼前的景物隔着一层浮动的泡膜；关闭保护时，水渐清，蝶转为游鱼，鱼影与湖床上的旧指南针随之显现。鱼的意象取自濠梁观鱼，将《齐物论》的梦蝶与《秋水》关于观看的设问接在一起，是本设计的改编。[《庄子》〈齐物论〉](https://ctext.org/zhuangzi/adjustment-of-controversies/zh)、[大都会博物馆藏周东卿《鱼乐图》](https://www.metmuseum.org/art/collection/search/40393)

## 静态资源

| 资源 | 形状与用处 | 尺寸或调用点 |
| --- | --- | --- |
| 主屏幕图标（`SGDrawAppIcon`） | 靛紫底、带奶油色翅斑的展翼蝶。满版不透明，由系统裁角 | Playground 的 iPhone 120、180 px，iPad 152、167 px |
| 设置入口与检查首页标题（`SGArtworkMark`） | 同一蝶标置于圆角贴纸，四角透明 | PreferenceLoader 的入口图标为 29、58、87 px。检查 App 首页导航标题旁的蝶标为 25 × 25 pt，连接入口是文字按钮 |
| 读数模块（`SGDrawModuleIcon`） | 25 枚纸色图标。运动用带速度线的跑者，活动状态用步行者，步数用一对鞋印 | 默认读数、应用和其他程序内的模块入口，29 × 29 pt |
| 相机待机图（`SGArtworkSensorCard`） | 蝶、月牙与两层剪纸山丘 | 相机已获授权、等待开始时，检查首页用 60 × 36 pt，预览详情用 160 × 96 pt |
| 展翼蝶（`SGArtworkDreaming`） | 全局保护开启，或该项用替代值作答，包括中性区域和 VPN「报告关闭」 | 设置 26 pt，Playground 24 pt |
| 游鱼（`SGArtworkResting`） | 全局保护关闭。圆腹小鱼的朝向与「出梦」横幅一致 | 同上 |
| 晨光（`SGArtworkAwake`） | 该项沿用原始读数，全局开启时也可选用 | 同上 |
| 合眼（`SGArtworkHiddenReading`） | 该项选择隐藏、不可用或空记录。应用列表的「隐藏选定应用」与「隐藏所有应用」都用合眼 | 同上 |
| 蝶离去的轨迹（`SGArtworkEmpty`） | 「其他程序」成功读到空列表，或检查项目搜索无匹配时，搭配文字说明 | 设置用 64 × 40 pt，检查 App 用 112 × 70 pt |
| 纱幕后蝶影（`SGArtworkPermission`） | 相机空闲且尚未获系统授权；相机运行时让位给真实预览 | 检查首页用 48 × 48 pt，预览详情用 160 × 96 pt |

透明图形自带深浅色块，放在浅色和深色列表上都能保留轮廓。主标用墨紫 `#332448`、杏橙 `#FFC186`、珊瑚 `#F18C79`、淡紫 `#DBC9FA`、奶油 `#FFF1C9`。小图以轮廓区分状态，原生文字、开关和选中标记承担精确语义。

## 横幅与圆角方卡

- **入梦（保护开启）。** 杏橙与淡紫的蝶翼缓慢扇动。远近雾光以不同速度移动，虹彩泡膜掠过时只有膜下的一段翅膀折射。淡光晕分批浮起、化开，各自有起点、高度和寿命。光晕的色边取意于真实泡膜中的折射。[Domnitch 与 Gelfand 的泡膜作品](https://portablepalace.com/10000feathers.html)
- **出梦（保护关闭）。** 圆腹杏桃鱼轻摆双瓣尾和胸鳍，鱼影随身移动。光晕在原轨迹上凝成气泡，抵达水面时压扁，留下一道细环。水草旁的黄铜指南针半埋泥沙，铜绿与微摆回正的双色磁针交代它的年岁。
- **切换。** 同组贝塞尔控制点把左翼收成鱼尾、右翼拢成鱼身与鳍，蝶头移向翅斑成为眼睛。泡膜同时舒展成水纹。完整切换约 1.85 秒，中途反向从当前形状接续，环境运动沿用同一时钟。
- **构图。** 横幅按 360 × 132 绘制；方卡使用独立的 180 × 180 取景，重新安排水草、光晕和指南针，主体保持原有比例。两种构图在圆角外均透明。小徽记保留静态剪影，避免在 24 pt 内塞入整幅水景。

设置首页横幅与检查 App 的方卡都启用珠母贝和字节洋流。入梦时，左下的珠母贝随蝶翼泛起珠光，漂过的字符偶尔错行。出梦时，贝缘化成黄铜表圈，珠光定向成磁针，字符也逐渐对齐。方卡保留上方一股字符流，横幅右下还有一股较淡的支流。

两处场景都只表达保护总开关。字符是虚构的，磁针由动画时钟驱动。按单项规则开合贝壳和起伏的麦克风波形留在设计预览中。首页不读取位置、航向、麦克风或剪贴板来绘图。

## 两端接入与维护

**Preference bundle** 在根页表格顶部展示横幅，左右各留至少 16 pt，宽屏最大 540 pt。进入页面、返回前台时读取当前配置；原生开关成功提交配置后播放变形。读取选项、搜索与权限交互沿用既有入口。

首页的「默认读数」「应用」「其他程序」使用对齐的文字入口。「应用列表」的勾选标记表示所选模式。当前预设选用「隐藏选定应用」时，这一行显示名单中的应用数，包括从上级继承的名单。成功读到空名单时显示零，未取得名单时省略数量。「其他程序」的空列表插画随说明显示，辅助功能朗读说明，「添加程序」可单独操作。

**Playground** 在「连接 → 保护总开关」行显示进程读到的设置。首次取得可信的开关值时，显示徽记和 82 × 82 pt 方卡。之后成功读到不同值时，方卡随之切换。尚未取得可信值时只显示「未报告」。若刷新失败且进程保留了之前的设置，方卡沿用最后可信的状态，文字注明「上次读到」。

静态资源的矢量源位于 `Shared/Artwork/SGArtworkDrawing.c`。两端调用 `SGArtworkImage(artwork, size)` 按 UIKit 点尺寸与屏幕倍率绘制。只有桌面和设置入口随包提供 PNG，两套命名由各自 plist 的图标配置或 PreferenceLoader 条目解析。

**读数模块图标** 与蝶标共用 `SGArtworkPalette.h`。在 `SGModuleDeviceGlyphs.c` 和 `SGModuleServiceGlyphs.c` 中按模块标识登记图形和底色。`SGScopeController` 确定实际入口后，按标识缓存原色图像，经 `iconImage` 交给原生设置行。入口图标只标识模块，当前规则、继承来源和可用性沿用文字摘要与禁用样式。没有登记图形的模块仍可显示文字入口。

「自动读取剪贴板」只在当前设备和作用范围允许配置时出现。`clipboard` 与 `clipboardAutomatic` 共用杏色纸夹图标。四行剪贴板能力说明保留纯文字。

动态资源的共用 UIKit 入口为 `Shared/SGDreamSceneView.h`。给视图设置横幅或正方形尺寸，首次调用 `setProtectionEnabled:animated:` 时传入实际状态并关闭过渡，后续可开启过渡。视图响应“减少动态效果”，直接展示清楚的当前帧；退出窗口或应用失活时停止时钟。静态取帧和其他画布可在左上原点的 Core Graphics 上下文中调用 `SGDrawDreamScene(ctx, rect, square, progress, time)`，其中 `0` 为蝶，`1` 为鱼，时间单位为秒。

`SGDreamSceneView.sceneOptions` 在创建视图时设为 `SGDreamScenePearlShell | SGDreamSceneByteCurrent`。要截取相同构图的静帧，给 `SGDrawDreamSceneWithOptions` 传入这两个选项。`SGDrawDreamScene` 保留初版构图。`SGDrawDreamScenePreview` 供局部规则预览使用，传入全零权重仍会绘制原始波形。

`SGDreamScene.c` 合成各层并裁出圆角。`SGSceneWater.c` 管水景与折射膜，`SGSceneAnimal.c` 管蝶鱼轮廓、摆动与影子，`SGSceneLake.c` 管珠母贝、指南针和光晕／气泡，`SGByteCurrent.c` 绘制字符流。Preference bundle 和 Playground 的 Theos 目标、Playground 的 Xcode 目标均引用同一套场景源码。没有随动画打包的位图帧。

### 新增检查项目

Playground 首页采用「空间分区」设计。把能在首页理解的读数放进紧凑的图形卡片，尺寸根据图形和操作所需空间决定。能从图形辨认用途时，可见名称和精确字段放在详情。辅助功能仍提供名称、状态和读数。「全部检查」保留每个实际 API 的检查入口与原生／保护对照。

新增图形时记录实际输入、响应的形状或明暗、无有效数据时的状态，以及复用的共享资源。原生与保护模式共用同一映射。需要系统权限时，由用户主动点选对应项目。没有数据时显示等待、空读数或不可用，按真实状态选择即可。

设置页保留原生开关和选项，横幅跟随已保存的总开关。检查页的蝶鱼方卡跟随进程上报的总开关。单项读数、权限和能力诊断仍单独显示。

### 重导出系统入口图标

修改主标后，在仓库根目录运行：

```sh
icon_export_dir=$(mktemp -d)
xcrun --sdk macosx clang Shared/Artwork/ExportIcons.c Shared/Artwork/SGArtworkDrawing.c \
    -framework CoreGraphics -framework CoreFoundation -framework ImageIO \
    -o "$icon_export_dir/export-icons" &&
    "$icon_export_dir/export-icons"
rm -r "$icon_export_dir"
```
