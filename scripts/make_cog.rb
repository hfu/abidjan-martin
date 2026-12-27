#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'digest'
require 'net/http'
require 'open3'
require 'resolv'
require 'uri'

class MartinCogBuilder
  REQUIRED_COMMANDS = %w[gdalwarp gdal_translate gdalinfo].freeze
  STAGING_ROOT = 'src/cog-sources'

  def initialize(url:, minzoom:, maxzoom:, output_path:, srcnodata: nil, attribution: nil)
    @url = url
    @minzoom = Integer(minzoom)
    @maxzoom = Integer(maxzoom)
    @output_path = output_path
    @srcnodata = srcnodata
    @attribution = attribution
  rescue ArgumentError
    abort_with('minzoom と maxzoom は整数で指定してください。')
  end

  LOCAL_DOWNLOAD_THRESHOLD = 3 * 1024 * 1024 * 1024  # 3 GB

  def run!
    validate_inputs!
    check_dependencies!
    FileUtils.mkdir_p(File.dirname(@output_path))

    FileUtils.mkdir_p(stage_dir)
    warped_path = File.join(stage_dir, 'warped_3857.tif')
    maybe_download_source!(stage_dir) do
      run_warp!(warped_path)
    end
    run_translate!(warped_path)

    sanity_check_output!
    warn "COG の生成が完了しました: #{@output_path}"
  rescue StandardError => e
    abort_with(e.message)
  end

  private

  def validate_inputs!
    raise 'URL は http:// または https:// を指定してください。' unless @url.match?(/^https?:\/\//)
    raise 'maxzoom は minzoom 以上にしてください。' if @maxzoom < @minzoom
  end

  def check_dependencies!
    missing = REQUIRED_COMMANDS.reject { |command| command_available?(command) }
    return if missing.empty?

    raise "必要なコマンドが見つかりません: #{missing.join(', ')}"
  end

  def command_available?(command)
    system('bash', '-lc', "command -v #{command} >/dev/null 2>&1")
  end

  # /vsicurl/ パス（リモート直接アクセス用）
  def vsicurl_path
    @url.start_with?('/vsicurl/') ? @url : "/vsicurl/#{@url}"
  end

  # 実際に gdalwarp に渡すパス（ダウンロード後はローカルパス）
  def source_path
    @source_path || vsicurl_path
  end

  def stage_dir
    @stage_dir ||= File.join(
      STAGING_ROOT,
      "#{File.basename(@output_path, File.extname(@output_path))}-#{Digest::SHA256.hexdigest(@url)[0, 8]}"
    )
  end

  # ソースが 3GB 超の場合はローカルにダウンロードしてから yield する
  def maybe_download_source!(stage_dir)
    remote_size = fetch_remote_size
    if remote_size && remote_size > LOCAL_DOWNLOAD_THRESHOLD
      warn "ソースファイルが #{remote_size / (1024 ** 3.0).round(1)} GB のため、ローカルにダウンロードします..."
      local_path = File.join(stage_dir, 'source.tif')
      download_source!(local_path)
      @source_path = local_path
    else
      size_desc = remote_size ? "#{(remote_size / (1024 ** 2.0)).round(1)} MB" : '不明'
      warn "ソースサイズ: #{size_desc} — /vsicurl/ で直接アクセスします"
      @source_path = nil  # vsicurl_path にフォールバック
    end
    yield
  ensure
    @source_path = nil
  end

  # HTTP HEAD でリモートファイルのサイズを取得する
  def fetch_remote_size
    uri = URI.parse(@url)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = (uri.scheme == 'https')
    http.open_timeout = 10
    http.read_timeout = 10
    response = http.head(uri.request_uri)
    content_length = response['content-length']
    content_length ? content_length.to_i : nil
  rescue StandardError => e
    warn "警告: リモートサイズの取得に失敗しました (#{e.message})。/vsicurl/ で直接アクセスします"
    nil
  end

  # curl でローカルにダウンロードする（切断時はレジューム再試行）
  DOWNLOAD_MAX_ATTEMPTS = Integer(ENV.fetch('COG_DOWNLOAD_MAX_ATTEMPTS', '120'))
  DOWNLOAD_MAX_TIME = ENV.fetch('COG_DOWNLOAD_MAX_TIME', '0')
  DNS_MAX_WAIT_ATTEMPTS = Integer(ENV.fetch('COG_DNS_MAX_WAIT_ATTEMPTS', '720'))

  def download_source!(local_path)
    warn "==> ソースのダウンロード (curl, レジューム対応, 最大 #{DOWNLOAD_MAX_ATTEMPTS} 回)"
    remote_size = fetch_remote_size
    transfer_failures = 0
    dns_failures = 0

    while transfer_failures < DOWNLOAD_MAX_ATTEMPTS
      unless hostname_resolvable?(@url)
        dns_failures += 1
        raise "DNS 解決が継続的に失敗しています: #{@url}" if dns_failures >= DNS_MAX_WAIT_ATTEMPTS

        wait_sec = [30 + dns_failures, 300].min
        warn "DNS 解決失敗 (#{dns_failures}/#{DNS_MAX_WAIT_ATTEMPTS})。#{wait_sec}s 待機して再試行します..."
        sleep(wait_sec)
        next
      end

      dns_failures = 0

      if remote_size && File.exist?(local_path) && File.size(local_path) >= remote_size
        warn "既存ファイルがリモートサイズに達しているためダウンロードをスキップします: #{local_path}"
        return
      end

      resume_flag = File.exist?(local_path) ? ['-C', '-'] : []
      command = [
        'curl', '--location',
        '--connect-timeout', '60',
        '--max-time', DOWNLOAD_MAX_TIME,
        '--retry', '3', '--retry-delay', '5',
        '--retry-all-errors',
        *resume_flag,
        '-o', local_path, @url
      ]
      warn "$ #{command.join(' ')}  [試行 #{transfer_failures + 1}/#{DOWNLOAD_MAX_ATTEMPTS}]"
      status = system(*command)
      if status
        warn "ダウンロード完了: #{local_path}"
        return
      end
      transfer_failures += 1
      partial_size = File.exist?(local_path) ? File.size(local_path) : 0
      warn "ダウンロード失敗 (試行 #{transfer_failures}), 取得済み: #{(partial_size / 1024.0 / 1024).round(1)} MB — 再開します..."
      sleep([transfer_failures, 30].min)
    end
    raise "ダウンロードが #{DOWNLOAD_MAX_ATTEMPTS} 回失敗しました: #{@url}"
  end

  def hostname_resolvable?(url)
    host = URI.parse(url).host
    return false unless host

    Resolv.getaddress(host)
    true
  rescue StandardError
    false
  end

  def run_warp!(warped_path)
    command = [
      'gdalwarp',
      '--config', 'GDAL_HTTP_MAX_RETRY', '5',
      '--config', 'GDAL_HTTP_RETRY_DELAY', '2',
      '-t_srs', 'EPSG:3857',
      '-r', 'bilinear',
      '-dstalpha',
      '-co', 'TILED=YES',
      '-co', 'BIGTIFF=YES',
      '-co', 'COMPRESS=LZW',
    ]

    if @srcnodata
      command += ['-srcnodata', @srcnodata, '-dstnodata', '0 0 0 0']
    end

    command += [source_path.to_s, warped_path]

    run_command!(command, '3857 への再投影 (gdalwarp)')
  end

  def run_translate!(warped_path)
    # Martin unstable-cog 互換性の要点:
    # 3857 再投影だけでは不十分な場合があるため、COG driver の
    # TILING_SCHEME=GoogleMapsCompatible を含む設定を明示します。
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
      '-co', "ALIGNED_LEVELS=#{aligned_levels}"
    ]

    if supports_zoom_level?
      command += ['-co', "ZOOM_LEVEL=#{@maxzoom}"]
    else
      warn 'ZOOM_LEVEL オプション未対応の GDAL です。ZOOM_LEVEL は指定せず継続します。'
    end

    if @attribution
      # GDAL メタデータ (tag 42112: GDAL_METADATA XML) — gdalinfo で確認可能
      command += ['-mo', "ATTRIBUTION=#{@attribution}"]
      # 標準 TIFF タグ (EXIF/TIFF 互換)
      command += ['-mo', "TIFFTAG_IMAGEDESCRIPTION=#{@attribution}"]
      command += ['-mo', "TIFFTAG_COPYRIGHT=#{@attribution}"]
    end

    command += [warped_path, @output_path]

    run_command!(command, 'Martin 互換 COG 変換 (gdal_translate)')
  end

  def overview_count
    [@maxzoom - @minzoom, 0].max
  end

  def aligned_levels
    # GoogleMapsCompatible のタイル階層に合わせるため、
    # overview 階層数 + ベース階層で揃える。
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
      'GoogleMapsCompatible' => stdout.include?('GoogleMapsCompatible')
    }

    failed = checks.select { |_name, ok| !ok }.keys
    return if failed.empty?

    raise "出力 COG の sanity check に失敗しました: #{failed.join(', ')}"
  end

  def run_command!(command, label)
    warn "==> #{label}"
    warn "$ #{command.join(' ')}"

    status = nil
    Open3.popen2e(*command) do |_stdin, combined_output, wait_thr|
      combined_output.each { |line| $stdout.write(line) }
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

unless ARGV.size.between?(4, 7)
  warn <<~USAGE
    Usage:
      ruby scripts/make_cog.rb <geotiff_url> <minzoom> <maxzoom> <output_tif> [srcnodata] [attribution]

    Examples:
      ruby scripts/make_cog.rb \\
        "https://.../source.tif" \\
        8 18 output.tif

      ruby scripts/make_cog.rb \\
        "https://.../source.tif" \\
        8 18 output.tif "0 0 0"

      ruby scripts/make_cog.rb \\
        "https://.../source.tif" \\
        8 18 output.tif "0 0 0" "Victor Gomes (CC-BY)"
  USAGE
  exit 1
end

url, minzoom, maxzoom, output_path, srcnodata, attribution = ARGV
srcnodata    = nil if srcnodata.nil?    || srcnodata.strip.empty?
attribution  = nil if attribution.nil?  || attribution.strip.empty?
MartinCogBuilder.new(
  url: url, minzoom: minzoom, maxzoom: maxzoom,
  output_path: output_path, srcnodata: srcnodata,
  attribution: attribution
).run!
