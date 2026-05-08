import maplibregl from 'maplibre-gl'
import { LayerControl } from 'maplibre-gl-layer-control'
import { Protocol } from 'pmtiles'
import 'maplibre-gl/dist/maplibre-gl.css'
import 'maplibre-gl-layer-control/style.css'
import './style.css'

const CONFIG = {
  defaultMartinBaseUrl: 'http://localhost:3000',
  defaultSourceName: 'abidjan_martin_compatible_cog',
  defaultCenter: [-4.005, 5.33],
  defaultZoom: 10,
  defaultTileSize: 256,
}

const pmtilesProtocol = new Protocol()
maplibregl.addProtocol('pmtiles', pmtilesProtocol.tile)

function parseConfig() {
  const params = new URLSearchParams(window.location.search)
  const martinBaseUrl = params.get('martin') || CONFIG.defaultMartinBaseUrl
  const sourceName = params.get('source') || CONFIG.defaultSourceName
  const tilejsonUrl =
    params.get('tilejson') ||
    `${martinBaseUrl.replace(/\/$/, '')}/${sourceName}/tilejson.json`

  return { martinBaseUrl, sourceName, tilejsonUrl }
}

function setStatus(message, isError = false) {
  const status = document.getElementById('status')
  status.textContent = message
  status.dataset.error = isError ? 'true' : 'false'
}

function createBaseStyle() {
  return {
    version: 8,
    name: 'abidjan-martin-base-style',
    sources: {},
    layers: [
      {
        id: 'background',
        type: 'background',
        paint: { 'background-color': '#0b1020' },
      },
    ],
    terrain: null,
  }
}

async function fetchTileJson(url) {
  const response = await fetch(url)
  if (!response.ok) {
    throw new Error(`TileJSON の取得に失敗しました: ${response.status} ${response.statusText}`)
  }
  return response.json()
}

function ensureRasterLayer(map, sourceId, tilejson) {
  if (!map.getSource(sourceId)) {
    map.addSource(sourceId, {
      type: 'raster',
      tiles: tilejson.tiles,
      minzoom: tilejson.minzoom,
      maxzoom: tilejson.maxzoom,
      tileSize: tilejson.tileSize || CONFIG.defaultTileSize,
      attribution: tilejson.attribution,
    })
  }

  const layerId = `${sourceId}-layer`
  if (!map.getLayer(layerId)) {
    map.addLayer({
      id: layerId,
      type: 'raster',
      source: sourceId,
      paint: {
        'raster-opacity': 1,
      },
    })
  }

  return layerId
}

function attachLayerControl(map, layerIds) {
  const control = new LayerControl({
    collapsed: true,
    panelWidth: 280,
    panelMinWidth: 220,
    panelMaxWidth: 360,
    layers: layerIds,
  })
  map.addControl(control, 'top-left')
}

async function initMap() {
  const runtime = parseConfig()
  const sourceId = `martin-${runtime.sourceName}`

  setStatus(
    `martin=${runtime.martinBaseUrl}, source=${runtime.sourceName}, tilejson=${runtime.tilejsonUrl}`,
  )

  const map = new maplibregl.Map({
    container: 'map',
    style: createBaseStyle(),
    center: CONFIG.defaultCenter,
    zoom: CONFIG.defaultZoom,
    maxPitch: 85,
    hash: true,
  })

  map.addControl(new maplibregl.NavigationControl(), 'top-right')
  map.addControl(new maplibregl.GlobeControl(), 'top-right')

  map.on('error', (event) => {
    console.error('MapLibre error:', event.error || event)
  })

  map.once('load', async () => {
    try {
      const tilejson = await fetchTileJson(runtime.tilejsonUrl)
      if (!Array.isArray(tilejson.tiles) || tilejson.tiles.length === 0) {
        throw new Error('TileJSON に tiles 配列がありません。')
      }

      const rasterLayerId = ensureRasterLayer(map, sourceId, tilejson)
      attachLayerControl(map, [rasterLayerId])

      map.once('sourcedata', () => {
        setStatus(`読み込み成功: ${runtime.tilejsonUrl}`)
      })
    } catch (error) {
      console.error('Martin raster 初期化に失敗:', error)
      setStatus(`読み込み失敗: ${error.message}`, true)
    }
  })
}

void initMap()
