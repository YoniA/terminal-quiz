#!/usr/bin/env python3
"""Local web front end for the quiz databases (run it with `quiz web`).

Uses the same databases, schema and scheduling rules as quiz-runner.sh, so a
question can be answered in either one. If you change the scheduling here,
change it there too; web/test_server.py checks that the two agree.
"""
import argparse
import os
import json
import mimetypes
import random
import sqlite3
import sys
import threading
import time
import webbrowser
from contextlib import closing
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parent.parent
STATIC = Path(__file__).resolve().parent / "static"

# keep in sync with quiz-runner.sh
MASTERED_THRESHOLD = 5
INTERVALS = (1, 3, 7, 16, 35, 75, 160, 365)
RELEARN_DELAY = 300

SCHEMA_VERSION = 3          # see utils/migrate.sh
MODES = ("review", "warmup", "practice")
MAX_BODY = 1_000_000


class ApiError(Exception):
    def __init__(self, message, status=400):
        super().__init__(message)
        self.status = status


def connect(path):
    # mode=rw: never create a database by accident
    con = sqlite3.connect(f"{path.resolve().as_uri()}?mode=rw", uri=True,
                          timeout=10, isolation_level=None)
    con.row_factory = sqlite3.Row
    return con


def now():
    return int(time.time())


# ----- reading -----

def library(folder):
    databases = []
    for path in sorted(folder.glob("*.db")):
        entry = {"name": path.stem, "ready": False, "topics": []}
        try:
            with closing(connect(path)) as con:
                is_quiz = con.execute("select count(*) from sqlite_master where type='table' "
                                      "and name in ('items', 'domains', 'stats')").fetchone()[0] == 3
                if not is_quiz:
                    continue
                version = con.execute("pragma user_version").fetchone()[0]
                if version >= SCHEMA_VERSION:
                    entry["ready"] = True
                    entry["topics"] = [dict(r) for r in con.execute(
                        """select did, title, count(*) as total,
                                  sum(attempts > 0 and due <= :now) as due,
                                  sum(attempts = 0) as new,
                                  sum(mastered) as mastered
                           from domains natural join items_domains natural join stats
                           group by did order by did""", {"now": now()})]
        except sqlite3.Error as e:
            entry["error"] = str(e)
        databases.append(entry)
    return databases


def id_list(values):
    """Ids are inlined in SQL (there can be thousands), so force them to int."""
    return ",".join(str(int(v)) for v in values) or "0"


def topic_filter(did):
    if did is None:
        return "iid in (select iid from items_domains)"
    return f"iid in (select iid from items_domains where did = {int(did)})"


def pick(con, did, mode, seen=(), skipped=(), last=0, ordered=False):
    """Id of the next question and whether a new round starts; (None, False)
    if there is nothing to ask. Review and practice follow pick_question() in
    quiz-runner.sh without and with -a; ordered is its -o: questions of equal
    priority come by id instead of randomly."""
    tiebreak = "iid" if ordered else "random()"
    topic, t = topic_filter(did), now()
    unseen = f"iid not in ({id_list(seen)}) and (due <= {t} or interval_days > 0)"
    if mode == "review":
        # due reviews first (weakest first), then new questions
        where, order = f"due <= {t}", f"attempts = 0, streak, {tiebreak}"
    elif mode == "practice":
        # due reviews, new questions, then the ones due soonest
        where, order = unseen, f"due > {t}, attempts = 0, due, streak, {tiebreak}"
    else:
        # warm-up: known material first; new questions only when it runs out
        where, order = unseen, f"attempts = 0, due > {t}, streak, due, {tiebreak}"

    def first(condition, order):
        row = con.execute(f"select iid from stats where {topic} and {condition} "
                          f"order by {order} limit 1").fetchone()
        return row and row[0]

    # skipped questions wait until nothing else is left
    for avoid in ((*skipped, last), (last,)) if skipped else ((last,),):
        iid = first(f"{where} and iid not in ({id_list(avoid)})", order)
        if iid:
            return iid, False
    if mode == "review":
        # a skipped question may be the only one left
        return first(where, order), False
    # practice and warm-up don't run dry: start another round
    iid = first(f"iid <> {int(last)}", tiebreak) or first("1", tiebreak)
    return iid, iid is not None


