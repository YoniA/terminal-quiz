// Phone version of web/server.py: the same library, question picking and
// answering, run in the browser on databases kept on the device (sql.js).
//
// Keep in sync with server.py and quiz-runner.sh (INTERVALS, MASTERED_THRESHOLD,
// RELEARN_DELAY, the picking order). web/test_server.py runs this file with
// node and checks that it leaves the same progress as the other two.

export const MASTERED_THRESHOLD = 5;
export const INTERVALS = [1, 3, 7, 16, 35, 75, 160, 365];
export const RELEARN_DELAY = 300;
export const SCHEMA_VERSION = 3;
const MODES = ['review', 'warmup', 'practice'];
const DAY_MS = 86400000;

const now = () => Math.floor(Date.now() / 1000);

// ----- sql helpers -----

function all(db, sql, params = []) {
  const st = db.prepare(sql);
  try {
    if (params.length) st.bind(params);
    const rows = [];
    while (st.step()) rows.push(st.getAsObject());
    return rows;
  } finally {
    st.free();
  }
}
const get = (db, sql, params) => all(db, sql, params)[0];

function transaction(db, work) {
  db.exec('begin immediate');
  try {
    const result = work();
    db.exec('commit');
    return result;
  } catch (e) {
    db.exec('rollback');
    throw e;
  }
}

// ids are inlined in SQL (there can be thousands), so force them to integers
const int = v => {
  const n = Number(v);
  if (!Number.isInteger(n)) throw new Error(`Bad request: ${v} is not an id`);
  return n;
};
const idList = values => Array.from(values ?? [], int).join(',') || '0';
const topicFilter = did => did == null
  ? 'iid in (select iid from items_domains)'
  : `iid in (select iid from items_domains where did = ${int(did)})`;

// ----- dates (local time, like the terminal quiz) -----

function startOfDay(seconds, plusDays = 0) {
  const d = new Date(seconds * 1000);
  d.setHours(0, 0, 0, 0);
  d.setDate(d.getDate() + plusDays);
  return Math.floor(d.getTime() / 1000);
}
const calendarDays = when => Math.round((startOfDay(when) - startOfDay(now())) * 1000 / DAY_MS);
const describeDays = days => (days === 1 ? 'tomorrow' : `in ${days} days`);

function describeDue(when) {
  const secs = when - now(), days = calendarDays(when);
  if (days >= 1) return describeDays(days);
  if (secs < 60) return 'in under a minute';
  if (secs < 3600) {
    const minutes = Math.floor((secs + 59) / 60);
    return `in ${minutes} minute${minutes !== 1 ? 's' : ''}`;
  }
  const hours = Math.floor((secs + 1800) / 3600);
  return `in ${hours} hour${hours !== 1 ? 's' : ''}`;
}

// ----- reading -----

function isQuiz(db) {
  return get(db, `select count(*) as n from sqlite_master where type='table'
                  and name in ('items', 'domains', 'stats')`).n === 3;
}
const version = db => get(db, 'pragma user_version').user_version;

function libraryEntry(name, db) {
  const entry = { name, ready: false, topics: [] };
  try {
    if (version(db) >= SCHEMA_VERSION) {
      entry.ready = true;
      entry.topics = all(db, `select did, title, count(*) as total,
                                     sum(attempts > 0 and due <= ?) as due,
                                     sum(attempts = 0) as new,
                                     sum(mastered) as mastered
                              from domains natural join items_domains natural join stats
                              group by did order by did`, [now()]);
    }
  } catch (e) {
    entry.error = e.message;
  }
  return entry;
}

/** Id of the next question and whether a new round starts; [null, false] if
 * there is nothing to ask. Same rules as pick() in server.py. */
export function pick(db, did, mode, seen = [], skipped = [], last = 0, ordered = false) {
  const tiebreak = ordered ? 'iid' : 'random()';
  const topic = topicFilter(did), t = now();
  const unseen = `iid not in (${idList(seen)}) and (due <= ${t} or interval_days > 0)`;
  let where, order;
  if (mode === 'review') {
    [where, order] = [`due <= ${t}`, `attempts = 0, streak, ${tiebreak}`];
  } else if (mode === 'practice') {
    [where, order] = [unseen, `due > ${t}, attempts = 0, due, streak, ${tiebreak}`];
  } else {
    [where, order] = [unseen, `attempts = 0, due > ${t}, streak, due, ${tiebreak}`];
  }
  const first = (condition, order) =>
    get(db, `select iid from stats where ${topic} and ${condition} order by ${order} limit 1`)?.iid ?? null;

  // skipped questions wait until nothing else is left
  const tries = skipped.length ? [[...skipped, last], [last]] : [[last]];
  for (const avoid of tries) {
    const iid = first(`${where} and iid not in (${idList(avoid)})`, order);
    if (iid) return [iid, false];
  }
  if (mode === 'review') return [first(where, order), false];
  // practice and warm-up don't run dry: start another round
  const iid = first(`iid <> ${int(last)}`, tiebreak) ?? first('1', tiebreak);
  return [iid, iid !== null];
}

