import assert from 'node:assert/strict';
import { test } from 'node:test';
import { setImmediate as flush } from 'node:timers/promises';
// Node requires the extension for native TypeScript imports.
// eslint-disable-next-line import/extensions
import OriginalAudioPublisher from '../imports/api/audio/client/bridge/original-audio-publisher.ts';

const track = () => Object.assign(new EventTarget(), {
  readyState: 'live',
  enabled: true,
  getSettings: () => ({}),
  stop() { this.readyState = 'ended'; },
  end() {
    this.stop();
    this.dispatchEvent(new Event('ended'));
  },
});

function setup(t) {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const mic = track();
  const publish = t.mock.fn(async () => {});
  const unpublish = t.mock.fn(async () => {});
  const capture = t.mock.fn(async () => ({ getAudioTracks: () => [track()] }));
  const report = t.mock.fn();
  const publisher = new OriginalAudioPublisher({
    resolveDevice: () => 'usb',
    captureStream: capture,
    report,
  });
  const room = {
    name: 'audio-original:main',
    localParticipant: { publishTrack: publish, unpublishTrack: unpublish },
  };
  publisher.setRoom(room.name, room);
  const start = () => publisher.setMicrophone(mic, 'main');
  const stop = () => publisher.setMicrophone();
  return {
    publish, unpublish, capture, report, start, stop, publisher,
  };
}

test('discards a late capture when the microphone is muted', async (t) => {
  const {
    capture, start, stop, publish,
  } = setup(t);
  const pending = Promise.withResolvers();
  capture.mock.mockImplementationOnce(() => pending.promise);
  start();
  stop();
  const late = track();
  pending.resolve({ getAudioTracks: () => [late] });
  await flush();
  assert.equal(late.readyState, 'ended');
  assert.equal(publish.mock.callCount(), 0);
});

['resolve', 'reject'].forEach((outcome) => {
  test(`recovers when the track ends during publish and the old request settles with ${outcome}`, async (t) => {
    const {
      publish, unpublish, start, report,
    } = setup(t);
    const pending = Promise.withResolvers();
    publish.mock.mockImplementationOnce(() => pending.promise);
    start();
    await flush();
    const old = publish.mock.calls[0].arguments[0];
    old.end();
    start();
    t.mock.timers.tick(5000);
    await flush();
    assert.equal(publish.mock.callCount(), 2);
    const replacement = publish.mock.calls[1].arguments[0];
    pending[outcome](new Error('late response'));
    await flush();
    assert.equal(report.mock.callCount(), 1);
    assert.equal(replacement.readyState, 'live');
    assert.ok(unpublish.mock.callCount() > 0);
    assert.ok(unpublish.mock.calls.every((call) => call.arguments[0] === old));
  });
});

test('recognizes a stopped track even without an ended event after negotiation', async (t) => {
  const { publish, start } = setup(t);
  publish.mock.mockImplementationOnce(async (audio) => audio.stop());
  start();
  await flush();
  t.mock.timers.tick(5000);
  await flush();
  assert.equal(publish.mock.callCount(), 2);
});

test('backs off after transient errors and cancels retries on disconnect', async (t) => {
  const { capture, start, publisher } = setup(t);
  capture.mock.mockImplementation(async () => { throw new Error('busy'); });
  start();
  await flush();
  t.mock.timers.tick(5000);
  await flush();
  start();
  t.mock.timers.tick(9999);
  assert.equal(capture.mock.callCount(), 2);
  t.mock.timers.tick(1);
  await flush();
  assert.equal(capture.mock.callCount(), 3);
  publisher.setRoom('audio-original:main');
  t.mock.timers.tick(60000);
  assert.equal(capture.mock.callCount(), 3);
});

test('waits for a new input after permission or constraint errors', async (t) => {
  const { capture, start, stop } = setup(t);
  capture.mock.mockImplementationOnce(async () => { throw new DOMException('denied', 'NotAllowedError'); });
  capture.mock.mockImplementationOnce(async () => { throw new DOMException('device', 'OverconstrainedError'); });
  start();
  await flush();
  start();
  t.mock.timers.tick(60000);
  assert.equal(capture.mock.callCount(), 1);
  stop();
  start();
  await flush();
  t.mock.timers.tick(60000);
  assert.equal(capture.mock.callCount(), 2);
});

test('requests a transport only for the active microphone and releases demand on mute', async (t) => {
  const { publisher, capture } = setup(t);
  const changes = [];
  const off = publisher.subscribe(() => changes.push(publisher.getRequestedRoom()));
  const input = track();
  assert.equal(publisher.getRequestedRoom(), undefined);
  publisher.setMicrophone(input, 'group');
  publisher.setMicrophone(input, 'group');
  assert.equal(capture.mock.callCount(), 0);
  input.muted = true;
  input.dispatchEvent(new Event('mute'));
  input.muted = false;
  input.dispatchEvent(new Event('unmute'));
  publisher.setMicrophone();
  off();
  publisher.setMicrophone(input, 'group');
  assert.deepEqual(changes, ['audio-original:group', undefined, 'audio-original:group', undefined]);
});

[
  { deviceId: 'different' }, { echoCancellation: true }, { noiseSuppression: true }, { autoGainControl: true },
].forEach((settings) => {
  test(`discards unexpected ${Object.keys(settings)[0]} without publishing or retrying`, async (t) => {
    const {
      capture, start, publish, report,
    } = setup(t);
    const input = Object.assign(track(), { getSettings: () => settings });
    capture.mock.mockImplementation(async () => ({ getAudioTracks: () => [input] }));
    start();
    await flush();
    assert.equal(input.readyState, 'ended');
    t.mock.timers.tick(60000);
    assert.equal(report.mock.callCount(), 1);
    assert.equal(capture.mock.callCount(), 1);
    assert.equal(publish.mock.callCount(), 0);
  });
});
