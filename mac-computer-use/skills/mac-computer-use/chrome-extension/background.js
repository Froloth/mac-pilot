// mac-cu Chrome extension: runs "engine": "extension" via native host com.kakao.mac_cu and chrome.debugger.
const HOST = 'com.kakao.mac_cu', IDLE_MS = 5 * 60 * 1000, NAV = {back: 'goBack', forward: 'goForward', reload: 'reload'};
const CDP_METHODS = new Set(['Runtime.evaluate', 'Page.captureScreenshot', 'Network.getResponseBody',
  'Network.getCookies', 'Input.dispatchMouseEvent', 'Input.dispatchKeyEvent', 'Input.insertText']);
let port = null, current = null, lastUsed = 0;
const attached = new Set(), canceled = new Set(), logs = new Map();

let profileID;
function profile() {
  return profileID ??= chrome.storage.local.get('profile').then(async ({profile}) => {
    if (profile) return profile;
    const id = crypto.randomUUID();
    await chrome.storage.local.set({profile: id});
    return id;
  }).catch(error => { profileID = null; throw error; });
}

function connect() {
  if (port) return;
  const host = port = chrome.runtime.connectNative(HOST);
  host.onMessage.addListener(async ({id, method, params}) => {
    lastUsed = Date.now();
    let reply;
    try { reply = {id, result: (await run(method, params || {})) ?? null}; }
    catch (e) { reply = {id, error: String(e?.message ?? e)}; }
    if (port === host) host.postMessage(reply);
  });
  host.onDisconnect.addListener(() => { void chrome.runtime.lastError; if (port === host) port = null; });
}
chrome.alarms.create('mac-cu', {periodInMinutes: 1});
chrome.alarms.onAlarm.addListener(() => {
  connect();
  if (attached.size && Date.now() - lastUsed > IDLE_MS) {
    for (const tabId of attached) chrome.debugger.detach({tabId}).catch(() => {});
    attached.clear();
  }
});
connect();

async function currentTab() {
  if (current != null) {
    try { return await chrome.tabs.get(current); }
    catch { throw new Error('The selected tab disappeared. Use tabs, open, or select_tab.'); }
  }
  const [tab] = await chrome.tabs.query({active: true, lastFocusedWindow: true});
  if (!tab) throw new Error('Chrome has no open tab. Use the open action.');
  return (current = tab.id), tab;
}
async function debuggedTab() {
  const tabId = (await currentTab()).id;
  if (canceled.has(tabId)) {
    throw new Error('The user stopped mac-cu in this tab (Cancel on the debugging bar). Do not try again in this tab; tell the user.');
  }
  if (!attached.has(tabId)) {
    await chrome.debugger.attach({tabId}, '1.3');
    attached.add(tabId); logs.set(tabId, {requests: new Map(), console: []});
    for (const d of ['Network', 'Runtime', 'Page']) await chrome.debugger.sendCommand({tabId}, d + '.enable');
  }
  return tabId;
}
chrome.debugger.onDetach.addListener(({tabId}, reason) => {
  attached.delete(tabId);
  if (reason === 'canceled_by_user') canceled.add(tabId);
});
chrome.debugger.onEvent.addListener(({tabId}, method, p) => {
  const log = logs.get(tabId); if (!log) return;
  const req = log.requests.get(p.requestId);
  if (method === 'Network.requestWillBeSent') {
    log.requests.set(p.requestId, {id: p.requestId, method: p.request.method, url: p.request.url, type: p.type || ''});
    if (log.requests.size > 500) log.requests.delete(log.requests.keys().next().value);
  } else if (method === 'Network.responseReceived' && req) Object.assign(req, {status: p.response.status, mime: p.response.mimeType});
  else if (method === 'Network.loadingFailed' && req) req.failed = p.errorText;
  else if (method === 'Runtime.consoleAPICalled') log.console.push(p.type + ': ' + (p.args || []).map(a => String(a.value ?? a.description ?? a.type)).join(' '));
  else if (method === 'Runtime.exceptionThrown') log.console.push('exception: ' + (p.exceptionDetails.exception?.description ?? p.exceptionDetails.text));
  if (log.console.length > 300) log.console.splice(0, log.console.length - 300);
});

async function run(method, p) {
  if (NAV[method]) return chrome.tabs[NAV[method]]((await currentTab()).id);
  switch (method) {
    case 'profile': return profile();
    case 'tabs': {
      const shown = (await currentTab().catch(() => null))?.id;
      return (await chrome.tabs.query({})).map(t => ({id: t.id, window: t.windowId, active: t.active, current: t.id === shown, title: t.title, url: t.url}));
    }
    case 'open': {
      const tab = await chrome.tabs.create({url: p.url}).catch(async () => (await chrome.windows.create({url: p.url, focused: false})).tabs[0]);
      return (current = tab.id);
    }
    case 'navigate': return void await chrome.tabs.update((await currentTab()).id, {url: p.url});
    case 'select': current = (await chrome.tabs.update(Number(p.tab), {active: true})).id; return null;
    case 'close': return void await chrome.tabs.remove(Number(p.tab));
    case 'cdp':
      if (!CDP_METHODS.has(p.method)) throw new Error('mac-cu does not run the protocol command ' + p.method + ' in the user\'s Chrome.');
      return chrome.debugger.sendCommand({tabId: await debuggedTab()}, p.method, p.params || {});
    case 'log': { const log = logs.get(await debuggedTab()); return {requests: [...log.requests.values()], console: log.console}; }
    default: throw new Error('Unknown command ' + method);
  }
}