def normalize_key(key):
    key = str(key).strip().lower()
    return {"1": "a", "2": "b", "3": "c", "4": "d"}.get(key, key)


def question(con, iid):
    item = con.execute("select * from items where iid = ?", (iid,)).fetchone()
    options = [{"id": o, "text": item[f"ans{i}"]} for i, o in enumerate("abcd", 1)]
    random.shuffle(options)
    topic = con.execute("select title from domains natural join items_domains "
                        "where iid = ? limit 1", (iid,)).fetchone()
    return {"iid": iid, "stem": item["stem"], "options": options,
            "topic": topic["title"] if topic else ""}


def counts(con, did):
    r = con.execute(f"""select coalesce(sum(attempts > 0 and due <= {now()}), 0),
                               coalesce(sum(attempts = 0), 0)
                        from stats where {topic_filter(did)}""").fetchone()
    return {"due": r[0], "new": r[1]}


def next_question(con, did, mode, seen, skipped, last, ordered):
    iid, new_round = pick(con, did, mode, seen, skipped, last, ordered)
    result = {"question": question(con, iid) if iid else None,
              "new_round": new_round, "counts": counts(con, did)}
    if not iid:
        due = con.execute(f"select min(due) from stats where {topic_filter(did)}").fetchone()[0]
        result["next_review"] = describe_due(con, due) if due else None
    return result


def describe_days(days):
    return "tomorrow" if days == 1 else f"in {days} days"


def describe_due(con, when):
    secs, days = con.execute(
        "select ? - strftime('%s','now'), cast(julianday(date(?,'unixepoch','localtime')) "
        "- julianday(date('now','localtime')) as integer)", (when, when)).fetchone()
    if days >= 1:
        return describe_days(days)
    if secs < 60:
        return "in under a minute"
    if secs < 3600:
        minutes = (secs + 59) // 60
        return f"in {minutes} minute{'s' if minutes != 1 else ''}"
    hours = (secs + 1800) // 3600
    return f"in {hours} hour{'s' if hours != 1 else ''}"


# ----- answering (update_stats in quiz-runner.sh) -----

def answer(con, iid, choice, session):
    con.execute("begin immediate")
    try:
        result = _answer(con, iid, choice, session)
        con.execute("commit")
        return result
    except BaseException:
        con.execute("rollback")
        raise


def _answer(con, iid, choice, session):
    st = con.execute("select * from stats where iid = ?", (iid,)).fetchone()
    key = con.execute("select key from keys where iid = ?", (iid,)).fetchone()
    if not st or not key:
        raise ApiError("This question no longer exists.", 404)
    key = normalize_key(key["key"])
    correct = choice == key
    t = now()
    # answering before the due date is not a review
    early = st["due"] > t
    attempts, rights, streak = st["attempts"] + 1, st["rights"], st["streak"]
    interval, due = st["interval_days"], st["due"]
    newly_mastered = False

    if correct:
        rights += 1
        if early:
            message = "Answered early, so its schedule is unchanged."
        else:
            streak += 1
            interval = INTERVALS[min(streak, len(INTERVALS)) - 1]
            fuzz = (interval + 5) // 10     # ~10%, so reviews don't bunch up
            interval += random.randint(-fuzz, fuzz)
            due = con.execute("select cast(strftime('%s','now','localtime','start of day',"
                              "?,'utc') as integer)", (f"+{interval} days",)).fetchone()[0]
            message = f"Next review: {describe_days(interval)}."
            newly_mastered = streak == MASTERED_THRESHOLD
    else:
        streak, interval, due = 0, 0, t + RELEARN_DELAY
        message = "It will come back in a few minutes."

    con.execute("update stats set attempts=?, rights=?, streak=?, mastered=?, interval_days=?, "
                "due=? where iid=?", (attempts, rights, streak,
                                      int(streak >= MASTERED_THRESHOLD), interval, due, iid))
    con.execute("insert into answers (iid, answered_at, session, correct, streak_before, early) "
                "values (?,?,?,?,?,?)", (iid, t, session, int(correct), st["streak"], int(early)))
    explanations = {r["opt"]: r["explanation"] for r in con.execute(
        "select opt, explanation from explanations where iid = ?", (iid,)) if r["explanation"]}
    return {"correct": correct, "key": key, "explanations": explanations,
            "attempts": attempts, "rights": rights, "streak": streak,
            "mastered": newly_mastered, "message": message}


