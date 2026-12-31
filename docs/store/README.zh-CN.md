# 商店图片

App Store 截图在这里排版生成，不手工修图。每张图三层：取自截图的辉光、一句标题、放在玻璃板里的截图本身。辉光按每张截图取色，所以玻璃板外的光和屏幕里的颜色接得上。

| 文件 | 作用 |
| --- | --- |
| `store.js` | 每张图的标题、截图和尺寸。改文案只改这里。 |
| `frame.html` | 单张图的版面，`render.py` 以 `frame.html#{json}` 打开。 |
| `store.css` | 字体、玻璃板和光。 |
| `render.py` | 用 headless Chrome 生成 PNG（RGB，无透明通道）。 |

## 生成

1. 用要送审的那个构建，在设备或模拟器上拍摄每个画面：iPhone 18 Pro（402 × 874 pt）得到 1206 × 2622 px。状态栏时间保持设备显示的样子。
2. 把截图存为仓库内的 `run/anachronano-appstore/screenshots/<name>.png`，也可以放在别处并用 `--shots` 指定。
3. 运行 `python3 docs/store/render.py`，成品在 `run/anachronano-appstore/store-out/screenshots/`。只渲染其中几张时传入 id：`python3 docs/store/render.py replica-7G files`。

`run/` 被 git 忽略，截图和成品都留在本地。

## 文案

每张图只有一句话，没有别的字。这句话讲 Anachronano 怎么对待这台 nano，不复述画面，因为截图本身已经说清楚了。英文用句首大写，产品名不加冠词。

画面改了就要重拍；App Store Connect 要求截图和送审的构建一致。
