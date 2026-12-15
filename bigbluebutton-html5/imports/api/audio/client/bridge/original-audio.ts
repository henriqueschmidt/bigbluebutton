import logger from '/imports/startup/client/logger';
import MediaStreamUtils from '/imports/utils/media-stream-utils';
import OriginalAudioPublisher from './original-audio-publisher';
import { doGUM } from './service';

export default new OriginalAudioPublisher({
  resolveDevice: (track) => MediaStreamUtils.extractDeviceIdFromStream(new MediaStream([track]), 'audio'),
  captureStream: (deviceId) => doGUM({ audio: { deviceId: { exact: deviceId } } }, { originalAudio: true }),
  report: (room, error) => {
    logger.warn({
      logCode: 'original_audio_publish',
      extraInfo: { room, errorName: error.name, error: error.message },
    }, 'Could not update the original audio recording track');
  },
});