# ----- http -----

class Handler(BaseHTTPRequestHandler):
    folder = Path.cwd()
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send(self, status, body, content_type):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; "
                         "frame-ancestors 'none'")
        self.end_headers()
        self.wfile.write(body)

    def send_json(self, data, status=200):
        self.send(status, json.dumps(data, ensure_ascii=False).encode(), "application/json; charset=utf-8")

    def local(self):
        """Reject requests that other websites make through the browser."""
        port = self.server.server_address[1]
        hosts = {f"127.0.0.1:{port}", f"localhost:{port}"}
        origin = self.headers.get("Origin")
        return (self.headers.get("Host") in hosts
                and (origin is None or urlsplit(origin).netloc in hosts))

    def respond(self, action):
        try:
            if not self.local():
                raise ApiError("Forbidden", 403)
            self.send_json(action())
        except ApiError as e:
            self.close_connection = True
            self.send_json({"error": str(e)}, e.status)
        except (KeyError, TypeError, ValueError) as e:
            self.close_connection = True
            self.send_json({"error": f"Bad request: {e}"}, 400)
        except sqlite3.Error as e:
            self.close_connection = True
            self.send_json({"error": f"Database error: {e}"}, 500)

    def do_GET(self):
        path = unquote(urlsplit(self.path).path)
        if path == "/api/library":
            return self.respond(lambda: {"databases": library(self.folder)})
        file = (STATIC / ("index.html" if path == "/" else path.lstrip("/"))).resolve()
        if not self.local() or STATIC not in file.parents or not file.is_file():
            return self.send(404, b"Not found", "text/plain")
        kind = "font/woff2" if file.suffix == ".woff2" else mimetypes.guess_type(file.name)[0]
        if kind and (kind.startswith("text/") or kind.endswith("javascript")):
            kind += "; charset=utf-8"
        self.send(200, file.read_bytes(), kind or "application/octet-stream")

    def do_POST(self):
        self.respond(lambda: self.post(urlsplit(self.path).path))

    def post(self, path):
        if self.headers.get_content_type() != "application/json":
            raise ApiError("Expected JSON", 415)
        length = int(self.headers.get("Content-Length", 0))
        if not 0 < length <= MAX_BODY:
            raise ApiError("Bad request size", 413)
        body = json.loads(self.rfile.read(length))
        paths = {p.stem: p for p in self.folder.glob("*.db")}
        if body["db"] not in paths:
            raise ApiError("No such database", 404)
        with closing(connect(paths[body["db"]])) as con:
            if con.execute("pragma user_version").fetchone()[0] < SCHEMA_VERSION:
                raise ApiError("This database needs utils/migrate.sh first.")
            if path == "/api/next":
                if body["mode"] not in MODES:
                    raise ApiError("Unknown mode")
                return next_question(con, body.get("did"), body["mode"], body.get("seen", ()),
                                     body.get("skipped", ()), int(body.get("last", 0)),
                                     body.get("ordered") is True)
            if path == "/api/answer":
                if body["choice"] not in ("a", "b", "c", "d"):
                    raise ApiError("Unknown choice")
                return answer(con, int(body["iid"]), body["choice"], int(body["session"]))
        raise ApiError("Not found", 404)


def main():
    ap = argparse.ArgumentParser(prog="quiz web", description="Study the quiz databases in the browser.")
    ap.add_argument("-p", "--port", type=int, default=8420)
    ap.add_argument("-n", "--no-browser", action="store_true", help="don't open the browser")
    ap.add_argument("-d", "--databases", type=Path,
                    default=Path(os.environ.get("QUIZ_DB_DIR") or "."),
                    help="folder with the .db files (default: $QUIZ_DB_DIR, else the current folder)")
    args = ap.parse_args()
    if not args.databases.is_dir():
        sys.exit(f"error: folder '{args.databases}' not found")
    Handler.folder = args.databases
    try:
        server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    except OSError as e:
        sys.exit(f"error: can't use port {args.port} ({e.strerror}); try another one with -p")
    server.daemon_threads = True
    url = f"http://localhost:{server.server_address[1]}/"
    print(f"Quiz running at {url}  (Ctrl-C to stop)", flush=True)
    if not args.no_browser:
        threading.Timer(0.3, webbrowser.open, (url,)).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print()


if __name__ == "__main__":
    main()
