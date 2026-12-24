import { isRtl, reflow, render, unescape } from './text.js';

const app = document.getElementById('app');
const help = document.getElementById('help');
const LETTERS = 'abcd';
const MASTERED_THRESHOLD = 5;
const MODES = {
  review: { key: 'r', name: 'Review', about: 'Questions that are due, then new ones.' },
  warmup: { key: 'w', name: 'Warm-up', about: 'A short timed session, starting with what you know.' },
  practice: { key: 'p', name: 'Practice', about: 'No limits. Early correct answers don’t change the schedule.' },
};
const MINUTES = [5, 7, 10];
// Served by quiz web on this computer, the app asks the server. Anywhere else
// (the phone version, or ?local) it runs on databases kept in the browser.
const LOCAL = new URLSearchParams(location.search).has('local')
  || !['localhost', '127.0.0.1'].includes(location.hostname);
let backend = null;

// ----- helpers -----

function h(tag, props = {}, ...children) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) {
    if (k === 'class') el.className = v;
    else if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
    else if (v === true) el.setAttribute(k, '');
    else if (v !== false && v != null) el.setAttribute(k, v);
  }
  el.append(...children.filter(c => c != null && c !== false));
  return el;
}

async function api(path, body) {
  if (LOCAL) {
    if (!backend) {
      try { backend = await (await import('./local.js')).browserBackend(); } catch (e) {
        throw new Error(`The quiz couldn’t start on this device (${e.message}).`);
      }
    }
    return backend.api(path, body);
  }
  let res;
  try {
    res = await fetch(`/api/${path}`, body && {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body),
    });
  } catch {
    throw new Error('Can’t reach the quiz server. Is quiz-web.sh still running?');
  }
  const data = await res.json();
  if (!res.ok) throw new Error(data.error);
  return data;
}

const store = {
  get(key, fallback) {
    try { return JSON.parse(localStorage.getItem(key)) ?? fallback; } catch { return fallback; }
  },
  set(key, value) { try { localStorage.setItem(key, JSON.stringify(value)); } catch { /* private mode */ } },
};

function show(...nodes) {
  app.replaceChildren(...nodes);
  window.scrollTo(0, 0);
}

function showError(error, retry) {
  view = { keys: { Enter: retry } };
  show(h('main', { class: 'center' },
    h('p', { role: 'alert' }, error.message),
    h('button', { class: 'primary', onclick: retry }, 'Try again')));
}

const button = (label, key, onclick, cls = 'quiet') =>
  h('button', { class: cls, onclick }, label, key && h('kbd', {}, key));

// the current screen: { keys: { key: action } }
let view = { keys: {} };

document.addEventListener('keydown', e => {
  if (e.ctrlKey || e.metaKey || e.altKey || help.open) return;
  const key = e.key.length === 1 ? e.key.toLowerCase() : e.key;
  const pressing = e.target.closest?.('button') && (key === 'Enter' || key === ' ');
  if (e.repeat && !key.startsWith('Arrow')) { if (pressing) e.preventDefault(); return; }
  if (pressing) return;         // let the focused button handle it
  let action = view.keys[key];
  if (key === '?') action = () => help.showModal();
  if (!action) return;
  e.preventDefault();
  action();
});

// ----- home -----

const choice = store.get('choice', { db: null, did: null, mode: 'review', minutes: 5, ordered: false });

async function home() {
  let databases;
  try { ({ databases } = await api('library')); } catch (e) { return showError(e, home); }
  if (!databases.length) {
    if (LOCAL) return welcome();
    return showError(new Error('No quiz databases found in databases/.'), home);
  }
  drawHome(databases);
}

// ----- databases on the phone -----

function welcome() {
  view = { keys: { Enter: loadDatabase } };
  show(h('main', { class: 'center' },
    h('h1', {}, 'Quiz'),
    h('p', {}, 'Load a quiz database to start: pick a .db file, for example from iCloud Drive. It stays on this device, and so does your progress.'),
    h('div', { class: 'actions' }, button('Load database', null, loadDatabase, 'primary'))));
}

