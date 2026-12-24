#!/bin/bash

# Copy databases to iCloud Drive, to load them in the phone version of the quiz.
#
#   utils/phone.sh database...      (or: quiz phone database...)
#
# Each copy goes to iCloud Drive/Quiz/<name>.db, replacing an older copy there.
# The databases themselves are not changed. QUIZ_PHONE_DIR overrides the folder.

dest=${QUIZ_PHONE_DIR:-"$HOME/Library/Mobile Documents/com~apple~CloudDocs/Quiz"}

if [[ $# -eq 0 || "$1" == -h ]]; then
	echo "usage: quiz phone database..." >&2
	exit 1
fi
if [[ ! -d "$(dirname "$dest")" ]]; then
	echo "error: $(dirname "$dest") not found. Is iCloud Drive turned on?" >&2
	exit 1
fi
mkdir -p "$dest" || exit 1

status=0
for db in "$@"; do
	if [[ ! -f "$db" ]]; then
		echo "error: database '$db' not found" >&2
		status=1
		continue
	fi
	name=$(basename "$db")
	name="${name%.db}.db"
	tmp="$dest/.$name.tmp"
	rm -f "$tmp"
	# vacuum into: a consistent copy, even while the quiz is using the database
	if sqlite3 "$db" "vacuum into '${tmp//\'/\'\'}'" && mv -f "$tmp" "$dest/$name"; then
		echo "Copied $db to iCloud Drive/$(basename "$dest")/$name"
	else
		rm -f "$tmp"
		echo "error: couldn't copy $db" >&2
		status=1
	fi
done
exit $status
