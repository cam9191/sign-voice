// Runs beside Google Meet's page (only on meet.google.com). Reads Meet's microphone button, so Sign Voice pauses
// while you're muted, and passes the voice from the Sign Voice app to the "Sign Voice" microphone (mic.js).
'use strict';

// ---------- the mute button ----------
let micButton = null;
function findMicButton() {
  if (micButton && micButton.isConnected) return micButton;
  micButton = null;
  for (const b of document.querySelectorAll('button[aria-label], [role="button"][aria-label]')) {
    const label = b.getAttribute('aria-label').toLowerCase();
    if (b.hasAttribute('data-is-muted') && label.includes('microphone')) return (micButton = b);
    if (/^turn (on|off) microphone/.test(label)) return (micButton = b);
  }
  return null;
}

function micState() {
  const b = findMicButton();
  if (!b) return 'none';   // not in a meeting
  const flag = b.getAttribute('data-is-muted');
  if (flag === 'true') return 'muted';
  if (flag === 'false') return 'unmuted';
  const label = (b.getAttribute('aria-label') || '').toLowerCase();
  return label.startsWith('turn on microphone') ? 'muted' : label.startsWith('turn off microphone') ? 'unmuted' : 'none';
}

// To background.js, and its answer. Once the extension was updated or removed this fails for good: then this old
// copy stops, until the Meet page is reloaded.
const send = async (m) => chrome.runtime.sendMessage(m);
const gone = () => !(chrome.runtime && chrome.runtime.id);

let inUse = false;   // Meet hears the Sign Voice microphone
let last = '', lastSent = 0;
// Sent on every change, and every 3 s so Sign Voice knows the Meet tab is still open.
function report(state, mic = inUse) {
  if (state + mic === last && Date.now() - lastSent <= 3000) return;
  last = state + mic; lastSent = Date.now();
  send({state, mic}).catch(() => {});
}
const timer = setInterval(() => (gone() ? clearInterval(timer) : report(micState())), 500);
addEventListener('pagehide', () => report('none', false));

// ---------- the voice ----------
// While Meet has the Sign Voice microphone open: wait for the next sentence from the app, pass it on, wait again.
let waiting = false;
document.addEventListener('sign-voice-mic', async (e) => {
  inUse = e.detail;
  report(micState());
  if (waiting) return;
  waiting = true;
  while (inUse && !gone()) {
    const said = await send({wait: true}).catch(() => null);
    for (const detail of said || []) document.dispatchEvent(new CustomEvent('sign-voice-say', {detail}));
    if (!said) await new Promise((r) => setTimeout(r, 2000));   // Sign Voice isn't open
  }
  waiting = false;
});
