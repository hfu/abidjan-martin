set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

default: help

# 利用可能タスク一覧を表示
help:
    @just --list

# GeoTIFF URL から Martin 互換 COG を生成: just cog URL MINZOOM MAXZOOM OUT
cog url minzoom maxzoom out:
    ruby scripts/make_cog.rb "{{url}}" "{{minzoom}}" "{{maxzoom}}" "{{out}}"

# docs の依存をインストール

docs-install:
    cd docs && npm install

# docs の開発サーバを起動 (Vite)
docs-dev:
    cd docs && npm run dev -- --host 0.0.0.0 --port 5173

# docs を GitHub Pages 用にビルド
docs-build:
    cd docs && npm run build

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
    cd docs && npm install && npm run build
