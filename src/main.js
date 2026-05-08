import maplibregl from 'maplibre-gl'
import 'maplibre-gl/dist/maplibre-gl.css'
import { Protocol } from 'pmtiles'
import { layers, DARK } from '@protomaps/basemaps'
import './style.css'

const protocol = new Protocol()
maplibregl.addProtocol('pmtiles', protocol.tile.bind(protocol))

const DEFAULT_TILEJSON = 'http://localhost:3000/a'

const params = new URLSearchParams(window.location.search)
const initialTilejson = params.get('tilejson') || DEFAULT_TILEJSON

const input = document.getElementById('tilejson-input')
const button = document.getElementById('load-btn')
const statusBar = document.getElementById('status-bar')

input.value = initialTilejson

function setStatus(text) {
  statusBar.textContent = text
}

function updateQuery(tilejsonUrl) {
  const next = new URL(window.location.href)
  next.searchParams.set('tilejson', tilejsonUrl)
  history.replaceState({}, '', next.toString())
}

// Protomaps DARK basemap — lang を指定しないと symbol レイヤーが生成されない
const basemapLayers = layers('protomaps', DARK, { lang: 'ja' })
const firstSymbolLayerId = basemapLayers.find((l) => l.type === 'symbol')?.id

const map = new maplibregl.Map({
  container: 'map',
  style: {
    version: 8,
    glyphs:
      'https://protomaps.github.io/basemaps-assets/fonts/{fontstack}/{range}.pbf',
    sprite: 'https://protomaps.github.io/basemaps-assets/sprites/v4/dark',
    sources: {
      protomaps: {
        type: 'vector',
        url: 'https://tunnel.optgeo.org/martin/protomaps-basemap',
        attribution:
          '<a href="https://protomaps.com">Protomaps</a> © <a href="https://openstreetmap.org">OpenStreetMap</a>',
      },
    },
    layers: basemapLayers,
  },
  center: [-5.32, 6.82],
  zoom: 10,
  hash: true,
})

map.addControl(new maplibregl.NavigationControl(), 'top-right')

async function loadTilejson(tilejsonUrl) {
  setStatus(`TileJSON を取得中: ${tilejsonUrl}`)

  const response = await fetch(tilejsonUrl)
  if (!response.ok) {
    throw new Error(`HTTP ${response.status} ${response.statusText}`)
  }

  const tj = await response.json()
  if (!Array.isArray(tj.tiles) || tj.tiles.length === 0) {
    throw new Error('TileJSON に tiles がありません')
  }

  if (map.getLayer('martin-layer')) {
    map.removeLayer('martin-layer')
  }
  if (map.getSource('martin-source')) {
    map.removeSource('martin-source')
  }

  map.addSource('martin-source', {
    type: 'raster',
    tiles: tj.tiles,
    tileSize: tj.tileSize ?? 256,
    minzoom: tj.minzoom ?? 0,
    maxzoom: tj.maxzoom ?? 22,
    attribution: tj.attribution || '',
  })

  // Insert raster above fill layers, below symbol/label layers
  map.addLayer(
    {
      id: 'martin-layer',
      type: 'raster',
      source: 'martin-source',
    },
    firstSymbolLayerId,
  )

  if (Array.isArray(tj.bounds) && tj.bounds.length === 4) {
    map.fitBounds(
      [
        [tj.bounds[0], tj.bounds[1]],
        [tj.bounds[2], tj.bounds[3]],
      ],
      { padding: 40, duration: 0 },
    )
  } else if (Array.isArray(tj.center) && tj.center.length >= 2) {
    map.jumpTo({
      center: [tj.center[0], tj.center[1]],
      zoom: tj.center[2] ?? map.getZoom(),
    })
  }

  setStatus(`表示中: ${tilejsonUrl}`)
  updateQuery(tilejsonUrl)
}

async function onLoadClick() {
  const tilejsonUrl = input.value.trim() || DEFAULT_TILEJSON
  button.disabled = true
  try {
    await loadTilejson(tilejsonUrl)
  } catch (err) {
    console.error('TileJSON load error:', err)
    setStatus(`エラー: ${err.message}`)
  } finally {
    button.disabled = false
  }
}

button.addEventListener('click', onLoadClick)
input.addEventListener('keydown', (event) => {
  if (event.key === 'Enter') {
    void onLoadClick()
  }
})

map.on('load', () => {
  void onLoadClick()
})
