# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'logger'
require 'stringio'
require 'recordandplayback/original_audio'

class TestOriginalAudio < Minitest::Test
  def test_bad_tracks_are_preserved_outside_the_comparison_set
    skip 'ffmpeg is required' unless system('ffmpeg', '-version', out: File::NULL)

    Dir.mktmpdir do |root|
      originals = File.join(root, 'audio-original')
      invalid = File.join(root, 'audio-original-invalid')
      log = StringIO.new
      logger = Logger.new(log)
      BigBlueButton::OriginalAudio.validate(originals, logger)
      refute Dir.exist?(originals)

      FileUtils.mkdir_p(originals)
      assert system('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'sine=duration=0.2',
                    '-c:a', 'libopus', File.join(originals, 'good.webm'))
      assert system('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'color=size=32x32:duration=0.2',
                    '-an', '-c:v', 'libvpx', File.join(originals, 'video.webm'))
      File.write(File.join(originals, 'bad.webm'), 'invalid input')

      BigBlueButton::OriginalAudio.validate(originals, logger)

      assert_equal ['good.webm'], Dir.children(originals)
      assert_equal ['bad.webm', 'video.webm'], Dir.children(invalid).sort
      assert_equal 'invalid input', File.read(File.join(invalid, 'bad.webm'))
      assert_includes log.string, 'bad.webm'
      assert_includes log.string, 'video.webm'
    end
  end

  def test_a_truncated_source_is_preserved_even_after_successful_remux
    skip 'ffmpeg and ffprobe are required' unless %w[ffmpeg ffprobe].all? { |bin| system(bin, '-version', out: File::NULL) }

    Dir.mktmpdir do |root|
      source = File.join(root, 'source')
      originals = File.join(root, 'audio-original')
      FileUtils.mkdir_p([source, originals])
      raw = File.join(source, 'cut.webm')
      remuxed = File.join(originals, 'cut.webm')
      assert system('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'sine=duration=4', '-c:a', 'libopus', raw)
      File.truncate(raw, File.size(raw) / 2)
      assert system('ffmpeg', '-v', 'quiet', '-i', raw, '-c', 'copy', remuxed)
      assert_operator BigBlueButton::OriginalAudio.decoded_duration(remuxed), :>, 0

      BigBlueButton::OriginalAudio.validate(originals, Logger.new(StringIO.new), source_dir: source)

      refute File.exist?(remuxed)
      assert_equal File.binread(raw), File.binread(File.join(root, 'audio-original-invalid', 'cut.webm'))
    end
  end

  def test_live_webm_without_duration_uses_its_own_events
    skip 'ffmpeg and ffprobe are required' unless %w[ffmpeg ffprobe].all? { |bin| system(bin, '-version', out: File::NULL) }

    Dir.mktmpdir do |root|
      source = File.join(root, 'source')
      originals = File.join(root, 'audio-original')
      FileUtils.mkdir_p([source, originals])
      raw = File.join(source, 'ok.webm')
      assert system('ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'sine=duration=1', '-c:a', 'libopus',
                    '-live', '1', raw)
      assert_nil BigBlueButton::OriginalAudio.source_duration(raw)
      FileUtils.cp(raw, File.join(source, 'short.webm'))
      FileUtils.cp(Dir[File.join(source, '*')], originals)
      tracks = {
        'short.webm' => { original: true, user: 'a', start: 300, stop: 3300 },
        'ok.webm' => { original: true, user: 'a', start: 4300, stop: 5300 }
      }
      BigBlueButton::OriginalAudio.validate(originals, Logger.new(StringIO.new), source_dir: source, tracks: tracks)
      assert_equal ['ok.webm'], Dir.children(originals)
      assert_equal ['short.webm'], Dir.children(File.join(root, 'audio-original-invalid'))
    end
  end

  def test_coverage_excludes_pauses_and_disjoint_intervals
    track = { start: 100, stop: 500 }
    assert_equal [200, 0, 0], BigBlueButton::OriginalAudio.overlap(track, [[0, 200], [400, 600]])
    assert_equal [0, nil, nil], BigBlueButton::OriginalAudio.overlap(track, [[0, 100], [500, 600]])
  end

  def test_coverage_compares_files_for_the_same_user_and_excludes_missing_files
    require 'nokogiri'
    events = Nokogiri::XML('<recording/>')
    assert_empty BigBlueButton::OriginalAudio.intervals(events)
    [['a', 'one', true, 100, 600], ['a', 'two', true, 500, 800], ['a', 'mic', false, 0, 2000],
     ['a', 'missing', true, 900, 2000], ['b', 'other', true, 0, 2000]].each do |user, name, original, start, stop|
      { 'Published' => start, 'Unpublished' => stop }.each do |action, ms|
        type = "#{original ? 'Original' : ''}AudioTrack#{action}Event"
        events.root.add_child("<event eventname='#{type}' timestamp='#{ms}'><filename>/dir/#{name}</filename>" \
                              "<source>#{original ? 'audio-original' : 'microphone'}</source><userId>#{user}</userId></event>")
      end
    end
    tracks = BigBlueButton::OriginalAudio.intervals(events)
    assert_equal 5, tracks.size
    Dir.mktmpdir do |root|
      originals = File.join(root, 'audio-original')
      audio = File.join(root, 'audio')
      FileUtils.mkdir_p([originals, audio])
      %w[one two other].each { |name| FileUtils.touch(File.join(originals, name)) }
      FileUtils.touch(File.join(audio, 'mic'))
      log = StringIO.new
      BigBlueButton::OriginalAudio.report_gaps(originals, tracks, Logger.new(log))
      assert_includes log.string, 'Missing audio file or interval for missing'
      assert_includes log.string, 'mic start=0 duration=2000 paired=700 ms unpaired_start=100 unpaired_end=1200 ms'
      assert_includes log.string, 'other start=0 duration=2000 paired=0 ms'
    end
  end
end
