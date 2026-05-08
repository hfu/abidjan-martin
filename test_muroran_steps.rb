#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require 'shellwords'

# Parameters
TILE_ID = '12PB733E'
TFW_DIR = '/tmp/muroran_tfw'
ZIP_URL = 'https://gic-datastorage.s3.ap-northeast-1.amazonaws.com/muroran-shi/R4_muroran_Airphoto.zip'
MIN_ZOOM = 14
MAX_ZOOM = 22

puts "=" * 80
puts "STEP 1: Extract raw tile from ZIP"
puts "=" * 80

Dir.mktmpdir('test-muroran-') do |tmpdir|
  raw_tile = File.join(tmpdir, "#{TILE_ID}.tif")
  georef_6680 = File.join(tmpdir, "#{TILE_ID}_epsg6680.tif")
  warped_3857 = File.join(tmpdir, "#{TILE_ID}_epsg3857.tif")
  
  # Step 1: Extract
  puts "\n>>> Extracting #{TILE_ID}.tif from ZIP..."
  command = "curl -L --fail --silent #{ZIP_URL.shellescape} | bsdtar -xOf - '*#{TILE_ID}.tif' > #{raw_tile.shellescape}"
  puts "$ #{command}"
  system('bash', '-lc', command)
  
  if File.exist?(raw_tile) && File.size(raw_tile) > 0
    puts "✓ Extracted: #{File.size(raw_tile) / (1024**2)} MB"
  else
    puts "✗ FAILED: #{raw_tile} not found or empty"
    exit 1
  end
  
  # Step 2: Compute bounds from TFW
  puts "\n>>> Computing bounds from TFW..."
  tfw_path = File.join(TFW_DIR, "#{TILE_ID}.tfw")
  tfw = File.read(tfw_path).lines.map { |line| Float(line.strip) }
  puts "TFW values: #{tfw.inspect}"
  
  x_res, y_res = tfw[0], tfw[3]
  x_center, y_center = tfw[4], tfw[5]
  
  # Get raster size
  stdout, _, status = Open3.capture3('gdalinfo', '-json', raw_tile)
  if !status.success?
    puts "✗ gdalinfo failed"
    exit 1
  end
  
  json = JSON.parse(stdout)
  width, height = json['size']
  puts "Raster size: #{width}x#{height} pixels"
  
  ulx = x_center - (x_res / 2.0)
  uly = y_center - (y_res / 2.0)
  lrx = ulx + (width * x_res)
  lry = uly + (height * y_res)
  
  puts "UL/LR (EPSG:6680): #{ulx.round(3)} #{uly.round(3)} #{lrx.round(3)} #{lry.round(3)}"
  
  # Step 3: Georeference
  puts "\n>>> Georeferencing (EPSG:6680)..."
  command = [
    'gdal_translate',
    '-a_srs', 'EPSG:6680',
    '-a_ullr', ulx.to_s, uly.to_s, lrx.to_s, lry.to_s,
    '-co', 'COMPRESS=LZW',
    '-co', 'BIGTIFF=YES',
    raw_tile,
    georef_6680
  ]
  puts "$ #{command.join(' ')}"
  system(*command)
  puts "✓ Georeferenced: #{File.size(georef_6680) / (1024**2)} MB"
  
  # Step 4: Reproject to 3857
  puts "\n>>> Reprojecting to EPSG:3857..."
  command = [
    'gdalwarp',
    '-t_srs', 'EPSG:3857',
    '-r', 'bilinear',
    '-dstalpha',
    '-co', 'TILED=YES',
    '-co', 'BIGTIFF=YES',
    '-co', 'COMPRESS=LZW',
    georef_6680,
    warped_3857
  ]
  puts "$ #{command.join(' ')}"
  system(*command)
  puts "✓ Warped: #{File.size(warped_3857) / (1024**2)} MB"
  
  # Step 5: Convert to COG
  puts "\n>>> Converting to COG (LZW)..."
  overview_count = [MAX_ZOOM - MIN_ZOOM, 0].max
  command = [
    'gdal_translate',
    '-of', 'COG',
    '-co', 'BIGTIFF=YES',
    '-co', 'TILING_SCHEME=GoogleMapsCompatible',
    '-co', 'ADD_ALPHA=YES',
    '-co', 'OVERVIEWS=IGNORE_EXISTING',
    '-co', 'COMPRESS=LZW',
    '-co', 'NUM_THREADS=ALL_CPUS',
    '-co', 'ZOOM_LEVEL_STRATEGY=LOWER',
    '-co', 'SPARSE_OK=TRUE',
    '-co', 'BLOCKSIZE=512',
    '-co', "OVERVIEW_COUNT=#{overview_count}",
    '-co', "ALIGNED_LEVELS=#{overview_count + 1}",
    '-mo', "ATTRIBUTION=室蘭市 (CC-BY)",
    '-mo', 'TIFFTAG_IMAGEDESCRIPTION=室蘭市 (CC-BY)',
    '-mo', 'TIFFTAG_COPYRIGHT=室蘭市 (CC-BY)',
    warped_3857,
    'data/muroran-single.tif'
  ]
  puts "$ #{command.join(' ')}"
  system(*command)
  
  # Verify
  puts "\n>>> Verifying COG..."
  stdout, stderr, status = Open3.capture3('gdalinfo', 'data/muroran-single.tif')
  if !status.success?
    puts "✗ gdalinfo failed:\n#{stderr}"
    exit 1
  end
  
  puts stdout.lines.grep(/EPSG:|LAYOUT=|GoogleMapsCompatible|COMPRESSION/).join
  puts "✓ SUCCESS: COG generated at data/muroran-single.tif (#{File.size('data/muroran-single.tif') / (1024**2)} MB)"
end
