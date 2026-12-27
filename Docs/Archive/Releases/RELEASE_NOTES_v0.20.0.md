### Window labels, sized to fit

Window label settings now live under General with three preview cards: Fit to title, Fixed width, and Icon only. Fit to title adds a maximum width slider, while dragging Fixed width all the way down transitions smoothly into icons with initial badges — balancing readability and taskbar space.

## New and improved

- Multi-display setups can now choose which displays show the taskbar, with the display menu reorganized into Displays and Multi-display mode.
- Added menu bar icon customization (Brand, Wordmark, Text, or a custom PNG/SVG icon) and refreshed the default brand icon.
- App icons on the drawer icon can now be dragged directly to reorder, and apps dropped onto the drawer icon now land at the end of the drawer.
- Refined the menu bar quick toggles and Settings layout, adding Active Bar to the quick toggles and moving Diagnostics & Event Log under Advanced.
- Reduced CPU usage when window titles update rapidly and in multi-display setups by skipping unnecessary taskbar redraws.

## Fixes

- On macOS 26 in Dark appearance, hover name tooltips could become hard to read over light backgrounds.

## Installing

**Already on 0.9.0 or later?** Do nothing — the update will find you, or use *Check for Updates…* in the Tungsten Edge menu in the menu bar. Your Accessibility permission carries over.

**New install:** grab the `.dmg` from the [official website](https://tungstenedge.app) and drag it into Applications, or:

```bash
brew install --cask tungsten-edge
```

Requires macOS 12 or newer. Universal — Apple silicon and Intel.

---

### 窗口标签，长短随心

窗口标签设置移至「通用」页，提供「按标题长度」「统一宽度」「仅图标」三种样式卡片。「按标题长度」现可调整最大宽度，「统一宽度」向左拖动到底可平滑过渡为带首字角标的图标形态，兼顾窗口辨识度与 Dock 栏空间。

## 新增与改进

- 多屏下支持按屏勾选显示 Dock 栏，显示位置菜单整合为「显示屏幕」与「多屏模式」。
- 新增菜单栏图标自定义选项，支持品牌、字标、文字及导入 PNG / SVG 图标，并更新默认品牌图标。
- 抽屉图标预览区支持直接拖动应用调整顺序，拖放到抽屉图标的应用改为排至末尾。
- 优化状态栏菜单快捷按钮与设置窗口布局，焦点横条加入快捷按钮，诊断与运行记录并入「高级」页。
- 优化窗口标题频繁变化及多屏场景下的刷新机制，降低 CPU 占用。

## 修复

- macOS 26 深色模式下，悬停名称气泡在浅色背景上文字难以辨认的问题。

## 安装

**已经装了 0.9.0 或更新的版本？** 什么都不用做——更新会自己找上门，也可以在菜单栏的钨极菜单里点「检查更新…」。辅助功能授权不用重新给。

**新装：** 到[官网](https://tungstenedge.app)下 `.dmg` 拖进「应用程序」，或者：

```bash
brew install --cask tungsten-edge
```

需要 macOS 12 或更新版本。通用架构——Apple 芯片与 Intel 都可以。
