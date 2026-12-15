# frozen_string_literal: true

require 'fileutils'

module BigBlueButton
  module OriginalAudio
    # The generic remux fallback preserves even unreadable input. Keep failed
    # originals in the raw archive, outside the set used for audio comparisons.
    def self.validate(directory, logger)
      return unless File.directory?(directory)

      Dir.each_child(directory) do |name|
        file = File.join(directory, name)
        next unless File.file?(file)
        next if system('ffmpeg', '-nostdin', '-v', 'error', '-xerror', '-abort_on', 'empty_output',
                       '-threads', '1', '-i', file, '-map', '0:a:0', '-f', 'null', '-',
                       out: File::NULL, err: File::NULL)

        invalid = File.join(File.dirname(directory), 'audio-original-invalid')
        FileUtils.mkdir_p(invalid)
        FileUtils.mv(file, invalid)
        logger.warn("Original audio failed decoding, moved #{name} to #{invalid}")
      end
    end
  end
end
