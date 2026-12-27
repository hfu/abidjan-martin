#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'net/http'
require 'open3'
require 'resolv'
require 'uri'

class MuroranMosaicPmtilesBuilder
  REQUIRED_COMMANDS = %w[gdalinfo gdal_translate gdalwarp gdalbuildvrt pmtiles curl bsdtar].freeze

  DEFAULT_AIRPHOTO_ZIP_URL = 'https://gic-datastorage.s3.ap-northeast-1.amazonaws.com/muroran-shi/R4_muroran_Airphoto.zip'
  DEFAULT_TFW_DIR = 'src/muroran_tfw'
  DEFAULT_OUTPUT = 'dst/muroran-mosaic.pmtiles'
  DEFAULT_MINZOOM = 14
  DEFAULT_MAXZOOM = 22
  ATTRIBUTION = '室蘭市 (CC-BY)'

  STAGING_ROOT = 'src/cog-sources/muroran-mosaic'
  DOWNLOAD_MAX_ATTEMPTS = Integer(ENV.fetch('COG_DOWNLOAD_MAX_ATTEMPTS', '120'))
  DOWNLOAD_MAX_TIME = ENV.fetch('COG_DOWNLOAD_MAX_TIME', '0')
  DNS_MAX_WAIT_ATTEMPTS = Integer(ENV.fetch('COG_DNS_MAX_WAIT_ATTEMPTS', '720'))

  def initialize(output_path:, tfw_dir:, zip_url:, minzoom:, maxzoom:)
    @output_path = output_path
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

    FileUtils.mkdir_p(File.dirname(@output_path))
    FileUtils.mkdir_p(STAGING_ROOT)

    download_zip!

    georef_tiles = build_georeferenced_tiles!
    raise '有効な georeference タイルが見つかりませんでした。' if georef_tiles.empty?

    vrt_path = File.join(STAGING_ROOT, 'muroran.vrt')
    warped_3857 = File.join(STAGING_ROOT, 'muroran_3857.tif')
    mbtiles_path = File.join(STAGING_ROOT, 'muroran.mbtiles')

    build_vrt!(georef_tiles, vrt_path)
    warp_to_3857!(vrt_path, warped_3857)
    to_mbtiles!(warped_3857, mbtiles_path)
    to_pmtiles!(mbtiles_path)

    sanity_check_output!
    warn "PMTiles の生成が完了しました: #{@output_path}"
  rescue StandardError => e
    abort_with(e.message)
  end

  private

  def validate_inputs!
    raise 'URL は http:// または https:// を指定してください。' unless @zip_url.match?(%r{^https?://})
    raise 'maxzoom は minzoom 以上にしてください。' if @maxzoom < @minzoom
    raise "TFW ディレクトリが見つかりません: #{@tfw_dir}" unless Dir.exist?(@tfw_dir)
  end

  def check_dependencies!
    missing = REQUIRED_COMMANDS.reject { |cmd| command_available?(cmd) }
    return if missing.empty?

    raise "必要なコマンドが見つかりません: #{missing.join(', ')}"
  end

  def command_available?(command)
    system('bash', '-lc', "command -v #{command} >/dev/null 2>&1")
  end

  def zip_path
    File.join(STAGING_ROOT, 'source.zip')
  end

  def raw_dir
    File.join(STAGING_ROOT, 'raw')
  end

  def georef_dir
    File.join(STAGING_ROOT, 'epsg6680')
  end

  def download_zip!
    FileUtils.mkdir_p(STAGING_ROOT)

    remote_size = fetch_remote_size
    transfer_failures = 0
    dns_failures = 0

    while transfer_failures < DOWNLOAD_MAX_ATTEMPTS
      unless hostname_resolvable?(@zip_url)
        dns_failures += 1
        raise "DNS 解決が継続的に失敗しています: #{@zip_url}" if dns_failures >= DNS_MAX_WAIT_ATTEMPTS

        wait_sec = [30 + dns_failures, 300].min
        warn "DNS 解決失敗 (#{dns_failures}/#{DNS_MAX_WAIT_ATTEMPTS})。#{wait_sec}s 待機して再試行します..."
        sleep(wait_sec)
        next
      end

      dns_failures = 0

      if remote_size && File.exist?(zip_path) && File.size(zip_path) >= remote_size
        if valid_zip?(zip_path)
          warn "既存ZIPが有効でリモートサイズに達しているためダウンロードをスキップします: #{zip_path}"
          return
        end

        warn "既存ZIPが壊れているため削除して再取得します: #{zip_path}"
        FileUtils.rm_f(zip_path)
      end

      resume_flag = File.exist?(zip_path) ? ['-C', '-'] : []
      command = [
        'curl', '--location',
        '--connect-timeout', '60',
        '--max-time', DOWNLOAD_MAX_TIME,
        '--retry', '3', '--retry-delay', '5', '--retry-all-errors',
        *resume_flag,
        '-o', zip_path, @zip_url
      ]

      warn "$ #{command.join(' ')}  [ZIP 試行 #{transfer_failures + 1}/#{DOWNLOAD_MAX_ATTEMPTS}]"
      status = system(*command)
      if status
        if remote_size && File.size(zip_path) < remote_size
          warn "ZIP サイズ不足: #{File.size(zip_path)} / #{remote_size} bytes"
          FileUtils.rm_f(zip_path)
        elsif !valid_zip?(zip_path)
          warn "ZIP 検証に失敗しました。壊れたファイルを削除して再試行します: #{zip_path}"
          FileUtils.rm_f(zip_path)
        else
          warn "ZIP ダウンロード完了: #{zip_path}"
          return
        end
      end
      transfer_failures += 1

      partial_size = File.exist?(zip_path) ? File.size(zip_path) : 0
      warn "ZIP ダウンロード失敗 (試行 #{transfer_failures}), 取得済み: #{(partial_size / 1024.0 / 1024).round(1)} MB"
      sleep([transfer_failures, 30].min)
    end

    raise "ZIP ダウンロードが #{DOWNLOAD_MAX_ATTEMPTS} 回失敗しました: #{@zip_url}"
  end

  def hostname_resolvable?(url)
    host = URI.parse(url).host
    return false unless host

    Resolv.getaddress(host)
    true
  rescue StandardError
    false
  end

  def valid_zip?(path)
    _stdout, stderr, status = Open3.capture3('bsdtar', '-tf', path)
    if !status.success?
      warn "ZIP 検証エラー: #{stderr.strip}"
      return false
    end

    true
  end

  def fetch_remote_size
    uri = URI.parse(@zip_url)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = (uri.scheme == 'https')
    http.open_timeout = 10
    http.read_timeout = 10
    response = http.head(uri.request_uri)
    content_length = response['content-length']
    content_length ? content_length.to_i : nil
  rescue StandardError
    nil
  end

  def tile_ids
    Dir.glob(File.join(@tfw_dir, '*.tfw')).map { |path| File.basename(path, '.tfw') }.sort
  end

  def build_georeferenced_tiles!
    FileUtils.mkdir_p(raw_dir)
    FileUtils.mkdir_p(georef_dir)

    georef_tiles = []
    tile_ids.each_with_index do |tile_id, idx|
      warn format('[%d/%d] タイル処理: %s', idx + 1, tile_ids.size, tile_id)

      raw_tile = File.join(raw_dir, "#{tile_id}.tif")
      georef_tile = File.join(georef_dir, "#{tile_id}_epsg6680.tif")

      begin
        extract_raw_tile!(tile_id, raw_tile) unless File.file?(raw_tile) && File.size(raw_tile).positive?
        ulx, uly, lrx, lry = compute_ullr_from_tfw!(tile_id, raw_tile)

        unless File.file?(georef_tile) && File.size(georef_tile).positive?
          georeference_tile!(raw_tile, georef_tile, ulx, uly, lrx, lry)
        end

        georef_tiles << georef_tile
      rescue StandardError => e
        warn "警告: タイル #{tile_id} をスキップします (#{e.message})"
      end
    end

    georef_tiles
  end

  def extract_raw_tile!(tile_id, raw_tile)
    command = "bsdtar -xOf #{zip_path.shellescape} '*#{tile_id}.tif' > #{raw_tile.shellescape}"
    run_shell_command!(command, "ZIP から #{tile_id}.tif 抽出")
    raise "抽出ファイルが空です: #{raw_tile}" unless File.file?(raw_tile) && File.size(raw_tile).positive?
  end

  def compute_ullr_from_tfw!(tile_id, raw_tile)
    tfw_path = File.join(@tfw_dir, "#{tile_id}.tfw")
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

  def georeference_tile!(raw_tile, georef_tile, ulx, uly, lrx, lry)
    command = [
      'gdal_translate',
      '-a_srs', 'EPSG:6680',
      '-a_ullr', ulx.to_s, uly.to_s, lrx.to_s, lry.to_s,
      '-co', 'COMPRESS=LZW',
      '-co', 'BIGTIFF=YES',
      raw_tile,
      georef_tile
    ]
    run_command!(command, "georef 付与: #{File.basename(raw_tile)}")
  end

  def build_vrt!(georef_tiles, vrt_path)
    list_path = File.join(STAGING_ROOT, 'georef_tiles.txt')
    File.write(list_path, georef_tiles.join("\n") + "\n")

    command = ['gdalbuildvrt', '-input_file_list', list_path, vrt_path]
    run_command!(command, 'VRT 生成')
  end

  def warp_to_3857!(vrt_path, warped_3857)
    command = [
      'gdalwarp',
      '-multi', '-wo', 'NUM_THREADS=ALL_CPUS',
      '-t_srs', 'EPSG:3857',
      '-r', 'bilinear',
      '-dstalpha',
      '-co', 'TILED=YES',
      '-co', 'BIGTIFF=YES',
      '-co', 'COMPRESS=LZW',
      vrt_path,
      warped_3857
    ]
    run_command!(command, 'モザイクを EPSG:3857 へ再投影')
  end

  def to_mbtiles!(warped_3857, mbtiles_path)
    command = [
      'gdal_translate',
      '-of', 'MBTILES',
      '-co', 'TILE_FORMAT=JPEG',
      '-co', 'QUALITY=85',
      '-co', 'ZOOM_LEVEL_STRATEGY=LOWER',
      '-co', 'WRITE_BOUNDS=YES',
      '-co', 'WRITE_MINMAXZOOM=YES',
      '-co', "MINZOOM=#{@minzoom}",
      '-co', "MAXZOOM=#{@maxzoom}",
      '-co', 'NAME=Muroran Airphoto Mosaic',
      '-co', 'DESCRIPTION=Muroran city aerial photos mosaic',
      '-mo', "ATTRIBUTION=#{ATTRIBUTION}",
      warped_3857,
      mbtiles_path
    ]

    run_command!(command, 'MBTiles 生成')
  end

  def to_pmtiles!(mbtiles_path)
    command = ['pmtiles', 'convert', mbtiles_path, @output_path]
    run_command!(command, 'PMTiles 変換')
  end

  def sanity_check_output!
    stdout, stderr, status = Open3.capture3('pmtiles', 'show', @output_path)
    raise "pmtiles show に失敗しました: #{stderr}" unless status.success?

    required = ['zoom', 'bounds']
    failed = required.reject { |key| stdout.downcase.include?(key) }
    raise "PMTiles の sanity check に失敗しました: #{failed.join(', ')}" unless failed.empty?
  end

  def run_shell_command!(command, label)
    warn "==> #{label}"
    warn "$ #{command}"

    status = system('bash', '-lc', command)
    return if status

    raise "コマンド実行に失敗しました: #{label}"
  end

  def run_command!(command, label)
    warn "==> #{label}"
    warn "$ #{command.join(' ')}"

    status = nil
    Open3.popen2e(*command) do |_stdin, out, wait_thr|
      out.each { |line| $stdout.write(line) }
      status = wait_thr.value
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

output_path = ARGV[0] || MuroranMosaicPmtilesBuilder::DEFAULT_OUTPUT
tfw_dir = ARGV[1] || MuroranMosaicPmtilesBuilder::DEFAULT_TFW_DIR
zip_url = ARGV[2] || MuroranMosaicPmtilesBuilder::DEFAULT_AIRPHOTO_ZIP_URL
minzoom = ARGV[3] || MuroranMosaicPmtilesBuilder::DEFAULT_MINZOOM
maxzoom = ARGV[4] || MuroranMosaicPmtilesBuilder::DEFAULT_MAXZOOM

MuroranMosaicPmtilesBuilder.new(
  output_path: output_path,
  tfw_dir: tfw_dir,
  zip_url: zip_url,
  minzoom: minzoom,
  maxzoom: maxzoom
).run!
