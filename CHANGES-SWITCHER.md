# LC-iOSNative 切换器 / 打开动画重构说明

独立副本，版本 **1.2.1**，不覆盖正式 v1.2 / main。

## 目标

按原生 iOS App Switcher 手感重构：

- 点卡：从卡片原位置原地展开到全屏（内容连续、圆角同程）
- 从图标打开：保留原「弹出扩大」路径，参数贴近原生
- 上滑关卡：跟手、阈值、回弹、飞出
- Home Indicator：切换器内隐藏

## 修改文件

| 文件 | 变更 |
|------|------|
| `Sources/LCNPGuest.m` | 切换器根 VC、点卡展开、过渡动画双路径、上滑手势 |
| `Sources/LCNPCommon.m` | 打开动画弹簧参数 |
| `.github/workflows/build.yml` | 支持任意分支 + 手动触发 |
| `VERSION` | `1.2.1` |

## 核心逻辑变化

### 1. 点切换器卡片（`activateSwitcherStateAtIndex:`）
- 旧：立刻 `dismissAppSwitcherImmediately`，无展开动画
- 新：取卡片预览区屏幕 frame → 其他卡淡出 → `animateTransitionClone` 原地展开 → 结束后再激活客体

### 2. 过渡动画双路径（`animateTransitionCloneForState`）
- **切换器大卡**（fromFrame 宽 > 屏宽 40%）：快照贴满可见，无图标淡出，圆角弹簧收平，frame 弹簧到全屏
- **桌面图标打开**（小 fromFrame）：图标淡出 + 快照揭示（原 C 效果，参数已调）

### 3. 上滑手势（`handleSwitcherCardPan:`）
- 上滑 1:1 跟手，随距离轻微缩小
- 过约 120pt 后才淡出
- 关闭阈值：位移 / 投影 / 速度
- 未关闭：弹簧回弹

### 4. Home Indicator
- `LCNPSwitcherRootViewController` + `prefersHomeIndicatorAutoHidden`

### 5. 打开参数（`LCNPOpenEffectParamsCurrent`）
- duration 0.42、damping 0.88、velocity 0.28

## 编译

```bash
bash scripts/build.sh
# 或 GitHub Actions → Build dylib → Run workflow
```

产物：`dist/LC-iOSNative_v1.2.1.dylib`

## 测试清单

1. 多开应用 → 切换器 → 点卡，应从卡位置平滑放大到全屏，无跳、无白屏
2. 桌面点图标打开，仍有弹出扩大
3. 上滑不够 → 回弹；够距/够快 → 飞出关闭
4. 切换器中 Home Indicator 隐藏
5. 软件源 / 桌面 / 悬浮球原功能抽测
