"""Tests for the web quiz:  python3 web/test_server.py

Includes a comparison with quiz-runner.sh and with the phone version
(static/local.js, run with node): the same answer to the same question must
leave the same progress in the database, and questions come in the same order.
"""
import json
import math
import re
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path

import server

RUNNER = server.ROOT / "quiz-runner.sh"
LOCAL_CLI = Path(__file__).resolve().parent / "local_cli.mjs"
DAY = 86400


def make_db(folder, rows, name="t.db"):
    """rows: (attempts, rights, streak, due as offset from now or 0, interval)"""
    path = Path(folder) / name
    with closing(sqlite3.connect(path)) as con:
        con.executescript("""
            create table items(iid integer primary key, stem text not null, ans1 text, ans2 text, ans3 text, ans4 text);
            create table keys(iid integer not null, key string not null);
            create table stats(iid integer not null, attempts integer not null, rights integer not null,
                streak integer not null, mastered boolean not null, due integer not null default 0,
                interval_days integer not null default 0);
            create table domains(did integer primary key, title text not null);
            create table items_domains(iid integer not null, did integer not null);
            create table explanations(iid integer not null, opt text not null, explanation text not null,
                primary key (iid, opt));
            create table answers(iid integer not null, answered_at integer not null, session integer not null,
                correct integer not null, streak_before integer not null, early integer not null default 0);
            insert into domains values (1, 'Topic'), (2, 'Empty');
            pragma user_version = 3;""")
        now = int(time.time())
        for iid, (attempts, rights, streak, due, interval) in enumerate(rows, 1):
            con.execute("insert into items values (?,?,?,?,?,?)",
                        (iid, f"Q{iid} \\(\\nabla\\times\\vec{{B}}\\) \\boxed", "NO1", "RIGHT", "NO2", "NO3"))
            con.execute("insert into keys values (?, 'b')", (iid,))
            con.execute("insert into items_domains values (?, 1)", (iid,))
            con.execute("insert into stats values (?,?,?,?,?,?,?)",
                        (iid, attempts, rights, streak, streak >= 5, now + due if due else 0, interval))
        con.commit()
    return path


def progress(path, iid=1):
    with closing(sqlite3.connect(path)) as con:
        return (con.execute("select attempts, rights, streak, mastered, due, interval_days from stats "
                            "where iid=?", (iid,)).fetchone(),
                con.execute("select iid, correct, streak_before, early from answers").fetchall())


