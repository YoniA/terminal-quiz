# terminal-quiz

The quiz program: a terminal runner (`quiz-runner.sh`), a browser app (`web/`), and utils, all reached through the `quiz` command. This is the single source of truth for them. Content (question databases, question files, books, the question-writing skill) lives elsewhere, e.g. `../second-brain`; never copy these scripts there.

## Commands

- Entry point: `./quiz help` (linked into `~/.local/bin/quiz`). Subcommands map to `utils/*.sh`.
- Databases: a path, or a name looked up in `$QUIZ_DB_DIR`. `quiz web` serves `$QUIZ_DB_DIR`, else the current folder.
- Tests: `python3 -B web/test_server.py` (also checks that the runner and the web app schedule alike).

## Keep in sync

- Scheduling rules exist in both `quiz-runner.sh` and `web/server.py` (`INTERVALS`, `MASTERED_THRESHOLD`, `RELEARN_DELAY`). Change both, then run the tests, which compare them.
- Text escaping exists in both `quiz-runner.sh` and `web/static/text.js` (`unescape`).
- Schema changes go through `utils/migrate.sh` (`SCHEMA_VERSION`, also in `web/server.py`).

## Working style

- For UI changes, look at the rendered page before saying it's done: alignment, font sizes, and math in both the question and the options. If you can't view it, say so.
- Try things out on a copy of a database: answering a question changes its schedule.

## Git

- Commit, merge and push only when asked. The main branch is `master`.
- `*.db.bak-*` is ignored; keep it that way.
