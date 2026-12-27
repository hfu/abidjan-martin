set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

default: help

# 利用可能タスク一覧を表示
help:
    @just --list

# GeoTIFF URL から Martin 互換 COG を生成: just cog URL MINZOOM MAXZOOM OUT [SRCNODATA] [ATTRIBUTION]
cog url minzoom maxzoom out srcnodata='' attribution='':
    ruby scripts/make_cog.rb "{{url}}" "{{minzoom}}" "{{maxzoom}}" "{{out}}" "{{srcnodata}}" "{{attribution}}"

# 室蘭 one-off: 1タイルを ZIP+TFW から COG へ変換
# Usage: just muroran-single [OUT] [TILE_ID] [TFW_DIR] [ZIP_URL] [MINZOOM] [MAXZOOM]
muroran-single out='dst/muroran-single.tif' tile_id='12PB733E' tfw_dir='src/muroran_tfw' zip_url='https://gic-datastorage.s3.ap-northeast-1.amazonaws.com/muroran-shi/R4_muroran_Airphoto.zip' minzoom='14' maxzoom='22':
    ruby scripts/muroran.rb "{{out}}" "{{tile_id}}" "{{tfw_dir}}" "{{zip_url}}" "{{minzoom}}" "{{maxzoom}}"

# 室蘭全域: TFW+ZIP からモザイク PMTiles を生成
# Usage: just muroran-mosaic-pmtiles [OUT] [TFW_DIR] [ZIP_URL] [MINZOOM] [MAXZOOM]
muroran-mosaic-pmtiles out='dst/muroran-mosaic.pmtiles' tfw_dir='src/muroran_tfw' zip_url='https://gic-datastorage.s3.ap-northeast-1.amazonaws.com/muroran-shi/R4_muroran_Airphoto.zip' minzoom='14' maxzoom='22':
    ruby scripts/muroran_mosaic_pmtiles.rb "{{out}}" "{{tfw_dir}}" "{{zip_url}}" "{{minzoom}}" "{{maxzoom}}"

# 室蘭 one-off の事前確認 (依存 + 空き容量)
muroran-preflight:
    command -v gdalinfo gdal_translate gdalwarp bsdtar curl >/dev/null
    mkdir -p src/cog-sources dst
    df -h src
    df -h .

# 依存をインストール
docs-install:
    npm install

# 開発サーバを起動 (Vite、LAN アクセス可)
docs-dev:
    npm run dev -- --host 0.0.0.0 --port 5173

# GitHub Pages 用にビルド (出力: docs/)
docs-build:
    npm run build

# ビルド済みを preview (LAN アクセス可)
docs-preview:
    npm run preview -- --host 0.0.0.0 --port 4173

# Martin をローカル COG ファイルで起動
martin file:
    RUST_LOG=info martin "{{file}}"

# 2ターミナル開発の案内を表示
dev file:
    @echo "Terminal 1: just martin '{{file}}'"
    @echo "Terminal 2: just docs-dev"

# 最低限の動作確認 (Ruby 構文 + docs build)
check:
    ruby -c scripts/make_cog.rb
    ruby -c scripts/muroran.rb
    ruby -c scripts/muroran_mosaic_pmtiles.rb
    npm install && npm run build