def answer_in_terminal(path, right, ahead, ordered=False):
    p = subprocess.Popen([RUNNER, "-d", path, "-t", "1", *(["-a"] if ahead else []), *(["-o"] if ordered else [])], text=True,
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                         env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm", "LANG": "en_US.UTF-8"})
    shown, options = "", {}
    while len(options) < 4:
        line = p.stdout.readline()
        if not line:
            break
        shown += line
        m = re.search(r"([a-d])\)\S*\s+(RIGHT|NO\d)", line)
        if m:
            options[m[2]] = m[1]
    p.communicate(f"{options['RIGHT' if right else 'NO1']}\nx\n", timeout=30)
    return shown


class Schedule(unittest.TestCase):
    def test_constants_match_terminal(self):
        text = RUNNER.read_text()
        self.assertEqual(tuple(map(int, re.search(r"^INTERVALS=\((.*?)\)", text, re.M)[1].split())), server.INTERVALS)
        self.assertEqual(int(re.search(r"MASTERED_THRESHOLD=(\d+)", text)[1]), server.MASTERED_THRESHOLD)
        self.assertEqual(int(re.search(r"RELEARN_DELAY=(\d+)", text)[1]), server.RELEARN_DELAY)

    def test_same_progress_as_terminal(self):
        states = [(0, 0, 0, 0, 0), (3, 1, 1, -100, 1), (6, 5, 4, -DAY, 16), (12, 11, 9, -DAY, 365),
                  (4, 3, 2, 3 * DAY, 3), (9, 8, 6, 30 * DAY, 75)]
        cases = [(s, right) for s in states for right in (True, False)]

        def compare(case):
            state, right = case
            with tempfile.TemporaryDirectory() as tmp:
                a, b = make_db(tmp, [state], "a.db"), make_db(tmp, [state], "b.db")
                shown = answer_in_terminal(a, right, ahead=state[3] > 0)
                with closing(server.connect(b)) as con:
                    server.answer(con, 1, "b" if right else "a", 1)
                return case, progress(a), progress(b), shown

        with ThreadPoolExecutor(4) as pool:
            for (state, right), (term, term_log), (web, web_log), shown in pool.map(compare, cases):
                with self.subTest(state=state, right=right):
                    self.assertIn(r"\(\nabla\times\vec{B}\) \boxed", shown)
                    self.assertEqual(term_log, web_log)
                    self.assertEqual(term[:4], web[:4])
                    base = server.INTERVALS[min(state[2] + 1, 8) - 1] if right and state[3] <= 0 else 0
                    if not base:
                        self.assertEqual(term[5], web[5])
                        self.assertLess(abs(term[4] - web[4]), 15)
                        continue
                    for due, days in (term[4:], web[4:]):
                        self.assertLessEqual(abs(days - base), (base + 5) // 10)
                        local = time.localtime(due)
                        self.assertEqual((local.tm_hour, local.tm_min, local.tm_sec), (0, 0, 0))
                        self.assertAlmostEqual(math.ceil((due - time.time()) / DAY), days, delta=1)


class Picking(unittest.TestCase):
    # 1 new, 2 due strong, 3 due weak, 4 not due, 5 lapsed (back in minutes)
    ROWS = [(0, 0, 0, 0, 0), (5, 5, 4, -100, 16), (5, 2, 1, -50, 1), (3, 3, 2, 2 * DAY, 3), (3, 1, 0, 200, 0)]

    def order(self, mode, limit=6):
        with tempfile.TemporaryDirectory() as tmp, closing(server.connect(make_db(tmp, self.ROWS))) as con:
            seen = []
            for _ in range(limit):
                iid, new_round = server.pick(con, 1, mode, seen, (), seen[-1] if seen else 0)
                if not iid or new_round:
                    break
                seen.append(iid)
                if mode == "review":
                    con.execute("update stats set due = due + 1000000000 + strftime('%s','now') where iid = ?", (iid,))
            return seen, new_round

    def test_review(self):
        self.assertEqual(self.order("review"), ([3, 2, 1], False))

    def test_practice_never_ends(self):
        self.assertEqual(self.order("practice"), ([2, 3, 1, 4], True))

    def test_warmup_starts_with_known(self):
        self.assertEqual(self.order("warmup"), ([3, 2, 4, 1], True))

    def test_in_order(self):
        # 12 equal questions come by id in every mode; priority still wins
        rows = [(0, 0, 0, 0, 0)] * 12
        with tempfile.TemporaryDirectory() as tmp:
            path = make_db(tmp, rows)
            with closing(server.connect(path)) as con:
                for mode in server.MODES:
                    seen = []
                    for _ in rows:
                        seen.append(server.pick(con, 1, mode, seen, seen, 0, True)[0])
                    self.assertEqual(seen, list(range(1, 13)), mode)
                self.assertEqual(server.pick(con, 1, "practice", seen, (), 12, True), (1, True))
                con.execute("update stats set attempts = 1, due = 1 where iid in (7, 9)")
                con.commit()
                self.assertEqual(server.pick(con, 1, "review", ordered=True), (7, False))
            self.assertIn("Q7 ", answer_in_terminal(path, True, ahead=False, ordered=True))

    def test_skipped_comes_back_last(self):
        with tempfile.TemporaryDirectory() as tmp, closing(server.connect(make_db(tmp, self.ROWS))) as con:
            self.assertEqual(server.pick(con, 1, "review", (), [3], 3), (2, False))
            self.assertEqual(server.pick(con, 1, "review", (), [3, 2, 1], 1), (3, False))
            self.assertEqual(server.pick(con, 2, "practice"), (None, False))

    def test_single_question(self):
        with tempfile.TemporaryDirectory() as tmp, closing(server.connect(make_db(tmp, self.ROWS[:1]))) as con:
            self.assertEqual(server.pick(con, None, "review", (), [1], 1), (1, False))
            self.assertEqual(server.pick(con, None, "practice", [1], (), 1), (1, True))


def on_phone(path, op, *args):
    out = subprocess.run(["node", LOCAL_CLI, path, op, *(json.dumps(a) for a in args)],
                         capture_output=True, text=True, timeout=60, check=True).stdout
    return json.loads(out)


@unittest.skipUnless(shutil.which("node"), "node is needed to test the phone version")
class Phone(unittest.TestCase):
    def test_constants_match_server(self):
        text = (server.STATIC / "local.js").read_text()
        self.assertEqual(tuple(map(int, re.search(r"INTERVALS = \[(.*?)\]", text)[1].split(","))), server.INTERVALS)
        self.assertEqual(int(re.search(r"MASTERED_THRESHOLD = (\d+)", text)[1]), server.MASTERED_THRESHOLD)
        self.assertEqual(int(re.search(r"RELEARN_DELAY = (\d+)", text)[1]), server.RELEARN_DELAY)
        self.assertEqual(int(re.search(r"SCHEMA_VERSION = (\d+)", text)[1]), server.SCHEMA_VERSION)

    def test_same_progress_as_server(self):
        states = [(0, 0, 0, 0, 0), (3, 1, 1, -100, 1), (6, 5, 4, -DAY, 16), (12, 11, 9, -DAY, 365),
                  (4, 3, 2, 3 * DAY, 3), (9, 8, 6, 30 * DAY, 75)]
        cases = [(s, right) for s in states for right in (True, False)]

        def compare(case):
            state, right = case
            with tempfile.TemporaryDirectory() as tmp:
                a, b = make_db(tmp, [state], "a.db"), make_db(tmp, [state], "b.db")
                phone = on_phone(a, "answer", [1, "b" if right else "a", 1])
                with closing(server.connect(b)) as con:
                    web = server.answer(con, 1, "b" if right else "a", 1)
                return case, progress(a), progress(b), phone, web

        with ThreadPoolExecutor(4) as pool:
            for (state, right), (ph, ph_log), (web, web_log), phone, reply in pool.map(compare, cases):
                with self.subTest(state=state, right=right):
                    self.assertEqual(ph_log, web_log)
                    self.assertEqual(ph[:4], web[:4])
                    for k in ("correct", "key", "attempts", "rights", "streak", "mastered"):
                        self.assertEqual(phone[k], reply[k], k)
                    base = server.INTERVALS[min(state[2] + 1, 8) - 1] if right and state[3] <= 0 else 0
                    if not base:
                        self.assertEqual((ph[5], phone["message"]), (web[5], reply["message"]))
                        self.assertLess(abs(ph[4] - web[4]), 15)
                        continue
                    self.assertLessEqual(abs(ph[5] - base), (base + 5) // 10)
                    local = time.localtime(ph[4])
                    self.assertEqual((local.tm_hour, local.tm_min, local.tm_sec), (0, 0, 0))
                    self.assertAlmostEqual(math.ceil((ph[4] - time.time()) / DAY), ph[5], delta=1)

    def test_same_order_as_server(self):
        rows = Picking.ROWS
        for mode in server.MODES:
            for ordered in (False, True):
                with self.subTest(mode=mode, ordered=ordered), tempfile.TemporaryDirectory() as tmp:
                    path = make_db(tmp, rows)
                    seen, skipped, last = [], [], 0
                    for step in range(7):
                        with closing(server.connect(path)) as con:
                            web = list(server.pick(con, 1, mode, seen, skipped, last, ordered))
                        phone = on_phone(path, "pick", [1, mode, seen, skipped, last, ordered])
                        if web[1] and not ordered:
                            # a new round starts with any question, at random
                            self.assertEqual(phone[1], True)
                            break
                        if not ordered and web[0] != phone[0]:
                            # random tie-break: only check both are equally good
                            priority = {"review": "attempts = 0, streak",
                                        "practice": "due > :t, attempts = 0, due, streak",
                                        "warmup": "attempts = 0, due > :t, streak, due"}[mode]
                            with closing(sqlite3.connect(path)) as con:
                                key = lambda i: con.execute(f"select {priority} from stats where iid = :i",
                                                            {"i": i, "t": int(time.time())}).fetchone()
                                self.assertEqual(key(web[0]), key(phone[0]))
                        else:
                            self.assertEqual(phone, web, step)
                        if not web[0] or web[1]:
                            break
                        (skipped if step == 1 else seen).append(web[0])
                        last = web[0]
                        if mode == "review":
                            with closing(sqlite3.connect(path)) as con:
                                con.execute("update stats set due = due + 1000000000 + strftime('%s','now') where iid = ?", (web[0],))
                                con.commit()

    def test_offline_files(self):
        # sw.js must store every file the app needs, or it breaks offline
        text = (server.STATIC / "sw.js").read_text()
        listed = set(re.findall(r"'([\w./-]+\.\w+)'", text))
        fonts = re.search(r"\.\.\.\[(.*?)\]\s*\.map", text, re.S)[1]
        listed |= {f"vendor/katex/fonts/KaTeX_{f}.woff2" for f in re.findall(r"'([\w-]+)'", fonts)}
        files = {str(p.relative_to(server.STATIC)) for p in server.STATIC.rglob("*")
                 if p.is_file() and p.name not in ("LICENSE", "VERSION", "sw.js", ".DS_Store")}
        self.assertEqual(listed, files)

    def test_keep_progress_on_reload(self):
        with tempfile.TemporaryDirectory() as tmp:
            old = make_db(tmp, [(4, 3, 2, DAY, 3), (1, 1, 1, DAY, 1), (2, 0, 0, 100, 0)], "old.db")
            with closing(sqlite3.connect(old)) as con:
                con.execute("insert into answers values (1, 5, 1, 1, 1, 0)")
                con.execute("insert into answers values (3, 6, 1, 0, 0, 0)")
                con.commit()
            new = make_db(tmp, [(0, 0, 0, 0, 0)] * 4, "new.db")      # question 2 changed, 4 is new
            with closing(sqlite3.connect(new)) as con:
                con.execute("update items set stem = 'changed' where iid = 2")
                con.commit()
            self.assertEqual(on_phone(new, "keep", str(old)), 2)
            with closing(sqlite3.connect(new)) as con:
                stats = con.execute("select iid, attempts, streak from stats order by iid").fetchall()
                self.assertEqual(stats, [(1, 4, 2), (2, 0, 0), (3, 2, 0), (4, 0, 0)])
                self.assertEqual(con.execute("select iid from answers order by iid").fetchall(), [(1,), (3,)])


class Http(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        make_db(cls.tmp.name, [(0, 0, 0, 0, 0)])
        server.Handler.folder = Path(cls.tmp.name)
        cls.httpd = server.ThreadingHTTPServer(("127.0.0.1", 0), server.Handler)
        cls.url = f"http://127.0.0.1:{cls.httpd.server_address[1]}"
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()
        cls.tmp.cleanup()

    def call(self, path, body=None, headers=None):
        req = urllib.request.Request(self.url + path, json.dumps(body).encode() if body else None,
                                     {"Content-Type": "application/json", **(headers or {})})
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.status, r.read()
        except urllib.error.HTTPError as e:
            with e:
                return e.code, e.read()

    def test_requests(self):
        status, body = self.call("/api/library")
        self.assertEqual((status, json.loads(body)["databases"][0]["topics"][0]["new"]), (200, 1))
        ask = {"db": "t", "did": 1, "mode": "review"}
        self.assertNotIn(b'"key"', self.call("/api/next", ask)[1])
        for path, body, headers, expected in [
                ("/", None, {}, 200), ("/../server.py", None, {}, 404), ("/%2e%2e/server.py", None, {}, 404),
                ("/api/library", None, {"Host": "evil.example"}, 403),
                ("/api/next", ask, {"Origin": "https://evil.example"}, 403),
                ("/api/next", ask, {"Content-Type": "text/plain"}, 415),
                ("/api/next", {**ask, "db": "../t"}, {}, 404), ("/api/next", {**ask, "did": "1 or 1"}, {}, 400),
                ("/api/next", {**ask, "seen": ["x"]}, {}, 400),
                ("/api/answer", {"db": "t", "iid": 99, "choice": "a", "session": 1}, {}, 404)]:
            with self.subTest(path=path, body=body, headers=headers):
                self.assertEqual(self.call(path, body, headers)[0], expected)


if __name__ == "__main__":
    unittest.main()
