# LiquidGlassEngine（液态玻璃通用引擎）

作者：Ning  
包名：`com.ning.liquidglass.engine`  
支持：iOS 15–17 越狱环境（Rootless `arm64` / RootHide `arm64e`）

## 核心架构与低发热重构要点

本引擎将实时液态玻璃渲染彻底脱离具体插件业务，独立为全系统共享的公共渲染底座：

1. **零截屏 `backboardd` 单 Pass Metal 管线（`LiquidGlassEngineBackboard.dylib`）**
   - **规则形状（圆角矩形 / 胶囊 / 圆形）**：纯 GPU 解析 SDF，**0 蒙版、0 共享内存拷贝、0 额外采样循环**，可跨进程服务全系统（含第三方沙盒 App）任意多个控件。
   - **异形 / 大时间文字（`CustomSDF`）**：
     - 用紧凑包围盒 `0.5x` 预计算 `R8Unorm` 欧氏 SDF 纹理（单槽上限 256 KB，8 槽总池仅 **2 MB**，较旧版 32 MB / 单帧 3.6 MB 全屏 3x 蒙版缩小近百倍）；
     - Metal 着色器入口 **1 次采样直接早退跳过所有空白像素**，有效像素仅用 **4 次中心差分** 算 360° 光滑法线（总 **5-tap** 替代旧版 **108-tap** 射线探测，GPU 采样数降 **21 倍**）；
     - 边缘色散改为轻量 **3-tap RGB 分离**（节能档位可直接关闭为 1-tap）；
     - **亮边高光与厚度暗边直接融合进同一趟 GPU 着色器**，彻底砍掉前端 CPU 算 3 张大位图与等帧卡顿。
   - **共存与防崩溃保护**：容忍 `edgeInfoSlot` 被其他插件先 hook；内置 60 秒 3 次重启自动进入安全模式（fail-closed）及链式转发。

2. **轻量前端公共 SDK（`usr/lib/libLiquidGlassEngine.dylib` + `usr/include/LiquidGlassEngine/`）**
   - 零常驻 `CADisplayLink`、零视图树轮询，静止时 CPU 占用 **0%**。
   - 暴露标准 Objective-C 类 `LGEGlassView` / `LGEGlassConfiguration` 与 C 入口 `LGECreateGlassView` / `LGESetGlassViewCustomPath` / `LGEGetBackendStatusCode`。
   - 后端未就绪或处于安全模式时自动 fail-closed 降级为系统柔和磨砂。

## 插件接入示例

### 1. 规则圆角 / 胶囊（Dock、底栏、控制中心、通知卡片，零 IPC）
```objc
#import <LiquidGlassEngine/LiquidGlassEngine.h>

LGEGlassConfiguration *cfg = [LGEGlassConfiguration capsuleConfiguration];
LGEGlassView *glass = [[LGEGlassView alloc] initWithFrame:card.bounds configuration:cfg];
glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
[card insertSubview:glass atIndex:0];
```

### 2. 自定义异形 / 大时间文字（紧致包围盒 + 0.5x SDF）
```objc
LGEGlassConfiguration *cfg = [LGEGlassConfiguration customPathConfiguration];
LGEGlassView *glass = [[LGEGlassView alloc] initWithFrame:tightDigitRect configuration:cfg];
[glass setCustomShapePath:glyphCGPath]; // 内部自动 FNV-1a 去重，静止零拷贝
```

### 3. 零硬依赖动态调用（`dlopen` / `dlsym`）
```objc
void *h = dlopen("libLiquidGlassEngine.dylib", RTLD_LAZY);
UIView *(*createFn)(CGRect, NSInteger, CGFloat) = dlsym(h, "LGECreateGlassView");
if (createFn) {
    UIView *v = createFn(bounds, 1 /* Capsule */, 0.0);
    [container insertSubview:v atIndex:0];
}
```
