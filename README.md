# abidjan-martin

GeoTIFF URL から **Martin 互換 COG** を生成し、ローカルの Martin で配信したタイルを MapLibre GL JS で表示する最小構成です。

## このリポジトリの目的

1. GeoTIFF URL から Martin 互換 COG を生成する Ruby CLI (`scripts/make_cog.rb`)
2. 生成した COG をローカル Martin で配信し、`docs/` の静的サイトで表示する

## 重要な知見（今回の実験結果）

- 単に `EPSG:3857` に再投影しただけの COG では、Martin `unstable-cog` で期待通り扱えないことがある
- `TILING_SCHEME=GoogleMapsCompatible` など、COG driver 側の設定が重要
- Martin リポジトリ README に近い GDAL 設定で生成すると通る可能性が高い

このため本リポジトリは最初から上記方針を採用しています。

## 必要ツール

- Ruby (3.x 推奨)
- GDAL (`gdalwarp`, `gdal_translate`, `gdalinfo`)
- Node.js / npm
- [just](https://github.com/casey/just)
- Martin（`unstable-cog` 対応ビルド推奨）

## セットアップ

```bash
just docs-install
```

## COG 生成

```bash
just cog \
  "https://oin-hotosm-temp.s3.amazonaws.com/5ea338e5c70abb0005869e8e/0/5ea338e5c70abb0005869e8f.tif" \
  8 \
  17 \
  abidjan.tif
```

内部では次を実行します。

1. `gdalwarp` で `EPSG:3857` に再投影
2. `gdal_translate -of COG` で `TILING_SCHEME=GoogleMapsCompatible` ほかを指定して COG 化

`minzoom` / `maxzoom` は `OVERVIEW_COUNT` 等へ反映します。`ZOOM_LEVEL` が使える GDAL では `-co ZOOM_LEVEL=<maxzoom>` も使います。

## Martin 起動

```bash
just martin abidjan.tif
```

## docs サイト起動（MapLibre デモ）

```bash
just docs-dev
```

- デフォルトの Martin 接続先: `http://localhost:3000`
- デフォルト source 名: `abidjan`
- 既定の TileJSON URL: `http://localhost:3000/<source>/tilejson.json`

### source 名や接続先の変更

URL パラメータで変更できます。

- `?source=my_cog_source`
- `?martin=http://localhost:3000`
- `?tilejson=http://localhost:3000/my_cog_source/tilejson.json`

例:

```text
http://localhost:5173/?source=abidjan&martin=http://localhost:3000
```

## ローカル開発フロー

1. `just cog ...` で COG 作成
2. ターミナル1: `just martin <FILE>`
3. ターミナル2: `just docs-dev`
4. ブラウザで確認（`docs/` は Martin の raster TileJSON を読む）

補助として:

```bash
just dev abidjan.tif
```

（2ターミナル運用の案内を表示）

## GitHub Pages 向け

```bash
just docs-build
```

- `docs/vite.config.js` で `base: './'`
- `vite-plugin-singlefile` で JS/CSS を `index.html` に埋め込み
- 相対パス問題を起こしにくい構成

`docs/dist/` を Pages の公開対象にしてください（ワークフローは未同梱）。

## 一括チェック

```bash
just check
```

## 制約・注意点

- 大きな GeoTIFF はダウンロード/変換に時間とディスク容量が必要
- GDAL バージョン差異により COG driver オプション対応が異なる場合がある
- Martin の COG 対応（特に `unstable-cog`）は experimental / unstable な側面がある
