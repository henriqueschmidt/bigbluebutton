import React, { useEffect, useState, useSyncExternalStore } from 'react';
import originalAudio from '/imports/api/audio/client/bridge/original-audio';
import useMeeting from '/imports/ui/core/hooks/useMeeting';
import { useUserLiveKitMemberships, type LiveKitRoomRow } from './hooks';
import PrimaryLiveKitRoom from '/imports/ui/components/livekit/primary-room/component';
import SecondaryLiveKitRoom from '/imports/ui/components/livekit/secondary-room/component';
import BreakoutListenRoom from '/imports/ui/components/livekit/breakout-listen-room/component';

import { isMobile } from '/imports/utils/deviceInfo';
import useDeduplicatedSubscription from '/imports/ui/core/hooks/useDeduplicatedSubscription';
import MeetingStaticDataStore from '/imports/ui/core/singletons/meetingStaticData';
import {
  GET_MEETING_RECORDING_DATA,
  type getMeetingRecordingData,
} from '/imports/ui/components/nav-bar/nav-bar-graphql/recording-indicator/queries';

// Stop samples immediately on mute in the publisher. Keep the transport warm
// briefly so a short mute does not require another LiveKit handshake.
const IDLE_DISCONNECT_MS = 10_000;

const OriginalAudioConnection: React.FC<{ membership: LiveKitRoomRow }> = ({ membership }) => {
  const requested = useSyncExternalStore(originalAudio.subscribe, originalAudio.getRequestedRoom);
  const active = requested === membership.roomName;
  const [warm, setWarm] = useState(false);

  useEffect(() => {
    if (active || requested) {
      setWarm(active);
      return undefined;
    }
    if (!warm) return undefined;
    const timer = setTimeout(() => setWarm(false), IDLE_DISCONNECT_MS);
    return () => clearTimeout(timer);
  }, [active, requested, warm]);

  if (!active && (!warm || requested)) return null;
  return <SecondaryLiveKitRoom membership={membership} recordingOnly />;
};

const OriginalAudioRoom: React.FC<{ membership: LiveKitRoomRow }> = ({ membership }) => {
  const { data: recording } = useDeduplicatedSubscription<getMeetingRecordingData>(GET_MEETING_RECORDING_DATA);
  const { recordingPolicies } = MeetingStaticDataStore.getMeetingData();
  const capturing = recording?.meeting_recording[0]?.isRecording
    || recordingPolicies?.recordFullDurationMedia;
  return capturing ? <OriginalAudioConnection membership={membership} /> : null;
};

const renderMembership = (m: LiveKitRoomRow) => {
  const key = `${m.purpose}:${m.roomName}`;

  switch (m.purpose) {
    case 'audio-original':
      if (isMobile) return null;
      return m.roomName === `audio-original:${MeetingStaticDataStore.getMeetingData().meetingId}`
        ? <OriginalAudioRoom key={key} membership={m} />
        : <OriginalAudioConnection key={key} membership={m} />;
    case 'primary':
      return <PrimaryLiveKitRoom key={key} membership={m} />;
    case 'breakout-listen':
      return <BreakoutListenRoom key={key} membership={m} />;
    default:
      return <SecondaryLiveKitRoom key={key} membership={m} />;
  }
};

const LiveKitMembershipsManager: React.FC = () => {
  const { data: bridges } = useMeeting((m) => ({
    cameraBridge: m.cameraBridge,
    screenShareBridge: m.screenShareBridge,
    audioBridge: m.audioBridge,
  }));

  const shouldUseLiveKit = bridges?.cameraBridge === 'livekit'
    || bridges?.screenShareBridge === 'livekit'
    || bridges?.audioBridge === 'livekit';

  const memberships = useUserLiveKitMemberships();

  if (!shouldUseLiveKit) return null;

  return <>{memberships.map(renderMembership)}</>;
};

export default LiveKitMembershipsManager;
