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
end
