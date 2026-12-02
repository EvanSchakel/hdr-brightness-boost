# HDR Brightness Boost

A macOS menu bar utility that boosts brightness on HDR-capable displays. Set it to **100%** to turn the boost off, **150%** for the default, or up to **200%**. Higher settings can wash out colors.

## Why I made it

My [Samsung 49-inch CRG9](https://www.samsung.com/us/monitors/gaming/49-inch-crg9-dual-qhd-curved-qled-gaming-monitor-sku-lc49rg90ssnxza/) gets really dim when I turn on HDR on my Mac. The fixes I found came bundled with paid display tools like BetterDisplay, where brightness boosting is one feature among many. I only had this one problem, so I made a small, free utility to fix it.

## Build and run

Requires macOS 13 or later, Swift 5.9 or later, and an HDR-capable display with HDR enabled.

```sh
./package_app.sh
open dist/HDRBrightnessBoost.app
```