// ask with buttons; resolves to the chosen value, or null when dismissed
function ask(title, text, choices) {
  return new Promise(resolve => {
    const dialog = h('dialog', { class: 'ask' }, h('h2', {}, title), h('p', {}, text),
      h('div', { class: 'actions' }, ...choices.map(([label, value], i) =>
        h('button', { class: i ? 'quiet' : 'primary', onclick: () => { dialog.close(); resolve(value); } }, label))));
    dialog.addEventListener('close', () => { dialog.remove(); resolve(null); });
    document.body.append(dialog);
    dialog.showModal();
  });
}

function loadDatabase() {
  const input = h('input', { type: 'file', hidden: true });
  input.addEventListener('change', async () => {
    const file = input.files[0];
    input.remove();
    if (!file) return;
    const name = file.name.replace(/\.(db|sqlite3?)$/i, '');
    let keep = false;
    if (backend.has(name)) {
      keep = await ask(`Replace ${name}?`, 'You already have this database here. Keep your progress for the questions that are in both copies?',
        [['Keep my progress', true], ['Start fresh', false], ['Cancel', null]]);
      if (keep === null) return;
    }
    try {
      const kept = await backend.add(name, new Uint8Array(await file.arrayBuffer()), keep);
      Object.assign(choice, { db: name, did: null });
      store.set('choice', choice);
      if (keep) await ask(`${name} updated`, `Kept your progress for ${kept} question${kept === 1 ? '' : 's'}.`, [['OK', true]]);
    } catch (e) {
      await ask('Couldn’t load it', e.message, [['OK', true]]);
    }
    home();
  });
  document.body.append(input);
  input.click();
}

function drawHome(databases) {
  const db = databases.find(d => d.name === choice.db) ?? databases.find(d => d.topics.length) ?? databases[0];
  choice.db = db.name;
  const sum = k => db.topics.reduce((n, t) => n + t[k], 0);
  const topics = db.topics.length > 1
    ? [{ did: null, title: 'All topics', due: sum('due'), new: sum('new') }, ...db.topics]
    : db.topics;
  if (!topics.some(t => t.did === choice.did)) choice.did = topics[0]?.did ?? null;

  const change = patch => { Object.assign(choice, patch); store.set('choice', choice); drawHome(databases); };
  const move = step => {
    const i = topics.findIndex(t => t.did === choice.did);
    change({ did: topics[Math.min(Math.max(i + step, 0), topics.length - 1)].did });
  };
  const turn = step => {
    const i = databases.indexOf(db);
    change({ db: databases[(i + step + databases.length) % databases.length].name, did: null });
  };
  const start = did => {
    if (did !== undefined) change({ did });
    if (topics.length) startSession(db.name, topics.find(t => t.did === choice.did));
  };

  view = { keys: {
    ArrowDown: () => topics.length && move(1), ArrowUp: () => topics.length && move(-1),
    ArrowRight: () => turn(1), ArrowLeft: () => turn(-1), Enter: () => start(),
    o: () => change({ ordered: !choice.ordered }),
    ...Object.fromEntries(Object.entries(MODES).map(([mode, m]) => [m.key, () => change({ mode })])),
  } };

  show(h('main', { class: 'home' },
    h('nav', { class: 'subjects', 'aria-label': 'Subjects' }, ...databases.map(d =>
      h('button', { 'aria-pressed': String(d === db), onclick: () => change({ db: d.name, did: null }) }, d.name))),
    h('div', { class: 'modes', role: 'group', 'aria-label': 'Mode' }, ...Object.entries(MODES).map(([mode, m]) =>
      h('button', { 'aria-pressed': String(mode === choice.mode), onclick: () => change({ mode }) }, m.name))),
    h('p', { class: 'about' }, MODES[choice.mode].about),
    h('div', { class: 'settings' },
      h('span', { class: 'choices', role: 'group', 'aria-label': 'Question order' },
        ...[[false, 'Random'], [true, 'In order']].map(([ordered, name]) =>
          h('button', { 'aria-pressed': String(ordered === Boolean(choice.ordered)), onclick: () => change({ ordered }) }, name))),
      choice.mode === 'warmup' && h('span', { class: 'choices', role: 'group', 'aria-label': 'Length' }, ...MINUTES.map(n =>
        h('button', { 'aria-pressed': String(n === choice.minutes), onclick: () => change({ minutes: n }) }, `${n} min`)))),
    topics.length
      ? h('ul', { class: 'topics' }, ...topics.map(t => h('li', {},
          h('button', { 'aria-current': t.did === choice.did && 'true', onclick: () => start(t.did) },
            h('span', { class: 'title', dir: 'auto' }, t.title),
            h('span', { class: 'numbers' },
              t.due > 0 && h('b', {}, `${t.due} due`), t.new > 0 && h('span', {}, `${t.new} new`),
              !t.due && !t.new && h('span', {}, 'up to date'))))))
      : h('p', { class: 'about' }, db.error ?? (db.ready ? 'No questions here yet.'
          : LOCAL ? 'This database is from an older version. Run quiz migrate on it, then load it again.'
          : `This database is from an older version. Run: quiz migrate ${db.name}`)),
    h('footer', {}, button('Start', '↵', () => start(), 'primary'),
      LOCAL ? button('Load database', null, loadDatabase) : button('Keys', '?', () => help.showModal()))));
  document.querySelector('[aria-current]')?.scrollIntoView({ block: 'nearest' });
}

