import { gql } from '@apollo/client';
import apolloContextHolder from '/imports/ui/core/graphql/apolloContextHolder/apolloContextHolder';
import logger from '/imports/startup/client/logger';

const RECORD_USER_AUDIO_EVENT = gql`
  mutation RecordUserAudioEvent($event: String!, $mode: String!, $room: String!) {
    userRecordAudioEvent(event: $event, mode: $mode, room: $room)
  }
`;

type AudioEvent = 'AudioProcessingModeChangedEvent';

// GraphQL acknowledges publication to Redis. The Akka recorder runs asynchronously.
export default async function submitAudioEvent(event: AudioEvent, mode: string, room: string): Promise<boolean> {
  try {
    const { data } = await apolloContextHolder.getClient().mutate<{ userRecordAudioEvent: boolean }>({
      mutation: RECORD_USER_AUDIO_EVENT,
      variables: { event, mode, room },
    });
    if (data?.userRecordAudioEvent !== true) throw new Error('Audio event submission was not acknowledged');
    return true;
  } catch (error) {
    logger.warn({
      logCode: 'audio_recording_event_failed',
      extraInfo: {
        event, room, mode, error: error instanceof Error ? error.message : String(error),
      },
    }, 'Could not submit audio recording event');
    return false;
  }
}
