#!/bin/bash

db=${1:-quiz.db}

sqlite3 $db "update stats set attempts=0, rights=0, streak=0, mastered=0"

# databases with spaced repetition (schema v2): make every question new again
if [[ "$(sqlite3 $db "select count(*) from pragma_table_info('stats') where name='due'")" == "1" ]]; then
	sqlite3 $db "update stats set due=0, interval_days=0"
fi