const normalizeKey = key => {
  const k = String(key).trim().toLowerCase();
  return { 1: 'a', 2: 'b', 3: 'c', 4: 'd' }[k] ?? k;
};

function shuffle(list) {
  for (let i = list.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    [list[i], list[j]] = [list[j], list[i]];
  }
  return list;
}

function question(db, iid) {
  const item = get(db, 'select * from items where iid = ?', [iid]);
  const options = shuffle(['a', 'b', 'c', 'd'].map((id, i) => ({ id, text: item[`ans${i + 1}`] })));
  const topic = get(db, 'select title from domains natural join items_domains where iid = ? limit 1', [iid]);
  return { iid, stem: item.stem, options, topic: topic ? topic.title : '' };
}

function counts(db, did) {
  const r = get(db, `select coalesce(sum(attempts > 0 and due <= ${now()}), 0) as due,
                            coalesce(sum(attempts = 0), 0) as new
                     from stats where ${topicFilter(did)}`);
  return { due: r.due, new: r.new };
}

function nextQuestion(db, { did = null, mode, seen = [], skipped = [], last = 0, ordered = false }) {
  if (!MODES.includes(mode)) throw new Error('Unknown mode');
  const [iid, newRound] = pick(db, did, mode, seen, skipped, int(last), ordered === true);
  const result = { question: iid ? question(db, iid) : null, new_round: newRound, counts: counts(db, did) };
  if (!iid) {
    const due = get(db, `select min(due) as due from stats where ${topicFilter(did)}`).due;
    result.next_review = due ? describeDue(due) : null;
  }
  return result;
}

// ----- answering (update_stats in quiz-runner.sh, answer() in server.py) -----

export function answer(db, iid, choice, session) {
  if (!['a', 'b', 'c', 'd'].includes(choice)) throw new Error('Unknown choice');
  return transaction(db, () => {
    const st = get(db, 'select * from stats where iid = ?', [iid]);
    const keyRow = get(db, 'select key from keys where iid = ?', [iid]);
    if (!st || !keyRow) throw new Error('This question no longer exists.');
    const key = normalizeKey(keyRow.key);
    const correct = choice === key;
    const t = now();
    // answering before the due date is not a review
    const early = st.due > t;
    let { attempts, rights, streak, interval_days: interval, due } = st;
    attempts += 1;
    let newlyMastered = false, message;

    if (correct) {
      rights += 1;
      if (early) {
        message = 'Answered early, so its schedule is unchanged.';
      } else {
        streak += 1;
        interval = INTERVALS[Math.min(streak, INTERVALS.length) - 1];
        const fuzz = Math.floor((interval + 5) / 10);   // ~10%, so reviews don't bunch up
        interval += Math.floor(Math.random() * (2 * fuzz + 1)) - fuzz;
        due = startOfDay(t, interval);
        message = `Next review: ${describeDays(interval)}.`;
        newlyMastered = streak === MASTERED_THRESHOLD;
      }
    } else {
      [streak, interval, due] = [0, 0, t + RELEARN_DELAY];
      message = 'It will come back in a few minutes.';
    }

    db.run('update stats set attempts=?, rights=?, streak=?, mastered=?, interval_days=?, due=? where iid=?',
      [attempts, rights, streak, streak >= MASTERED_THRESHOLD ? 1 : 0, interval, due, iid]);
    db.run('insert into answers (iid, answered_at, session, correct, streak_before, early) values (?,?,?,?,?,?)',
      [iid, t, int(session), correct ? 1 : 0, st.streak, early ? 1 : 0]);
    const explanations = {};
    for (const r of all(db, 'select opt, explanation from explanations where iid = ?', [iid])) {
      if (r.explanation) explanations[r.opt] = r.explanation;
    }
    return { correct, key, explanations, attempts, rights, streak, mastered: newlyMastered, message };
  });
}

// ----- loading a new copy of a database -----

