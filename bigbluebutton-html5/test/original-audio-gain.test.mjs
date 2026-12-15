import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { compileFunction } from 'node:vm';
import ts from 'typescript';

// Load the same bridge as the browser with local stand-ins for its /imports
// modules. Each test gets its own device and meeting, including during retries.
const bridge = new URL('../imports/api/audio/client/bridge/service.js', import.meta.url);
const source = readFileSync(bridge, 'utf8');
const { outputText } = ts.transpileModule(source, {
  fileName: 'service.js',
  compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, esModuleInterop: true,
  },
});
const load = compileFunction(outputText, ['exports', 'require', 'navigator', 'window']);
const filters = Object.freeze({
  echoCancellation: true, noiseSuppression: true, autoGainControl: true,
});
const meeting = {
  audioBridge: 'livekit', recordingPolicies: { record: true, recordOriginalAudio: true },
};

function setup(data, { mobile = false, advanced = false, failures = 0 } = {}) {
  const attempts = [];
  const mediaDevices = {
    getSupportedConstraints: () => filters,
    getUserMedia: async ({ audio }) => {
      attempts.push(audio);
      if (attempts.length <= failures) throw new DOMException('Unsupported', 'OverconstrainedError');
      return { getAudioTracks: () => [] };
    },
  };
  const modules = {
    '/imports/ui/core/singletons/meetingStaticData': { hasData: () => !!data, getMeetingData: () => data },
    '/imports/utils/deviceInfo': { isMobile: mobile },
    '/imports/ui/services/settings': {
      getSettingsSingletonInstance: () => ({ audio: { processingMode: advanced ? 'advanced' : 'standard' } }),
      hasPersistedChange: () => true,
    },
    '/imports/ui/services/settings/enums': { SETTINGS: { AUDIO: 'audio' } },
    '/imports/startup/client/logger': { debug() {}, warn() {}, error() {} },
    '/imports/utils/media-stream-utils': { getMediaStreamLogData() {}, registerWasmDeviceId() {} },
    '/imports/ui/components/audio/audio-processor/service': {
      isWasmProcessorSupported: () => advanced,
      loadWasmProcessorFiles() {},
      getProviderForcedMicrophoneConstraints: () => ({ noiseSuppression: false }),
      getWasmProcessorDefaultIntensity: () => 50,
      createWasmProcessorStream: (stream) => stream,
      adoptWasmProcessor() {},
      setWasmProcessorEnabled() {},
    },
  };
  const audio = { microphoneConstraints: filters, audioWasmProcessing: { enabled: advanced } };
  const service = {};
  const meetingClientSettings = { public: { media: { audio } } };
  load(service, (id) => modules[id], { mediaDevices }, { meetingClientSettings });
  return { ...service, attempts };
}

test('paired capture overrides only gain and keeps the exact device and saved preferences', async () => {
  const service = setup(meeting);
  const deviceId = { exact: 'usb' };
  const expected = { ...filters, autoGainControl: false, deviceId };
  assert.deepEqual(service.getAudioConstraints({ deviceId: 'usb' }), expected);
  await service.doGUM({ audio: { ...filters, deviceId } });
  assert.deepEqual(service.attempts, [expected]);
  assert.deepEqual(service.getConstraintsForMode('standard'), filters);
});

test('device retries preserve the recording gain policy and forced WASM constraints', async () => {
  const service = setup(meeting, { advanced: true, failures: 3 });
  await service.doGUM({ audio: { deviceId: { exact: 'usb' } } }, { retryOnFailure: true });
  const audio = { echoCancellation: true, noiseSuppression: false, autoGainControl: false };
  assert.deepEqual(service.attempts, [
    { ...audio, deviceId: { exact: 'usb' } },
    { ...audio, deviceId: { ideal: 'usb' } },
    audio,
    { noiseSuppression: false, autoGainControl: false },
  ]);
});

test('other meetings, mobile devices and early previews retain their gain settings', async () => {
  const cases = [
    null, { ...meeting, recordingPolicies: null },
    { ...meeting, recordingPolicies: { record: true } },
    { ...meeting, recordingPolicies: { record: true, recordOriginalAudio: false } },
    { ...meeting, recordingPolicies: { record: false, recordOriginalAudio: true } },
    { ...meeting, audioBridge: 'freeswitch' },
  ];
  await Promise.all(cases.map(async (data) => {
    const service = setup(data);
    assert.deepEqual(service.getAudioConstraints(), filters);
    await service.doGUM({ audio: true });
    assert.deepEqual(service.attempts, [true]);
  }));
  assert.deepEqual(setup(meeting, { mobile: true }).getAudioConstraints(), filters);
});
