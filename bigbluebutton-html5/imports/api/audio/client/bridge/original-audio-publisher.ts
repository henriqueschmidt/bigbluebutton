import { Track, type Room } from 'livekit-client';

type Dependencies = {
  resolveDevice: (microphone: MediaStreamTrack) => string | null | undefined;
  captureStream: (deviceId: string) => Promise<MediaStream>;
  report: (room: string, error: Error) => void;
};

const INITIAL_RETRY_MS = 5_000;
const MAX_RETRY_MS = 60_000;

type Capture = { room: Room; deviceId: string; track?: MediaStreamTrack };

// The recording room has a publish-only membership. Never fall back to the
// primary room, even when the recorder connection is interrupted.
export default class OriginalAudioPublisher {
  private readonly rooms = new Map<string, Room>();

  private meetingId?: string;

  private requestedRoom?: string;

  private readonly listeners = new Set<() => void>();

  getRequestedRoom = (): string | undefined => this.requestedRoom;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };

  private microphone?: MediaStreamTrack;

  private capture?: Capture;

  private retry?: ReturnType<typeof setTimeout>;

  private retryDelay = INITIAL_RETRY_MS;

  private readonly dependencies: Dependencies;

  constructor(dependencies: Dependencies) {
    this.dependencies = dependencies;
  }

  setRoom(name: string, room?: Room): void {
    if (room) this.rooms.set(name, room);
    else this.rooms.delete(name);
    this.sync();
  }

  setMicrophone(track?: MediaStreamTrack, meetingId?: string): void {
    this.meetingId = meetingId;
    if (track !== this.microphone) {
      this.microphone?.removeEventListener('ended', this.sync);
      this.microphone?.removeEventListener('mute', this.sync);
      this.microphone?.removeEventListener('unmute', this.sync);
      this.microphone = track;
      track?.addEventListener('ended', this.sync);
      track?.addEventListener('mute', this.sync);
      track?.addEventListener('unmute', this.sync);
    }
    this.sync();
  }

  private sync = (): void => {
    const { meetingId, microphone, capture } = this;
    const active = microphone?.readyState === 'live' && microphone.enabled && !microphone.muted;
    // The microphone can become active before React has connected the recording room.
    const requested = meetingId && active ? `audio-original:${meetingId}` : undefined;
    if (this.requestedRoom !== requested) {
      this.requestedRoom = requested;
      this.listeners.forEach((listener) => listener());
    }
    const room = requested ? this.rooms.get(requested) : undefined;
    const deviceId = room && active ? this.dependencies.resolveDevice(microphone) : null;
    if (capture && capture.room === room && capture.deviceId === deviceId && capture.track?.readyState !== 'ended') {
      return;
    }

    if (capture) this.stop(capture);
    if (capture || !room || !active) this.retryDelay = INITIAL_RETRY_MS;
    if (!room || !active) return;
    if (!deviceId) {
      this.dependencies.report(room.name, new Error('Original audio microphone device is unavailable'));
      return;
    }
    this.start(room, deviceId);
  };

  private start(room: Room, deviceId: string): void {
    const next = { room, deviceId };
    this.capture = next;
    this.publish(next).catch((error) => this.fail(next, error));
  }

  private stop(capture: Capture): void {
    clearTimeout(this.retry);
    this.capture = undefined;
    // Stop samples synchronously, including while publishTrack is pending.
    const { track, room } = capture;
    if (track) {
      track.enabled = false;
      track.stop();
      this.unpublish(room, track);
    }
  }

  private unpublish(room: Room, track: MediaStreamTrack): void {
    room.localParticipant.unpublishTrack(track).catch((error) => this.dependencies.report(room.name, error));
  }

  private fail(capture: Capture, error: Error): void {
    if (this.capture !== capture) return;
    this.stop(capture);
    this.dependencies.report(capture.room.name, error);
    // Keep the failed request deduplicated until its room or input changes.
    this.capture = { room: capture.room, deviceId: capture.deviceId };
    if (['NotAllowedError', 'OverconstrainedError', 'SecurityError'].includes(error.name)) return;
    this.retry = setTimeout(() => {
      this.capture = undefined;
      this.sync();
    }, this.retryDelay);
    this.retryDelay = Math.min(this.retryDelay * 2, MAX_RETRY_MS);
  }

  private async publish(capture: Capture): Promise<void> {
    const stream = await this.dependencies.captureStream(capture.deviceId);
    const [track] = stream.getAudioTracks();
    if (!track) throw new Error('Original audio capture did not return a microphone track');
    if (this.capture !== capture) {
      track.stop();
      return;
    }
    this.capture.track = track;
    // Missing settings are common on some devices. Reject a reported mismatch
    // instead of labelling a processed or different input as original.
    const settings = track.getSettings();
    if ((settings.deviceId && settings.deviceId !== capture.deviceId)
      || settings.autoGainControl || settings.noiseSuppression || settings.echoCancellation) {
      throw new DOMException('Original audio capture settings differ from the request', 'OverconstrainedError');
    }
    const ended = () => this.fail(capture, new Error('Original audio microphone track ended'));
    track.addEventListener('ended', ended, { once: true });
    if (track.readyState === 'ended') {
      ended();
      return;
    }
    await capture.room.localParticipant.publishTrack(track, {
      name: 'audio-original',
      source: Track.Source.Microphone,
      red: false,
    });
    if (this.capture !== capture) {
      // An earlier unpublish can race with negotiation and find no publication yet.
      this.unpublish(capture.room, track);
    } else if (this.capture.track.readyState !== 'live') {
      ended();
    } else {
      this.retryDelay = INITIAL_RETRY_MS;
    }
  }
}
