# About

A collection of shell scripts that display random questions in terminal.

Upon invocation, the runner script queries a custom `sqlite` database for a random question, displays it and gives the user feedback.
The user can choose to continue, and get another question, or to exit the program.

After every response, some basic statistics are displayed and saved to the database.

When a certain question is answered correctly a consecutive number of times, it is considered mastered and won't be selected again for display.


![demo gif](demo.gif)

# Prerequisites

* `sqlite3`
* `python3` (only for the browser quiz; standard library only)


# Getting started

1. clone this repo to your machine
2. put the `quiz` command on your PATH: `ln -s "$PWD/quiz" ~/.local/bin/quiz` (any folder on PATH works)
3. add some questions to the database (see how below)
4. run `quiz`

This should display a question in the terminal. `quiz help` lists all commands.

Your databases don't have to live in this repo. Keep them anywhere (e.g. a separate content repo) and either pass their path, or point `QUIZ_DB_DIR` at their folder and use their names:

```sh
export QUIZ_DB_DIR=~/notes/databases
quiz -d frontier -t 7      # $QUIZ_DB_DIR/frontier.db, topic 7
quiz progress frontier
```


# Synopsis

```
quiz [-d database] [-t topic_id] [-o] [-a]   study in the terminal
quiz web [-p port] [-n] [-d folder]           study in the browser
quiz phone database...                        copy databases to iCloud Drive for the phone
quiz progress [database]                      progress across sessions
quiz topics [database]                        list topics and their ids
quiz import [--check] database file           import questions from a text file
quiz migrate database...                      upgrade databases to the current schema
quiz reset database                           reset all study progress
quiz export [database]                        export questions to questions.out.txt
quiz dump [database]                          dump questions to a text file
quiz template [-e] [count]                    print a blank question template
```

Studying in the terminal:

* `-d` - a database path, or a name found in `$QUIZ_DB_DIR` (`.db` optional). Defaults to `quiz.db`. A database that doesn't exist is an error, never created.
* `-t` - the topic id (see `quiz topics`).
* `-o` - among questions with the same priority, ask them in order of creation instead of randomly.
* `-a` - practice ahead: also ask questions that aren't due yet (see [Spaced repetition](#spaced-repetition)).

`quiz` runs `quiz-runner.sh` and the scripts in `utils/`, which can also be run directly.

