import assert from 'node:assert/strict';
import { test } from 'node:test';
// Node requires the extension for native TypeScript imports.
// eslint-disable-next-line import/extensions
import createAudioModeSubmitter from '../imports/api/audio/client/bridge/audio-mode-submitter.ts';

const update = (mode) => ({ room: 'room', trackSid: 'track', mode });

test('submits only the latest waiting change after the active request finishes', async () => {
  const sent = [];
  const first = Promise.withResolvers();
  const submit = createAudioModeSubmitter((request) => {
    sent.push(request.mode);
    return sent.length === 1 ? first.promise : Promise.resolve(true);
  }, assert.fail);

  const active = submit(update('standard'));
  await Promise.resolve();
  submit(update('advanced'));
  const latest = submit(update('original'));
  assert.deepEqual(sent, ['standard']);
  first.resolve(true);
  await Promise.all([active, latest]);
  assert.deepEqual(sent, ['standard', 'original']);
});

test('deduplicates a return to the active mode once it is acknowledged', async () => {
  const sent = [];
  const acknowledge = Promise.withResolvers();
  const submit = createAudioModeSubmitter((request) => {
    sent.push(request.mode);
    return acknowledge.promise;
  }, assert.fail);

  const active = submit(update('standard'));
  submit(update('advanced'));
  submit(update('standard'));
  acknowledge.resolve(true);
  await active;

  await submit(update('standard'));
  assert.deepEqual(sent, ['standard']);
});

test('continues after rejection and retries a mode without an acknowledgement', async () => {
  const sent = [];
  const errors = [];
  const error = new Error('submit failed');
  const submit = createAudioModeSubmitter(async (request) => {
    sent.push(request.mode);
    if (sent.length === 1) throw error;
    return sent.length !== 2;
  }, (failure, request) => errors.push([failure, request.mode]));

  const active = submit(update('standard'));
  submit(update('advanced'));
  await active;
  await submit(update('advanced'));
  await submit(update('advanced'));

  assert.deepEqual(errors, [[error, 'standard']]);
  assert.deepEqual(sent, ['standard', 'advanced', 'advanced']);
});

test('treats the same mode on a different track or room as a new capture', async () => {
  const sent = [];
  const submit = createAudioModeSubmitter(async (request) => {
    sent.push(request);
    return true;
  }, assert.fail);

  const first = update('standard');
  const second = { ...first, trackSid: 'new-track' };
  const third = { ...second, room: 'breakout' };
  await submit(first);
  await submit(second);
  await submit(third);
  assert.deepEqual(sent, [first, second, third]);
});