/** Copy progress from old to fresh for questions in both (same id and stem). */
function keepProgress(old, fresh) {
  const kept = all(old, 'select s.*, i.stem from stats s join items i using (iid)');
  const oldStems = new Map(kept.map(k => [k.iid, k.stem]));
  const sameIds = new Set(all(fresh, 'select iid, stem from items')
    .filter(r => oldStems.get(r.iid) === r.stem).map(r => r.iid));
  transaction(fresh, () => {
    for (const s of kept) {
      if (!sameIds.has(s.iid)) continue;
      fresh.run('update stats set attempts=?, rights=?, streak=?, mastered=?, due=?, interval_days=? where iid=?',
        [s.attempts, s.rights, s.streak, s.mastered, s.due, s.interval_days, s.iid]);
    }
    // the phone's answer history replaces the copy's, for the questions kept
    const ids = idList(sameIds);
    fresh.run(`delete from answers where iid in (${ids})`);
    for (const a of all(old, `select * from answers where iid in (${ids})`)) {
      fresh.run('insert into answers (iid, answered_at, session, correct, streak_before, early) values (?,?,?,?,?,?)',
        [a.iid, a.answered_at, a.session, a.correct, a.streak_before, a.early]);
    }
  });
  return sameIds.size;
}

// ----- the backend the app talks to -----

/** storage: { load() -> [{name, bytes}], save(name, bytes), remove(name) } */
export async function createBackend(SQL, storage) {
  const dbs = new Map();
  for (const { name, bytes } of await storage.load()) {
    try { dbs.set(name, new SQL.Database(bytes)); } catch { /* unreadable: skip it */ }
  }
  const find = name => {
    const db = dbs.get(name);
    if (!db) throw new Error('No such database');
    if (version(db) < SCHEMA_VERSION) throw new Error('This database needs quiz migrate first.');
    return db;
  };

  return {
    has: name => dbs.has(name),

    async api(path, body) {
      if (path === 'library') {
        const names = [...dbs.keys()].sort();
        return { databases: names.map(n => libraryEntry(n, dbs.get(n))) };
      }
      const db = find(body.db);
      if (path === 'next') return nextQuestion(db, body);
      if (path === 'answer') {
        const result = answer(db, int(body.iid), body.choice, body.session);
        await storage.save(body.db, db.export());
        return result;
      }
      throw new Error('Not found');
    },

    /** Add or replace a database; returns how many questions kept their progress. */
    async add(name, bytes, keep) {
      let fresh;
      try {
        fresh = new SQL.Database(bytes);
        if (!isQuiz(fresh)) throw new Error();
      } catch {
        fresh?.close();
        throw new Error('That file isn’t a quiz database.');
      }
      if (version(fresh) < SCHEMA_VERSION) {
        fresh.close();
        throw new Error('That database is from an older version. Run quiz migrate on it, then load it again.');
      }
      const old = dbs.get(name);
      const kept = keep && old ? keepProgress(old, fresh) : 0;
      await storage.save(name, fresh.export());
      old?.close();
      dbs.set(name, fresh);
      return kept;
    },

    async remove(name) {
      dbs.get(name)?.close();
      dbs.delete(name);
      await storage.remove(name);
    },
  };
}

// ----- in the browser -----

function idbStorage() {
  const open = new Promise((resolve, reject) => {
    const req = indexedDB.open('quiz', 1);
    req.onupgradeneeded = () => req.result.createObjectStore('databases', { keyPath: 'name' });
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
  const run = (mode, work) => open.then(idb => new Promise((resolve, reject) => {
    const tx = idb.transaction('databases', mode);
    const req = work(tx.objectStore('databases'));
    tx.oncomplete = () => resolve(req.result);
    tx.onerror = () => reject(tx.error);
  }));
  return {
    load: () => run('readonly', s => s.getAll()),
    save: (name, bytes) => run('readwrite', s => s.put({ name, bytes })),
    remove: name => run('readwrite', s => s.delete(name)),
  };
}

function loadScript(src) {
  return new Promise((resolve, reject) => {
    const el = document.createElement('script');
    el.src = src;
    el.onload = resolve;
    el.onerror = () => reject(new Error(`Couldn’t load ${src}`));
    document.head.append(el);
  });
}

export async function browserBackend() {
  await loadScript('vendor/sqljs/sql-wasm.js');
  const SQL = await globalThis.initSqlJs({ locateFile: f => `vendor/sqljs/${f}` });
  // ask the browser not to clear the databases when space runs low
  navigator.storage?.persist?.().catch(() => {});
  return createBackend(SQL, idbStorage());
}
