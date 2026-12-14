# 蝶梦 · Reverie

蝶梦是一个用于越狱 iOS 的隐私插件。你可以为不同应用选择原始读数、固定值或不提供读数。例如，给某个应用固定位置，让另一个应用只收到静音，同时让其他应用沿用默认设置。

蝶梦只处理已接入的读取方式。系统权限、硬件采集和应用已经保存的数据各自独立。**即使应用显示了空白画面，相机也可能仍在工作。**

[安装与设置](#安装与设置) · [构建](#构建) · [读数选项与限制](COMPATIBILITY.md) · [蝶梦检查](Playground/README.md) · [艺术资源](ARTWORK.md)

## 安装与设置

从 [GitHub Releases](https://github.com/Torrekie/Reverie/releases/latest) 下载与你的系统版本和越狱布局匹配的一个 deb。设备需要兼容 MobileSubstrate 的插件加载器、PreferenceLoader 和 AltList。

| 系统 | 布局 | 软件包文件名（`*` 代表版本号） |
| --- | --- | --- |
| iOS 12–13 | Rootful，旧版 arm64e ABI | `dev.torrekie.reverie.legacy_*_iphoneos-arm.deb` |
| iOS 14 起 | Rootful | `dev.torrekie.reverie_*_iphoneos-arm.deb` |
| iOS 15 起 | Rootless | `dev.torrekie.reverie_*_iphoneos-arm64.deb` |

1. 安装完整的 deb，打开 **设置 → 蝶梦**。保护总开关默认关闭。
2. 在 **默认读数** 中设置通用规则。编辑数值后收起键盘即可保存。
3. 在 **应用** 中为特定应用单独设置规则，或选择 **允许原始读数**。能识别所属应用的扩展也可沿用应用规则。
4. 对于能加载插件的独立程序，在 **其他程序** 中添加可执行文件的完整路径，选择 **保护**。
5. 开启总开关，退出并重新打开目标应用或程序。

可配置的项目包括电量、运动、位置、麦克风、相机、网络信息、剪贴板、外部链接和应用列表等。设置会将已确认不可用的选项置灰。系统版本、硬件和应用使用的接口都会影响实际结果。

## 检查读数

[蝶梦检查（Reverie Check）](Playground/README.md) 是独立的 UIKit 应用，安装插件时无需安装它。

先为检查应用停用插件，确认系统已授予所需权限，且选中的项目能收到有效数据。再为同一个应用恢复插件，选好规则，在相同权限和可比的输入下重复检查。选择「原始读数」时，插件仍会加载。

**连接** 页显示加载情况和读到的设置。要判断规则是否生效，请比较项目本身收到的值、回调或错误。原始检查没有数据时，暂时无法判断。

## 构建

需要 GNU Make、Theos、iOS SDK、MobileSubstrate 头文件和 AltList 开发文件。设置面板还需要 Preferences 私有框架的头文件和链接描述。配置好相应布局的依赖后，在仓库根目录选择一条命令。

```sh
# Rootful，iOS 14 起
gmake -j2 package

# Rootless，iOS 15 起
gmake -j2 package THEOS_PACKAGE_SCHEME=rootless

# 独立检查应用，arm64，iOS 12 起
gmake -C Playground package
```

插件输出到 `packages/`，检查应用输出到 `Playground/packages/`。旧 ABI 包需要单独的工具链，见 [iOS 12–13 构建说明](COMPATIBILITY.md#旧版-arm64e-构建)。检查应用也支持 [Xcode 开发签名](Playground/README.md#apple-development-build)。

打包脚本使用支持 `--root-owner-group` 的 `dpkg-deb`、`dpkg`、Python 3、`otool`、`nm` 和 `ldid`。打包时会自动核对安装路径、架构、部署目标和依赖。也可以单独检查已有归档，首个参数可选 `legacy`、`rootful` 或 `rootless`。

```sh
python3 Packaging/check-package.py rootful path/to/package.deb
```

## 源码目录

| 目录 | 内容 |
| --- | --- |
| [Tweak](Tweak/) 和 [Sensors](Sensors/) | 进程加载、规则生效与读数处理，传感器库构建入口 |
| [Shared](Shared/) | 配置、接口兼容性判断、剪贴板通信和共享绘图 |
| [Preferences](Preferences/) | 系统设置面板与中英文资源 |
| [Presenter](Presenter/) | 独立的剪贴板询问服务 |
| [Playground](Playground/) | 蝶梦检查、Xcode 工程和专项检查源码 |
| [Linker](Linker/) 和 [Packaging](Packaging/) | Substrate 链接描述、安装脚本模板和归档校验 |
