#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'tmpdir'

class MartinCogBuilder
  REQUIRED_COMMANDS = %w[gdalwarp gdal_translate gdalinfo].freeze

  def initialize(url:, minzoom:, maxzoom:, output_path:)
    @url = url
    @minzoom = Integer(minzoom)
    @maxzoom = Integer(maxzoom)
    @output_path = output_path
  rescue ArgumentError
    abort_with('minzoom と maxzoom は整数で指定してください。')
  end

  def run!
    validate_inputs!
    check_dependencies!

    Dir.mktmpdir('martin-cog-') do |tmpdir|
      warped_path = File.join(tmpdir, 'warped_3857.tif')
      run_warp!(warped_path)
      run_translate!(warped_path)
    end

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

  def source_path
    @source_path ||= @url.start_with?('/vsicurl/') ? @url : "/vsicurl/#{@url}"
  end

  def run_warp!(warped_path)
    command = [
      'gdalwarp',
      '-t_srs', 'EPSG:3857',
      '-r', 'bilinear',
      '-dstalpha',
      '-co', 'TILED=YES',
      '-co', 'BIGTIFF=YES',
      source_path,
      warped_path
    ]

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

    checks = {
      'EPSG:3857' => (stdout.include?('EPSG:3857') || stdout.include?('"EPSG","3857"')),
      'LAYOUT=COG' => stdout.include?('LAYOUT=COG'),
      'Tiling Scheme: GoogleMapsCompatible' => stdout.include?('GoogleMapsCompatible')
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

if ARGV.size != 4
  warn <<~USAGE
    Usage:
      ruby scripts/make_cog.rb <geotiff_url> <minzoom> <maxzoom> <output_tif>

    Example:
      ruby scripts/make_cog.rb \\
        "https://.../source.tif" \\
        8 17 abidjan.tif
  USAGE
  exit 1
end

url, minzoom, maxzoom, output_path = ARGV
MartinCogBuilder.new(url: url, minzoom: minzoom, maxzoom: maxzoom, output_path: output_path).run!