// ----- session -----

let session = null;

function startSession(db, topic) {
  const { mode, minutes, ordered } = choice;
  session = {
    db, topic, mode, ordered: Boolean(ordered), id: Math.floor(Date.now() / 1000), started: Date.now(),
    limit: mode === 'warmup' ? minutes * 60000 : 0, seen: [], skipped: [], last: 0,
    answered: 0, correct: 0, mastered: 0, skips: 0, run: 0, best: 0,
  };
  next();
}

const timeUp = () => session.limit && Date.now() - session.started >= session.limit;

async function next() {
  view = { keys: {} };          // ignore keys while loading
  if (timeUp()) return finish('Time’s up.');
  const s = session;
  let data;
  try {
    data = await api('next', { db: s.db, did: s.topic.did, mode: s.mode, seen: s.seen, skipped: s.skipped, last: s.last, ordered: s.ordered });
  } catch (e) { return showError(e, next); }
  if (data.new_round) { s.seen = []; s.skipped = []; }
  if (!data.question) {
    return finish(data.next_review ? `Nothing due right now. Next review ${data.next_review}.` : 'Nothing to review.');
  }
  drawQuestion(data.question, data.counts);
}

function drawQuestion(q, counts) {
  const s = session;
  const texts = [q.stem, ...q.options.map(o => o.text)].map(t => unescape(String(t ?? '')));
  const options = q.options.map((o, i) => {
    const el = h('button', { class: 'option', onclick: () => answer(o.id) },
      h('span', { class: 'letter' }, LETTERS[i].toUpperCase()),
      h('span', { class: 'body' }, render(h('span', { class: 'prose', dir: 'auto' }), texts[i + 1], { fullSize: true })));
    return { ...o, el };
  });
  const feedback = h('div', { class: 'feedback', dir: 'ltr', 'aria-live': 'polite' });
  const actions = h('div', { class: 'actions' }, button('Skip', 's', skip), button('End', 'q', () => finish()));

  show(
    s.limit ? h('div', { class: 'timer', role: 'timer', 'aria-label': 'Time used' }, h('i')) : '',
    h('header', {}, h('span', { dir: 'auto' }, q.topic),
      s.mode !== 'review' && h('span', { class: 'mode' }, MODES[s.mode].name),
      s.ordered && h('span', { class: 'mode' }, 'In order'),
      h('span', { class: 'numbers' }, h('span', {}, `${counts.due} due`), h('span', {}, `${counts.new} new`))),
    h('main', { class: 'study' },
      h('article', { class: 'card', dir: isRtl(texts[0]) ? 'rtl' : 'ltr' },
        render(h('h1', { class: 'prose' }), texts[0].trimEnd()),
        h('div', { class: 'options' }, ...options.map(o => o.el)), feedback),
      actions));
  drawTimer();

  view = { keys: { s: skip, q: () => finish() } };
  options.forEach((o, i) => {
    view.keys[LETTERS[i]] = view.keys[i + 1] = () => answer(o.id);
  });

  let busy = false;

  function skip() {
    if (busy) return;
    busy = true;
    s.skips++;
    s.skipped.push(q.iid);
    s.last = q.iid;
    next();
  }

  async function answer(id) {
    if (busy) return;
    busy = true;
    let r;
    try {
      r = await api('answer', { db: s.db, iid: q.iid, choice: id, session: s.id });
    } catch (e) {
      busy = false;
      feedback.replaceChildren(h('p', { class: 'wrong', role: 'alert' }, `${e.message} Your answer wasn’t saved.`));
      return;
    }
    s.last = q.iid;
    s.answered++;
    if (r.correct) {
      s.correct++;
      s.best = Math.max(s.best, ++s.run);
      s.seen.push(q.iid);
    } else s.run = 0;
    if (r.mastered) s.mastered++;
    if (session !== s) return;    // ended while the answer was being saved

    for (const o of options) {
      o.el.disabled = true;
      o.el.classList.add(o.id === r.key ? 'right' : o.id === id ? 'wrong' : 'other');
      if (r.explanations[o.id]) {
        const text = reflow(r.explanations[o.id]);
        o.el.querySelector('.body').append(render(h('span', { class: 'explanation', dir: 'auto' }), text));
      }
    }
    feedback.replaceChildren(
      h('strong', { class: r.correct ? 'right' : 'wrong' }, r.correct ? '✓ Correct' : '✗ Wrong'),
      h('span', { class: 'streak', role: 'img', 'aria-label': `Streak ${r.streak}` },
        ...Array.from({ length: MASTERED_THRESHOLD }, (_, i) => h('i', { class: i < r.streak ? 'on' : '' }))),
      h('span', {}, r.mastered && h('b', {}, '★ Mastered. '), r.message));

    const card = document.querySelector('.card');
    const explained = Object.keys(r.explanations).length > 0;
    const toggle = button('Explanations', 'e', explain);
    const reveal = on => {
      card.classList.toggle('explained', on);
      toggle.setAttribute('aria-pressed', String(on));
    };
    function explain() {
      const on = !card.classList.contains('explained');
      store.set('explain', on);
      reveal(on);
    }
    if (explained) reveal(store.get('explain', false));
    const nextButton = button('Next', '↵', next, 'primary');
    actions.replaceChildren(nextButton, ...(explained ? [toggle] : []), button('End', 'q', () => finish()));
    nextButton.focus({ preventScroll: true });
    view = { keys: { Enter: next, ' ': next, q: () => finish(), ...(explained && { e: explain }) } };
  }
}

