# 同 agent 嘅接口

這個 repo 開了一個 UI 批註工具。人在瀏覽器指住 element 寫一句，寫入 `.ui/pins.jsonl`；
agent 讀同一份資料，改完之後回寫狀態。

## 人點用

```
npm run dev          # → http://localhost:5273
```

開頁面之後，右下角有個「○ 指」按鈕（或者按 `⌥⇧I`）：

1. hover 會出藍框，標住 `元件 · 檔案:行`
2. 點落去 → 右邊開面板，見到原始碼上下文 + 祖先鏈
3. 打一句「呢個按鈕太細」，Enter 送出

## agent 點讀

三個途徑，同一份真相：

| 途徑 | 用途 |
|---|---|
| `cat .ui/TASK.md` | 人讀版，有 grouping 同尺寸資料 |
| `node scripts/pins.mjs` | 終端機睇，最省 token |
| `GET /api/pins` | 機器版 JSON（要 dev server 起住） |

兩種 pin：`kind: "element"`（指住一件嘢）同 `kind: "region"`（框住一個範圍）。

每條 pin 的關鍵欄位：

```json
{
  "id": "p001",
  "status": "open",
  "text": "呢粒「待付款」黃色太淡",
  "file": "src/components/OrdersPanel.jsx",
  "line": 44, "col": 17,
  "comp": "OrdersPanel",
  "occ": 1, "total": 4,
  "rowText": "WG1071 · Hoi Cheung Ltd · $12,900 · 待付款 · 今日 08:47",
  "selector": "tbody > tr > td > span.badge.badge-wait",
  "box": { "x": 948, "y": 359, "w": 51, "h": 22 }
}
```

`file:line:col` 由 build 時注入的 `data-src` 得來，直接可信，唔需要再 grep 定位。
`comp` 是該 element 所在檔案的元件名；`selector` 用來喺同一位置有多個 instance 時分辨。

## 同一行渲染多個（列表 map 出嚟嘅嘢）

`file:line` 有時同時對應畫面幾個 element，例如 `orders.map()` 入面嗰個 `<span className="badge">`
—— 四個狀態標籤全部指去同一行 44，呢個係事實，唔係 bug。

所以 pin 會多帶 `total`（同一行渲染咗幾個）、`occ`（你指嘅係第幾個，0 起算）、
`rowText`（該 element 所在「一行」嘅實際資料）。見到 `total > 1`：

- 唔好淨係改嗰行 CSS 就當完成，先分清係「全部一齊改」定「只改呢一個」
- 只改一個 = 要喺 map 入面加條件（例如 `order.status === 'wait'` 才用深色），
  改完順手喺 `note` 寫清楚你點知係邊個

## 框選範圍（`kind: "region"`）

人拖一個矩形出嚟，冇指任何一件嘢，所以位置要靠四樣拼返：

- **`anchor`** — 範圍底嗰個容器（最深一層完全包含個框嘅元素）。改 `gap` / `grid` / `padding`
  通常就喺呢個檔案、呢一行。
- **`inside`** — 框入面最淺一層嘅元素，每種帶 `n`（渲染咗幾個）。呢啲就係「你框住嘅嘢」。
- **`rel`** — 框喺 anchor 入面嘅相對位置（0–1）。用佢分「左邊嗰條空隙」定「成行都太擠」。
- **`styles`** — anchor 嘅 computed style。多數情況答案已經喺入面（`gap:12px`、
  `grid-template-columns:...`），唔需要靠估。

```json
{
  "kind": "region",
  "text": "呢兩張卡之間空隙太大",
  "anchor": { "file": "src/components/Stats.jsx", "line": 19, "comp": "Stats", "occ": 0 },
  "inside": [{ "file": "src/components/Stats.jsx", "line": 9, "comp": "StatCard", "n": 2 }],
  "rel": { "x": 0.05, "y": 0.13, "w": 0.51, "h": 0.76 },
  "area": { "x": 300, "y": 92, "w": 600, "h": 84 },
  "styles": "display:grid; gap:12px; ...",
  "shot": ".ui/shots/p002.png"
}
```

`shot` 係近似截圖（容器級，框已經畫喺圖上，粉紅圈對應 `inside` 次序）。只作視覺參考，
**唔可以量 pixel**。冇 `shot` 就照用 `styles` 同 `rel`，唔影響判斷。

如果 `inside` 係空：代表框住嘅係空白，十居其九係講間距／對齊，唔好亂加元素落去。

改之前先講一句你打算改邊個檔案邊個屬性；改完喺 `note` 寫返你改咗乜，同埋你點知係嗰個位。

## agent 改完之後

```
node scripts/pins.mjs done p001 "Button.jsx 加大 padding，改圓角"
```

或者 `PATCH /api/pins/p001  {"status":"done","note":"..."}`。

狀態只准用 `open` / `done` / `wontfix`。唔好刪 pin，刪咗就冇咗 review 紀錄。

## 已知限制（MVP）

- 只在 `npm run dev` 生效，build 出產品唔會有 `data-src`
- 改完 code 之後行號會漂：pin 記的是舊行號，靠 `selector` + 就近比對，唔會自動重定位
- 只 stamp host element（`div`、`button`…），component 本身唔會帶屬性
- 框選嘅 anchor 係「最深一層完全包住個框嘅元素」；如果個框跨過兩個 section，anchor 會升到共同父層，
  可能係 `div.app`，呢個時候要靠 `inside` 判斷你真正指住乜
- 截圖係 `html-to-image` 近似圖：字體、陰影、`backdrop-filter` 可能同真實畫面有出入，
  只可以睇趨勢，唔可以量 pixel。要準就等 CEF 版（CDP `Page.captureScreenshot`）
