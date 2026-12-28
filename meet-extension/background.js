// Connects the Google Meet page (content.js) with the Sign Voice app on this Mac (127.0.0.1), and with nothing else.
const ask = (path, body) => fetch('http://127.0.0.1:8766/api/' + path, {
  method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(body),
});

chrome.runtime.onMessage.addListener((m, sender, answer) => {
  const tab = String(sender.tab ? sender.tab.id : 0);
  if (m && m.wait) {   // Meet uses the Sign Voice microphone: wait (up to 20 s) for what it should say
    ask('meet-voice', {tab}).then((r) => (r.ok ? r.json() : null)).then((out) => answer(out && out.say), () => answer(null));
    return true;   // the answer comes later
  }
  if (!m || !['muted', 'unmuted', 'none'].includes(m.state)) return;
  ask('meet', {state: m.state, mic: !!m.mic, tab}).catch(() => {});
});
