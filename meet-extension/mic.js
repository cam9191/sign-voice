// Adds a microphone called "Sign Voice" to Google Meet. It plays what the Sign Voice app says, so Meet needs no
// audio driver on the Mac. Chrome runs this file inside Meet's own page, before Meet's code (see manifest.json).
// Meet asks Chrome which microphones there are, and opens the one you choose: "Sign Voice" is added to that list,
// and opening it gives Meet the voice. Other microphones, and cameras, work as before.
(() => {
'use strict';
const NAME = 'Sign Voice';
// Made up, but always the same, so Meet remembers your choice.
const ID = '7d1c0b5e3f9a4826b7c4d05e91f8a36274bb0c19e85d4f03a6129ce7508b3fd1';
const GROUP = 'c94e2ab7106d4c5f8831e07b5d92fa6413c8be70f25947d1ae306b9d47f1852c';
const media = MediaDevices.prototype, {enumerateDevices, getUserMedia} = media;

const facts = {deviceId: ID, kind: 'audioinput', label: NAME, groupId: GROUP};
// What Chrome says any plain microphone can do, in case Meet reads it.
const getCapabilities = () => ({deviceId: ID, groupId: GROUP, autoGainControl: [true, false], echoCancellation: [true, false], noiseSuppression: [true, false],
  channelCount: {min: 1, max: 1}, latency: {min: 0.01, max: 0.01}, sampleRate: {min: 48000, max: 48000}, sampleSize: {min: 16, max: 16}});
const looks = {...facts, toJSON: () => facts, getCapabilities};
const device = Object.create(InputDeviceInfo.prototype);
for (const [k, value] of Object.entries(looks)) Object.defineProperty(device, k, {value, enumerable: true});

media.enumerateDevices = async function () {
  const list = await enumerateDevices.call(this);
  // Until you allow the microphone, Chrome lists microphones without names. Then ours isn't listed either.
  return list.some((d) => d.kind === 'audioinput' && !d.label) ? list : [...list, device];
};
media.getUserMedia = async function (want) {
  if (!want || !want.audio || !JSON.stringify(want.audio).includes(ID)) return getUserMedia.call(this, want);
  const camera = want.video ? await getUserMedia.call(this, {video: want.video}) : null;
  return new MediaStream([openMic(), ...(camera ? camera.getTracks() : [])]);
};

let sound = null, mic = null;   // where the voice is played, and the microphone it comes out of
const open = new Set();         // the copies of that microphone Meet has open
function openMic() {
  if (!sound) {
    sound = new AudioContext();
    mic = new MediaStreamAudioDestinationNode(sound, {channelCount: 1});
    // Silence between the sentences, as from any microphone. Without it Chrome sends the call nothing at all, and
    // the other side then stretches the start of the next sentence.
    const silence = new ConstantSourceNode(sound, {offset: 0});
    silence.connect(mic);
    silence.start();
    sound.onstatechange = tell;
  }
  sound.resume();
  return dress(mic.stream.getAudioTracks()[0].clone());
}
// Chrome keeps sound off in a page until you click or type there (e.g. Join now).
for (const type of ['pointerdown', 'pointerup', 'keydown']) addEventListener(type, () => sound && sound.resume(), true);

// Makes a copy look like any other microphone: it has a name, and Meet can ask for settings (which change nothing).
function dress(track) {
  const {clone, stop} = track, settings = track.getSettings();
  const parts = {
    label: NAME,
    getSettings: () => ({...settings, deviceId: ID, groupId: GROUP, echoCancellation: false, noiseSuppression: false, autoGainControl: false}),
    getCapabilities,
    applyConstraints: async () => {},
    clone: () => dress(clone.call(track)),
    stop: () => { stop.call(track); open.delete(track); tell(); },
  };
  for (const [k, value] of Object.entries(parts)) Object.defineProperty(track, k, {value});
  open.add(track);
  tell();
  return track;
}

// Copying a whole stream copies its tracks past our own clone().
const {clone: cloneStream} = MediaStream.prototype;
MediaStream.prototype.clone = function () {
  return this.getAudioTracks().some((t) => open.has(t)) ? new MediaStream(this.getTracks().map((t) => t.clone())) : cloneStream.call(this);
};

// content.js, which runs beside the page, passes messages to and from the app. This one: Meet has the microphone
// open and can hear it.
const tell = () => document.dispatchEvent(new CustomEvent('sign-voice-mic', {detail: open.size > 0 && sound.state === 'running'}));

// From the app: a sentence to say (n = its number, wav = a sound file as text), or without wav: stop, up to that one
// (you pressed Stop, or muted).
const playing = new Map();
let until = 0, stopped = 0, before = Promise.resolve();
document.addEventListener('sign-voice-say', (e) => {
  const {n, wav} = e.detail;
  if (!sound) return;
  if (!wav) {
    stopped = Math.max(stopped, n);
    for (const [k, s] of playing) if (k <= n) s.stop();
    until = 0;
    return;
  }
  before = before.then(async () => {
    const buffer = await sound.decodeAudioData(Uint8Array.from(atob(wav), (c) => c.charCodeAt(0)).buffer);
    if (n <= stopped || sound.state !== 'running') return;   // still off: don't say it later, when you join
    const s = new AudioBufferSourceNode(sound, {buffer});
    s.onended = () => playing.delete(n);
    playing.set(n, s);
    s.connect(mic);
    until = Math.max(until, sound.currentTime);   // after the sentence before it
    s.start(until);
    until += buffer.duration;
  }).catch((err) => console.warn('Sign Voice: a sentence could not be played.', err));
});
})();
