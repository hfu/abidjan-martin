#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'

class MuroranSingleBuilder
  REQUIRED_COMMANDS = %w[gdalinfo gdal_translate gdalwarp curl bsdtar].freeze

  DEFAULT_AIRPHOTO_ZIP_URL = 'https://gic-datastorage.s3.ap-northeast-1.amazonaws.com/muroran-shi/R4_muroran_Airphoto.zip'
  DEFAULT_TFW_DIR = 'src/muroran_tfw'
  DEFAULT_TILE_ID = '12PB733E'
  DEFAULT_OUTPUT = 'dst/muroran-single.tif'
  DEFAULT_MINZOOM = 14
  DEFAULT_MAXZOOM = 22
  ATTRIBUTION = '室蘭市 (CC-BY)'
  STAGING_ROOT = 'src/cog-sources'

  SINGLE_REQUIRED_FREE_GIB = 5
  MOSAIC_RECOMMENDED_FREE_GIB = 75

  def initialize(output_path:, tile_id:, tfw_dir:, zip_url:, minzoom:, maxzoom:)
    @output_path = output_path
    @tile_id = tile_id
    @tfw_dir = tfw_dir
    @zip_url = zip_url
    @minzoom = Integer(minzoom)
    @maxzoom = Integer(maxzoom)
  rescue ArgumentError
    abort_with('minzoom と maxzoom は整数で指定してください。')
  end

  def run!
    validate_inputs!
    check_dependencies!
    check_storage!

    FileUtils.mkdir_p(File.dirname(@output_path))
    FileUtils.mkdir_p(stage_dir)

    raw_tile = File.join(stage_dir, "#{@tile_id}.tif")
    georef_6680 = File.join(stage_dir, "#{@tile_id}_epsg6680.tif")
    warped_3857 = File.join(stage_dir, "#{@tile_id}_epsg3857.tif")

    extract_raw_tile!(raw_tile)
    ulx, uly, lrx, lry = compute_ullr_from_tfw!(raw_tile)
    georeference_tile!(raw_tile, georef_6680, ulx, uly, lrx, lry)
    reproject_to_3857!(georef_6680, warped_3857)
    convert_to_cog!(warped_3857)

    sanity_check_output!
    warn "COG の生成が完了しました: #{@output_path}"
  rescue StandardError => e
    abort_with(e.message)
  end

  private

  def validate_inputs!
    raise 'URL は http:// または https:// を指定してください。' unless @zip_url.match?(%r{^https?://})
    raise 'maxzoom は minzoom 以上にしてください。' if @maxzoom < @minzoom

    tfw_path = File.join(@tfw_dir, "#{@tile_id}.tfw")
    raise "TFW が見つかりません: #{tfw_path}" unless File.file?(tfw_path)
  end

  def check_dependencies!
    missing = REQUIRED_COMMANDS.reject { |cmd| command_available?(cmd) }
    return if missing.empty?

    raise "必要なコマンドが見つかりません: #{missing.join(', ')}"
  end

  def command_available?(command)
    system('bash', '-lc', "command -v #{command} >/dev/null 2>&1")
  end

  def stage_dir
    File.join(STAGING_ROOT, "muroran-#{@tile_id.downcase}")
  end

  def check_storage!
    avail_src = free_gib(existing_parent_dir(File.expand_path(STAGING_ROOT)))
    out_probe = existing_parent_dir(File.expand_path(File.dirname(@output_path)))
    avail_out = free_gib(out_probe)
    avail = [avail_src, avail_out].min

    warn format('空き容量チェック: src_fs=%.1f GiB, output_fs=%.1f GiB', avail_src, avail_out)
    raise format('空き容量不足です: 最低 %.1f GiB 必要です', SINGLE_REQUIRED_FREE_GIB) if avail < SINGLE_REQUIRED_FREE_GIB

    if avail < MOSAIC_RECOMMENDED_FREE_GIB
      warn format('注意: モザイク計画の推奨空き容量 %.1f GiB に未達です (現在 %.1f GiB)', MOSAIC_RECOMMENDED_FREE_GIB, avail)
    end
  end

  def existing_parent_dir(path)
    current = path
    until Dir.exist?(current)
      parent = File.dirname(current)
      break if parent == current

      current = parent
    end
    current
  end

  def free_gib(path)
    stdout, stderr, status = Open3.capture3('df', '-k', path)
    raise "df の実行に失敗: #{stderr}" unless status.success?

    lines = stdout.split("\n")
    raise "df の出力が不正です: #{stdout}" if lines.size < 2

    fields = lines[1].split
    available_kib = Integer(fields[3])
    available_kib / 1024.0 / 1024.0
  end

  def extract_raw_tile!(raw_tile)
    warn "==> ZIP からタイルを抽出: #{@tile_id}.tif"
    # ZIP 内の日本語ディレクトリ名は環境で文字化けしやすいため、basename ワイルドカードで抽出する。
    command = "curl -L --fail --silent #{@zip_url.shellescape} | bsdtar -xOf - '*#{@tile_id}.tif' > #{raw_tile.shellescape}"
    run_shell_command!(command, '室蘭ZIPから1タイル抽出')

    raise "抽出ファイルが空です: #{raw_tile}" unless File.file?(raw_tile) && File.size(raw_tile).positive?
  end

  def compute_ullr_from_tfw!(raw_tile)
    tfw_path = File.join(@tfw_dir, "#{@tile_id}.tfw")
    tfw = File.read(tfw_path).lines.map { |line| Float(line.strip) }
    raise "TFW の行数が不正です: #{tfw_path}" unless tfw.size == 6

    x_res = tfw[0]
    y_res = tfw[3]
    x_center = tfw[4]
    y_center = tfw[5]

    width, height = raster_size(raw_tile)

    ulx = x_center - (x_res / 2.0)
    uly = y_center - (y_res / 2.0)
    lrx = ulx + (width * x_res)
    lry = uly + (height * y_res)

    warn format('UL/LR (EPSG:6680): %.3f %.3f %.3f %.3f', ulx, uly, lrx, lry)
    [ulx, uly, lrx, lry]
  end

  def raster_size(path)
    stdout, stderr, status = Open3.capture3('gdalinfo', '-json', path)
    raise "gdalinfo -json に失敗しました: #{stderr}" unless status.success?

    json = JSON.parse(stdout)
    size = json['size']
    raise "raster size 取得に失敗しました: #{path}" unless size.is_a?(Array) && size.size == 2

    [Integer(size[0]), Integer(size[1])]
  end

  def georeference_tile!(raw_tile, georef_6680, ulx, uly, lrx, lry)
    command = [
      'gdal_translate',
      '-a_srs', 'EPSG:6680',
      '-a_ullr', ulx.to_s, uly.to_s, lrx.to_s, lry.to_s,
      '-co', 'COMPRESS=LZW',
      '-co', 'BIGTIFF=YES',
      raw_tile,
      georef_6680
    ]
    run_command!(command, 'TFW 由来 georef 付与 (EPSG:6680)')
  end

  def reproject_to_3857!(georef_6680, warped_3857)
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
    run_command!(command, '3857 への再投影 (gdalwarp)')
  end

  def convert_to_cog!(warped_3857)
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
      '-co', "ALIGNED_LEVELS=#{aligned_levels}",
      '-mo', "ATTRIBUTION=#{ATTRIBUTION}",
      '-mo', "TIFFTAG_IMAGEDESCRIPTION=#{ATTRIBUTION}",
      '-mo', "TIFFTAG_COPYRIGHT=#{ATTRIBUTION}",
      warped_3857,
      @output_path
    ]

    if supports_zoom_level?
      command.insert(-2, '-co')
      command.insert(-2, "ZOOM_LEVEL=#{@maxzoom}")
    else
      warn 'ZOOM_LEVEL オプション未対応の GDAL です。ZOOM_LEVEL は指定せず継続します。'
    end

    run_command!(command, 'Martin 互換 COG 変換 (gdal_translate)')
  end

  def overview_count
    [@maxzoom - @minzoom, 0].max
  end

  def aligned_levels
    overview_count + 1
  end

  def supports_zoom_level?
    stdout, stderr, status = Open3.capture3('gdalinfo', '--format', 'COG')
    if !status.success?
      warn "警告: gdalinfo --format COG の実行に失敗したため ZOOM_LEVEL 判定をスキップします。\n#{stderr}"
      return false
    end

    stdout.include?('ZOOM_LEVEL')
  end

  def sanity_check_output!
    stdout, stderr, status = Open3.capture3('gdalinfo', @output_path)
    raise "gdalinfo に失敗しました:\n#{stderr}" unless status.success?

    epsg_3857_ok = (
      stdout.include?('EPSG:3857') ||
      stdout.include?('"EPSG","3857"') ||
      stdout.match?(/ID\["EPSG",\s*3857\]/)
    )

    checks = {
      'EPSG:3857' => epsg_3857_ok,
      'LAYOUT=COG' => stdout.include?('LAYOUT=COG'),
      'GoogleMapsCompatible' => stdout.include?('GoogleMapsCompatible'),
      'COMPRESS=LZW' => stdout.include?('COMPRESSION=LZW'),
      'BLOCKSIZE=512' => stdout.include?('Block=512x512')
    }

    failed = checks.select { |_name, ok| !ok }.keys
    raise "出力 COG の sanity check に失敗しました: #{failed.join(', ')}" unless failed.empty?
  end

  def run_shell_command!(command, label)
    warn "==> #{label}"
    warn "$ #{command}"

    status = system('bash', '-lc', command)
    warn "✓ #{label} 完了 (exit=#{$?.exitstatus})" if status
    return if status

    raise "コマンド実行に失敗しました: #{label} (exit=#{$?.exitstatus})"
  end

  def run_command!(command, label)
    warn "==> #{label}"
    warn "$ #{command.join(' ')}"

    status = nil
    Open3.popen2e(*command) do |_stdin, out, wait_thr|
      out.each { |line| $stdout.write(line) }
      status = wait_thr.value  # value でプロセスの終了を待つ
    end

    return if status&.success?

    raise "コマンド実行に失敗しました (exit=#{status&.exitstatus}): #{command.first}"
  end

  def abort_with(message)
    warn "ERROR: #{message}"
    exit 1
  end
end

class String
  def shellescape
    "'#{gsub("'", "'\\''")}'"
  end
end

output_path = ARGV[0] || MuroranSingleBuilder::DEFAULT_OUTPUT
tile_id = ARGV[1] || MuroranSingleBuilder::DEFAULT_TILE_ID
tfw_dir = ARGV[2] || MuroranSingleBuilder::DEFAULT_TFW_DIR
zip_url = ARGV[3] || MuroranSingleBuilder::DEFAULT_AIRPHOTO_ZIP_URL
minzoom = ARGV[4] || MuroranSingleBuilder::DEFAULT_MINZOOM
maxzoom = ARGV[5] || MuroranSingleBuilder::DEFAULT_MAXZOOM

MuroranSingleBuilder.new(
  output_path: output_path,
  tile_id: tile_id,
  tfw_dir: tfw_dir,
  zip_url: zip_url,
  minzoom: minzoom,
  maxzoom: maxzoom
).run!