function drawTimer() {
  const bar = document.querySelector('.timer i');
  if (bar && session) bar.style.width = `${Math.min(100, (Date.now() - session.started) / session.limit * 100)}%`;
}
setInterval(drawTimer, 1000);

function finish(reason) {
  const s = session;
  session = null;
  if (!s.answered && !s.skips && !reason) return home();
  const secs = Math.round((Date.now() - s.started) / 1000);
  const again = () => startSession(s.db, s.topic);
  const practice = () => { choice.mode = 'practice'; store.set('choice', choice); again(); };
  const dry = s.mode === 'review' && reason;
  const stats = [
    ['Answered', s.answered], ['Correct', s.answered ? `${s.correct} (${Math.round(s.correct / s.answered * 100)}%)` : 0],
    ['Wrong', s.answered - s.correct], ['Skipped', s.skips], ['Mastered', s.mastered], ['Best run', s.best],
    ['Time', `${Math.floor(secs / 60)}m ${secs % 60}s`],
  ];
  view = { keys: { Enter: home, q: home, ...(dry ? { p: practice } : { a: again }) } };
  show(h('main', { class: 'center' },
    h('h1', {}, reason ?? 'Session summary'),
    s.answered + s.skips > 0 && h('dl', { class: 'summary' }, ...stats.flatMap(([k, v]) => [h('dt', {}, k), h('dd', {}, String(v))])),
    h('div', { class: 'actions' }, button('Topics', '↵', home, 'primary'),
      dry ? button('Practice anyway', 'p', practice) : button('Again', 'a', again))));
}

// the phone version works offline once it has been opened
if (LOCAL && 'serviceWorker' in navigator) navigator.serviceWorker.register('sw.js').catch(() => {});

home();
