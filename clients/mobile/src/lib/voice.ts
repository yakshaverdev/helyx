// Dictation for the composer: record on the phone, then send the audio to
// the transcriber of the server (`voice.transcribe`). The app asks for the
// microphone only at the first tap on the mic.

import { RecordingPresets, requestRecordingPermissionsAsync, setAudioModeAsync, useAudioRecorder, useAudioRecorderState } from "expo-audio";
import { EncodingType, readAsStringAsync } from "expo-file-system";
import { useCallback } from "react";

export interface Voice {
  recording: boolean;
  /** The time of the recording, in ms. */
  ms: number;
  start: () => Promise<boolean>;
  /** Stops and gives the audio as base64 and its MIME type, or null. */
  stop: () => Promise<{ base64: string; mime: string } | null>;
}

export function useVoice(): Voice {
  const recorder = useAudioRecorder(RecordingPresets.HIGH_QUALITY);
  const status = useAudioRecorderState(recorder, 250);

  const start = useCallback(async () => {
    const permission = await requestRecordingPermissionsAsync();
    if (!permission.granted) return false;
    await setAudioModeAsync({ allowsRecording: true, playsInSilentMode: true });
    await recorder.prepareToRecordAsync();
    recorder.record();
    return true;
  }, [recorder]);

  const stop = useCallback(async () => {
    await recorder.stop();
    await setAudioModeAsync({ allowsRecording: false });
    const uri = recorder.uri;
    if (!uri) return null;
    const base64 = await readAsStringAsync(uri, { encoding: EncodingType.Base64 });
    return { base64, mime: "audio/mp4" };
  }, [recorder]);

  return { recording: status.isRecording, ms: status.durationMillis, start, stop };
}
