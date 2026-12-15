# frozen_string_literal: true

require 'fileutils'
require 'open3'

module BigBlueButton
  module OriginalAudio
    # Allow for container rounding, encoder delay and the last Opus packet.
    DURATION_TOLERANCE_MS = 250

    # Use each file's own events. A microphone can be re-published several
    # times while its counterpart stays connected.
    def self.intervals(events)
      return {} unless events.at_xpath('/recording/event[starts-with(@eventname, "OriginalAudioTrack")]')

      tracks = {}
      events.xpath('/recording/event[filename]').each do |event|
        type = event['eventname']
        next unless %w[AudioTrackPublishedEvent AudioTrackUnpublishedEvent
                       OriginalAudioTrackPublishedEvent OriginalAudioTrackUnpublishedEvent].include?(type)

        original = type.start_with?('Original')
        next unless original || event.at_xpath('source')&.text == 'microphone'

        name = File.basename(event.at_xpath('filename').text)
        track = tracks[name] ||= { user: event.at_xpath('userId')&.text, original: original }
        track[type.end_with?('UnpublishedEvent') ? :stop : :start] = event['timestamp'].to_i
      end
      tracks
    end

    # A truncated WebM can remux successfully into a shorter, decodable file.
    # Read through the source packets too. FFprobe may report a demux error on
    # stderr while returning success, and live WebMs may have no duration tag.
    def self.source_duration(file)
      output, errors, status = Open3.capture3('ffprobe', '-v', 'error', '-select_streams', 'a:0',
                                             '-count_packets', '-show_entries', 'format=duration',
                                             '-of', 'csv=p=0', file)
      return :invalid unless status.success? && errors.empty?

      seconds = Float(output, exception: false)
      (seconds * 1000).round if seconds&.finite?
    end

    def self.decoded_duration(file)
      progress, errors, status = Open3.capture3('ffmpeg', '-nostdin', '-v', 'error', '-xerror',
                                               '-abort_on', 'empty_output', '-threads', '1', '-i', file,
                                               '-map', '0:a:0', '-progress', 'pipe:1', '-f', 'null', '-')
      return unless status.success? && errors.empty?

      micros = progress.scan(/^out_time_us=(\d+)$/).last
      micros.first.to_i / 1000 if micros
    end

    def self.validate(directory, logger, source_dir: nil, tracks: {})
      invalid = File.join(File.dirname(directory), 'audio-original-invalid')
      if File.directory?(directory)
        Dir.children(directory).each do |name|
          file = File.join(directory, name)
          next unless File.file?(file)

          source = source_dir && File.join(source_dir, name)
          source = nil unless source && File.file?(source)
          declared = source && source_duration(source)
          duration = decoded_duration(file)
          track = tracks[name]
          expected = track[:stop] - track[:start] if track && track[:start] && track[:stop]
          if declared != :invalid && duration&.positive? &&
             [declared, expected].compact.all? { |ms| ms <= duration + DURATION_TOLERANCE_MS }
            FileUtils.rm_f(File.join(invalid, name))
            next
          end

          # Keep the original bytes for diagnosis before the source is cleaned up.
          FileUtils.mkdir_p(invalid)
          FileUtils.cp(source || file, invalid)
          FileUtils.rm_f(file)
          logger.warn("Incomplete original audio #{name} moved to #{invalid} " \
                      "(decoded=#{duration.inspect}, declared=#{declared.inspect}, events=#{expected.inspect} ms)")
        end
      end
      report_gaps(directory, tracks, logger)
    end

    # Merge ranges before counting paired milliseconds. Two files can overlap
    # during a device change, and gaps between separate takes are not coverage.
    def self.ranges(entries)
      entries.sort_by { |_, track| track[:start] }.each_with_object([]) do |(_, track), result|
        if result.empty? || track[:start] > result.last[1]
          result << [track[:start], track[:stop]]
        else
          result.last[1] = [result.last[1], track[:stop]].max
        end
      end
    end

    def self.overlap(track, intervals)
      i = intervals.bsearch_index { |_, finish| finish > track[:start] }
      return [0, nil, nil] unless i && intervals[i][0] < track[:stop]

      leading = [intervals[i][0] - track[:start], 0].max
      total = 0
      while i < intervals.size && intervals[i][0] < track[:stop]
        start, finish = intervals[i]
        total += [finish, track[:stop]].min - [start, track[:start]].max
        i += 1
      end
      trailing = [track[:stop] - intervals[i - 1][1], 0].max
      [total, leading, trailing]
    end

    def self.report_gaps(directory, tracks, logger)
      normal = File.join(File.dirname(directory), 'audio')
      tracks.group_by { |_, track| track[:user] }.each_value do |entries|
        available = entries.select do |name, track|
          file = File.join(track[:original] ? directory : normal, name)
          complete = track[:user] && track[:start] && track[:stop] && track[:stop] > track[:start] && File.file?(file)
          logger.warn("Missing audio file or interval for #{name}") unless complete
          complete
        end
        originals, microphones = available.partition { |_, track| track[:original] }
        original_ranges = ranges(originals)
        normal_ranges = ranges(microphones)
        available.each do |name, track|
          duration = track[:stop] - track[:start]
          paired, leading, trailing = overlap(track, track[:original] ? normal_ranges : original_ranges)
          message = "Audio coverage #{name} start=#{track[:start]} duration=#{duration} paired=#{paired} ms"
          message += " unpaired_start=#{leading} unpaired_end=#{trailing} ms" if paired.positive?
          if paired.zero? || duration - paired > DURATION_TOLERANCE_MS
            logger.warn(message)
          else
            logger.info(message)
          end
        end
      end
    end
  end
end
