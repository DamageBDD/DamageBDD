// Pure helpers shared by the admin and public mobile setup pages.
export function validTopic(topic) {
  return typeof topic === 'string' && /^[-_A-Za-z0-9]{1,64}$/.test(topic) &&
    !['v1', 'docs', 'file', 'app'].includes(topic);
}
export function serverURL(raw) {
  if (typeof raw !== 'string' || raw.length > 512 || /[\s\\]/.test(raw) || /[^\x21-\x7e]/.test(raw)) {
    throw new Error('Enter a clean HTTPS server URL ending in /ntfy.');
  }
  const u = new URL(raw);
  const local = ['localhost', '127.0.0.1', '[::1]'].includes(u.hostname);
  if (!u.hostname || u.username || u.password || u.search || u.hash || u.pathname !== '/ntfy' ||
      (u.protocol !== 'https:' && !(u.protocol === 'http:' && local))) {
    throw new Error('Use https://YOUR_HOST/ntfy without credentials, query parameters or a trailing slash.');
  }
  return u;
}
export function connection(base, topic) {
  const u = serverURL(base);
  if (!validTopic(topic)) throw new Error('Choose a valid notification topic.');
  const server = `${u.origin}/ntfy`;
  // Android DetailActivity rejects >1 path segment in ntfy:// links.
  // A camera-readable HTTPS setup page preserves the /ntfy mount instead.
  const setup = `${server}/v1/connect#${new URLSearchParams({topic})}`;
  return {server, topic, topicURL: `${server}/${topic}`, setupURL: setup};
}
export function fromSetupURL(raw) {
  const u = new URL(raw);
  if (u.pathname !== '/ntfy/v1/connect' || u.search || u.username || u.password) {
    throw new Error('Invalid notification setup URL.');
  }
  const p = new URLSearchParams(u.hash.slice(1));
  if ([...p.keys()].length !== 1 || !p.has('topic')) throw new Error('The setup link must contain only a topic.');
  return connection(`${u.origin}/ntfy`, p.get('topic'));
}
export function topicList(raw, allowEmpty = true) {
  const values = raw.split(/[\s,]+/).filter(Boolean);
  if ((!allowEmpty && values.length === 0) || values.length > 64 || !values.every(validTopic)) {
    throw new Error('Enter up to 64 valid topics separated by commas or newlines.');
  }
  return [...new Set(values)];
}
export function accountTopics(raw) {
  const rows = raw.split(/\r?\n/).map(s => s.trim()).filter(Boolean);
  const seen = new Set();
  return rows.map(line => {
    const cut = line.lastIndexOf('=');
    const account = line.slice(0, cut).trim(), topic = line.slice(cut + 1).trim();
    if (cut < 1 || !account || !validTopic(topic) || seen.has(account)) {
      throw new Error('Use one unique account = topic mapping per line.');
    }
    seen.add(account);
    return {account, topic};
  });
}