You can supply any database, given that it is structured exactly as described in [DB table description](#db-table-description).


# Browser quiz

`quiz web` starts a local web server (http://localhost:8420) and opens the quiz in your browser. It renders LaTeX math (`\( \)` and `\[ \]`) and chemistry with KaTeX, which is bundled, so it works offline.

It serves every database in `$QUIZ_DB_DIR`, else in the current folder (`-d folder` to choose another), and shares their questions, schedule and progress with the terminal quiz: a question answered in one is scheduled in the other. Options: `-p port`, `-n` to not open the browser. It only listens on localhost.

Tests (including a check that all front ends schedule the same way): `python3 -B web/test_server.py`. The phone version's tests need `node`.


# Phone

The browser quiz also runs entirely on a phone, offline, with no server and no Mac involved. The app is a static web page (published with GitHub Pages); your databases never leave your devices.

On the Mac, copy the databases you want to iCloud Drive (to `iCloud Drive/Quiz/`):

```sh
quiz phone frontier science
```

On the iPhone, once:

1. open the app's address in Safari, tap Share, then **Add to Home Screen**;
2. open it from the home screen and tap **Load database**, then pick a file from iCloud Drive → Quiz.

From then on it works like the browser quiz: the same modes, explanations, math and scheduling. Progress is saved on the phone after every answer.

* **New questions**: run `quiz phone <db>` again, then **Load database** on the phone and pick the file. Choose **Keep my progress** to keep streaks for the questions in both copies (same id and question text), or **Start fresh**.
* **Progress stays on the phone.** It's never written back to the Mac or to iCloud; your own databases remain the real copies.
* **Use it from the home screen icon.** iOS clears the data of websites not visited for 7 days, but not of home screen apps.
* **Updates** to the app reach the phone in the background: they apply from the next launch or the one after.

How it works: on any address other than `localhost`, the page runs `web/static/local.js`, a port of the server's logic, on SQLite compiled to WebAssembly ([sql.js](https://github.com/sql-js/sql.js), bundled). Databases are kept in the browser's storage (IndexedDB) and `sw.js` keeps the app available offline. To try it on the Mac: `cd web/static && python3 -m http.server`, then open http://localhost:8000/?local.


# DB table description

The default databse, `quiz.db`, is created according to the following schemas:

```sql
CREATE TABLE items(iid integer primary key, stem text not null, ans1 text, ans2 text, ans3 text, ans4 text);
CREATE TABLE keys(iid integer not null, key string not null, foreign key (iid) references items (iid));
CREATE TABLE stats(iid integer not null, attempts integer not null, rights integer not null, streak integer not null, mastered boolean not null, due integer not null default 0, interval_days integer not null default 0, foreign key (iid) references items (iid));
CREATE TABLE domains(did integer primary key, title text not null);
CREATE TABLE items_domains(iid integer not null, did integer not null, foreign key (iid) references items (iid), foreign key (did) references domains (did));
CREATE TABLE answers(iid integer not null, answered_at integer not null, session integer not null, correct integer not null, streak_before integer not null, early integer not null default 0, foreign key (iid) references items (iid));
CREATE TABLE explanations(iid integer not null, opt text not null check (opt in ('a','b','c','d')), explanation text not null, primary key (iid, opt), foreign key (iid) references items (iid));
```

The `explanations` table is added by `utils/migrate.sh` (see [Migrating databases](#migrating-databases)). Databases without it keep working; they just show no explanations.

These tables are outlined bellow:

### items
* `iid` - item id
* `stem` - the question body, without the answer options
* `ans1` - answer option 1
* `ans2` - answer option 2
* `ans3` - answer option 3
* `ans4` - answer option 4

### keys
* `iid` - item id
* `key` - correct answer index (a|b|c|d)

### stats
* `iid` - item id
* `attemts` - total number of answer attempts
* `rights` - total number of correct answers
* `streak` - number of consecutive correct answers. incremented by 1 upon correct answer; set to 0 otherwise.
* `mastered` - 1 when `streak` has reached `MASTERED_THRESHOLD` (5, in `quiz-runner.sh`). See [Spaced repetition](#spaced-repetition).
* `due` - when the question is next due, as unix time (0 = due now). Added by schema v2.
* `interval_days` - the interval that set `due` (0 for new questions and for wrong answers). Added by schema v2.

## domains
* `did` - domain id
* `title` - domain name

### items_domains
* `iid` - item id
* `did` - domain id

### explanations
* `iid` - item id
* `opt` - the answer option this explanation belongs to (a|b|c|d, as stored in `items`, before shuffling)
* `explanation` - why that option is correct or incorrect. May span multiple lines.

Explanations are optional per option: a question may have explanations for all, some or none of its options.


# Ending a session

At the answer prompt, type `X` (capital) to quit; lowercase `x` still deletes the question. Whenever the quiz exits (`X`, the exit key after a question, Ctrl-C, or no questions left), it prints a short session summary:

```
  Session summary

  Answered: 12   Correct: 9 (75%)   Wrong: 3
  Skipped: 2   Mastered: 1   Best run: 5   Time: 8m 32s
```

*Best run* is the longest run of consecutive correct answers in the session. Nothing is printed if no question was answered or skipped.


# Explanations

Explanations are shown only on request. After you answer, the quiz says whether you were right (and, if not, which answer is correct). Press `e` to see the explanations for all options; the correct option's letter is shown in green and your choice, if wrong, in red.

`e` is offered only when the question has explanations. Questions without explanations look exactly as before.


# Migrating databases

Run the migration once on every database you use (it is safe to run again; databases that are already up to date are skipped):

```bash
utils/migrate.sh                          # quiz.db
utils/migrate.sh quiz.db music.db ~/other/science.db
```

For each database that needs changes, the script:

1. checks it is a quiz database (has an `items` table);
2. writes a backup next to it, e.g. `quiz.db.bak-20261222-161500`, and verifies the backup's integrity;
3. applies the schema changes in a single transaction, so a failure leaves the database untouched.

The schema version is stored in the database itself (`PRAGMA user_version`). Migrations so far:

* **v1** - adds the `explanations` table.
* **v3** - adds the `answers` table: a history of every answer, used by `utils/progress.sh`. History starts from the first session after migrating.
* **v2** - adds spaced-repetition scheduling (`due`, `interval_days` in `stats`). Existing progress is kept: a question you've answered gets the interval matching its current streak, with its due date spread across that interval so the reviews don't all land on one day. New questions, and ones whose streak is 0, are due now.



# Spaced repetition

Questions come back at growing intervals, so what you learn moves into long-term memory instead of being crammed and forgotten.

Each correct answer, given when a question is due, moves it to the next interval:

| Correct in a row | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8+ |
|---|---|---|---|---|---|---|---|---|
| Next review in | 1 day | 3 days | 7 | 16 | 35 | 75 | 160 | 365 |

* A **wrong answer** resets the streak: the question comes back after about 5 minutes (so you relearn it in the same session), then climbs the ladder again from 1 day.
* Due dates are calendar days: a question due "in 3 days" is available all that day. Longer intervals get a little random spread (about 10%) so questions learned together don't all come due on the same day.
* A question is **mastered** after 5 correct answers in a row. Because those answers are spread over weeks, that reflects real retention. Mastered questions keep coming back at long intervals.
* Each session asks due reviews first (weakest first), then new questions. The title shows how many are due and how many are new.
* When nothing is due, the quiz says when the next review is. To keep going anyway, run with `-a` (**practice ahead**): it asks questions that aren't due yet. Correct early answers don't change a question's schedule; wrong ones still count.

The intervals are set in `INTERVALS` at the top of `quiz-runner.sh`.

Databases that haven't been migrated to schema v2 (see [Migrating databases](#migrating-databases)) keep the original behavior: questions with the lowest streak first, and a mastered question is never shown again.



# Progress

`utils/progress.sh [database]` shows how your learning is going:

```
  Progress · frontier.db · Tue 22 Dec 2026

  #   Topic                     Total  New Learning   Mastered  Due Next 7d
  1   bitcoin                       4    2        2     0 (0%)    0       2
  2   LLM book - overview         100   87       13     0 (0%)    7       6
  3   LLM book - tokenization      87   62       25     0 (0%)    3      22
      Total                       191  151       40     0 (0%)   10      30

  Reviews due   today 15 · tomorrow 38 · next 7 days 40     New 151

  Activity
  Last 14 days    ▇▇▄··▇▆█▄█·██▃   today: 6
  Accuracy        74% (7 days) · 76% (30 days)
  Retention       82% of 224 reviews of learned questions (30 days)
  Study streak    3 days
  Last 30 days    17 sessions · 397 answers · 2h 41m
```

* **Learning**: answered at least once, not mastered yet. **Due**: reviews due now; **Next 7d**: reviews coming up in the next week.
* **Retention** is how often you recalled a question you'd already learned when it came due: the best single measure of whether the reviews are working.
* Activity is based on the answer history, recorded from schema v3 on (one row per answer, in the `answers` table).


# The utils directory :toolbox:

The utils directory contains utility scripts such as reset all statistics, show the number of questions from each topic, wipe off all db content, etc.
To execute a script form utils:
 
1. add execute permissions: `sudo chmod +x utils/util_name.sh` (where `util_name` is the actual name of the util, as detailed bellow). 
2. run `utils/util_name.sh [options]`



### util scripts

* `db-overview.sh [database]` - print question distrubution by topic in the database
* `reset-stats.sh [database]` - reset all statistics (number of trials, streaks, mastered, review schedule etc.) 
* `empty-all-tables.sh [database]` - wipe off all database content, leaving only empty tables. USE WITH CAUTION!. THIS OPERATION CANNOT BE UNDONE.
* `dump-to-text.sh [datababse]` - write all records of `item` table to a txt file named `dump_timestamp.txt` (where `timestamp` is the actual datetime at the moment of creation).
* `db-populator.sh [--check] [database] [questions_file]` - populate db tables with content from a formatted questions file (default `questions.txt`). see bellow. With `--check`, only validate the file; nothing is written.
* `create-question-template.sh [-e] [number]` - create a `questions.txt` file under main directory, with empty question format. If the optional number is given, it creates this number of empty questions template, as in [Automate new questions upload](#automate-new-questions-upload-robot). With `-e`, each template also includes the four explanation parts.
* `migrate.sh [database ...]` - upgrade databases to the current schema, backing each one up first. See [Migrating databases](#migrating-databases).
* `progress.sh [database]` - show learning progress per topic, upcoming reviews and activity over time. See [Progress](#progress).


In all scripts above,the `database` parameter is optional, and if invoked without it the script will query the default `quiz.db` that comes with the project.
You can supply any other database, given that it is structured exactly as described in [DB table description](#db-table-description).


# Creating custom database content

If you'd like to replace the content of the default database that comes with the clone, wipe-off all database content, using the `empty_all_tables.sh` from the utils directory, and then popultate the tables with your own content, using the schemas as detailed above.

* note: run the utils script from the main directory, like so: `utils/empty_all_tables.sh`.

# Automate new questions upload :robot:

It is possible to populate all DB tables with questions form a formatted question file. Saving the tedious work of doing it for each question manually with a GUI tool (sqlitebrowser).

To do so, carefully follow the steps bellow.

1. decide in advance how many questions you want to add in a single batch.
2. run `utils/create_question_template.sh [number]`,  where `number` is the number you decided on, in the previous section. This will create a `questions.txt` file under the main project directory, with an empty template. 
2. populate the `questions.txt` file with questions in the following format (see caveats bellow):
```
5
---
sample question body?
---
answer option 1
---
answer option 2
---
answer option 3
---
answer option 4
---
b
###
3
---
another sample question body?
---
answer option 1
---
answer option 2
---
answer option 3
---
answer option 4
---
c
```

In this format, the `###` separtes questions, `---` separates question parts.
For each question, the first line is the domain id, then question body and answer options, separated by `---`. 
The last line of the question is its anwer key (a|b|c|d);

#### Adding explanations (optional)

A question can have four more parts after the answer key: the explanations for answers a, b, c and d, in that order. A question therefore has either **7 parts** (no explanations) or **11 parts** (with explanations). Both kinds can be mixed in one file, so existing question files keep working unchanged.

* Explanations may span multiple lines, and may contain any characters (quotes, backslashes, `$`, etc.), which are displayed as written.
* When displayed, explanations are re-wrapped to the terminal width: a single line break is treated as a space, so you can wrap lines freely in the file. A blank line starts a new paragraph; indented lines (e.g. code) and list items (`- `, `* `, `1.`) keep their own line.
* Leave an explanation part empty to skip that option's explanation.
* The database must be migrated first (`utils/migrate.sh`).

A complete example (also in [`examples/questions-with-explanations.txt`](examples/questions-with-explanations.txt)). The first question has explanations, the second doesn't:

```
12
---
What does `git commit --amend` do when nothing is staged?
---
Creates a new, empty commit on top of HEAD
---
Replaces the last commit with a new one, letting you edit its message
---
Reverts the last commit, keeping its changes in the working tree
---
Pushes the last commit to the remote again
---
b
---
No new commit is added. --amend never stacks a commit on top of HEAD;
it *replaces* HEAD. (An empty commit needs `git commit --allow-empty`.)
---
Correct. --amend builds a new commit from the current index (which is
unchanged here) and the old commit's parent, then moves the branch to it.

Insight: the old commit is not edited in place -- it gets a new hash.
That's why amending a commit you already pushed requires a force push.
---
That describes `git reset --soft HEAD~1` (or `--mixed`). Amend rewrites
the last commit; it doesn't undo it.
---
Amend is purely local. Nothing is sent to a remote until you run
`git push` -- and after amending a pushed commit, a plain push is
rejected because history diverged.
###
12
---
Which file lists paths that git should not track?
---
.gitignore
---
.gitattributes
---
.git/config
---
.gitkeep
---
a
```

To import it: `utils/db-populator.sh quiz.db examples/questions-with-explanations.txt`.


#### Webpage editor

Alternatively, you can create questions in your browser here: https://angular-ivy-xx8u5j.stackblitz.io/menu 

After creating some questions, use the "Export questions" buton to generate a txt file in the format described above.


#### caveats:

* the domain id should be known in advance, and must exist in the database. You can find it by running `utils/db-overview.sh`.
* answer options cannot span multiple lines (each answer option in a single line). The question body and explanations can.
* a line containing only `---` or `###` is always a separator, so it can't appear inside a question or explanation. (`---` inside a line of text is fine.)
* in the question body and answers, backslash sequences such as `\n` are interpreted when displayed (as before). Explanations are shown exactly as written.
* leading and trailing blank lines of each part are ignored; Windows (CRLF) line endings are accepted.

3. With this format followed correctly, the `questions.txt` file is ready for upload. run the following command from the project directory:

```bash
utils/db-populator.sh
```

The whole file is validated before anything is written. If any question is invalid (wrong number of parts, unknown domain id, empty body or answer, bad key, multi-line answer, ...), every problem is reported with its question number and line, and **nothing** is imported. A valid file is imported in a single transaction, so an import either fully succeeds or leaves the database unchanged. On success, the number of imported questions is printed.


# Features that I may add in the future :sparkles:

* Shuffle answers - anytime a question appears, its answer options are displayed in a random order
* ~~Show questions by topic~~ :heavy_check_mark:
* ~~Enable skipping questions~~ :heavy_check_mark:
* ~~Ageing algorithm - display questions of least success rate, based on streak values~~ :heavy_check_mark:
* ~~Automate db population with new questions from a file~~ :heavy_check_mark:
* ~~Make all scripts db agnostic (pass db as a parameter)~~ :heavy_check_mark:
* ~~Enable flags for invoking the script~~ :heavy_check_mark:
* Write a man page for the script
