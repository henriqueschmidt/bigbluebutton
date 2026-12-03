type AudioModeUpdate = { room: string; trackSid: string; mode: string };

export default function createAudioModeSubmitter(
  submit: (update: AudioModeUpdate) => Promise<boolean>,
  onError: (error: unknown, update: AudioModeUpdate) => void,
) {
  let submittedKey: string | undefined;
  let inFlight: { key: string; completion: Promise<void> } | undefined;
  let pending: { key: string; update: AudioModeUpdate } | undefined;

  function submitLatest(update: AudioModeUpdate): Promise<void> {
    const key = JSON.stringify([update.room, update.trackSid, update.mode]);
    if (inFlight) {
      // Keep the latest waiting capture while the active request completes.
      if ((pending?.key ?? inFlight.key) !== key) pending = { key, update };
      return inFlight.completion;
    }
    if (submittedKey === key) return Promise.resolve();

    const completion = Promise.resolve()
      .then(async () => {
        if (await submit(update)) submittedKey = key;
      })
      .catch((error: unknown) => onError(error, update))
      .finally(() => {
        inFlight = undefined;
        const next = pending;
        pending = undefined;
        return next && submitLatest(next.update);
      });
    inFlight = { key, completion };
    return completion;
  }

  return submitLatest;
}
