#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require 'shellwords'

# Use pre-extracted file from previous run
TILE_ID = '12PB733E'
TFW_DIR = '/tmp/muroran_tfw'
EXTRACTED_FILE = '/var/folders/2x/264_x00x3zbbbr53xg64tcjc0000gn/T/muroran-single-20260508-76238-t2z1s9/12PB733E.tif'
MIN_ZOOM = 14
MAX_ZOOM = 22

puts "=" * 80
puts "USING PRE-EXTRACTED FILE: #{EXTRACTED_FILE}"
puts "=" * 80

unless File.exist?(EXTRACTED_FILE) && File.size(EXTRACTED_FILE) > 0
  puts "✗ File not found or empty!"
  exit 1
end

puts "✓ File exists: #{File.size(EXTRACTED_FILE) / (1024**2)} MB"

Dir.mktmpdir('test-muroran-') do |tmpdir|
  raw_tile = EXTRACTED_FILE  # Use pre-extracted
  georef_6680 = File.join(tmpdir, "#{TILE_ID}_epsg6680.tif")
  warped_3857 = File.join(tmpdir, "#{TILE_ID}_epsg3857.tif")
  
  # Step 2: Compute bounds from TFW
  puts "\n>>> Computing bounds from TFW..."
  tfw_path = File.join(TFW_DIR, "#{TILE_ID}.tfw")
  tfw = File.read(tfw_path).lines.map { |line| Float(line.strip) }
  puts "TFW values: #{tfw.inspect}"
  
  x_res, y_res = tfw[0], tfw[3]
  x_center, y_center = tfw[4], tfw[5]
  
  # Get raster size
  puts "\n>>> Getting raster size..."
  stdout, stderr, status = Open3.capture3('gdalinfo', '-json', raw_tile)
  if !status.success?
    puts "✗ gdalinfo failed: #{stderr}"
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
  Open3.popen2e(*command) { |_, out, thr|
    out.each { |line| print line }
    thr.join
  }
  if File.exist?(georef_6680)
    puts "✓ Georeferenced: #{File.size(georef_6680) / (1024**2)} MB"
  else
    puts "✗ Georef failed"
    exit 1
  end
  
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
  Open3.popen2e(*command) { |_, out, thr|
    out.each { |line| print line }
    thr.join
  }
  if File.exist?(warped_3857)
    puts "✓ Warped: #{File.size(warped_3857) / (1024**2)} MB"
  else
    puts "✗ Warp failed"
    exit 1
  end
  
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
  Open3.popen2e(*command) { |_, out, thr|
    out.each { |line| print line }
    thr.join
  }
  
  # Verify
  if File.exist?('data/muroran-single.tif')
    puts "\n>>> Verifying COG..."
    stdout, stderr, status = Open3.capture3('gdalinfo', 'data/muroran-single.tif')
    if !status.success?
      puts "✗ gdalinfo failed:\n#{stderr}"
      exit 1
    end
    
    puts stdout.lines.grep(/EPSG:|LAYOUT=|GoogleMapsCompatible|COMPRESSION/).join
    puts "\n✓ SUCCESS: COG generated at data/muroran-single.tif (#{File.size('data/muroran-single.tif') / (1024**2)} MB)"
  else
    puts "✗ COG file not created"
    exit 1
  end
end
