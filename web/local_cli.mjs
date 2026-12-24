// Runs the phone version (static/local.js) on a database file, for
// web/test_server.py:
//   node local_cli.mjs <db> pick '[did, mode, seen, skipped, last, ordered]'
//   node local_cli.mjs <db> answer '[iid, choice, session]'     (saves the file)
//   node local_cli.mjs <db> keep '"old.db"'    (load db as a new copy of old.db, keeping progress; saves db)
import { readFileSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { answer, createBackend, pick } from './static/local.js';

const here = dirname(fileURLToPath(import.meta.url));
const vendor = join(here, 'static', 'vendor', 'sqljs');
const initSqlJs = createRequire(import.meta.url)(join(vendor, 'sql-wasm.js'));
const SQL = await initSqlJs({ locateFile: f => join(vendor, f) });

const [path, op, json] = process.argv.slice(2);
const arg = JSON.parse(json);
if (op === 'keep') {
  // a backend holding old.db as "x", then load path's bytes as a new copy of "x"
  const saved = {};
  const storage = { load: async () => [{ name: 'x', bytes: readFileSync(arg) }],
                    save: async (name, bytes) => { saved[name] = bytes; }, remove: async () => {} };
  const backend = await createBackend(SQL, storage);
  const kept = await backend.add('x', readFileSync(path), true);
  writeFileSync(path, saved.x);
  console.log(JSON.stringify(kept));
} else {
  const db = new SQL.Database(readFileSync(path));
  const args = arg;
  if (op === 'pick') console.log(JSON.stringify(pick(db, ...args)));
  else if (op === 'answer') {
    console.log(JSON.stringify(answer(db, ...args)));
    writeFileSync(path, db.export());
  } else throw new Error(`unknown op ${op}`);
}
