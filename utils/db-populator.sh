#!/bin/bash

# Import questions from a formatted text file into a quiz database.
#
#   utils/db-populator.sh [--check] [database] [questions_file]
#
# defaults: quiz.db, questions.txt. See README ("Automate new questions
# upload") for the file format.
#
# The whole file is validated first; if any question is invalid, the errors
# are reported and nothing is imported. Valid files are imported in a single
# transaction, so an import either fully succeeds or leaves the database
# unchanged.
#
# --check  validate only (against the database's domains and schema);
#          never writes to the database

check_only=false
if [[ "$1" == "--check" ]]; then
	check_only=true
	shift
fi

db=${1:-quiz.db}
file=${2:-questions.txt}

if [[ ! -f "$file" ]]; then
	echo "error: questions file '$file' not found" >&2
	exit 1
fi
if [[ ! -f "$db" ]]; then
	echo "error: database '$db' not found" >&2
	exit 1
fi
if [[ "$(sqlite3 "$db" "select count(*) from sqlite_master where type='table' and name='items'")" != "1" ]]; then
	echo "error: '$db' is not a quiz database (no items table)" >&2
	exit 1
fi

has_explanations=$(sqlite3 "$db" "select count(*) from sqlite_master where type='table' and name='explanations'")
dids=$(sqlite3 "$db" "select did from domains" | tr '\n' ',')
max_iid=$(sqlite3 "$db" "select coalesce(max(iid), 0) from items")

sql_file=$(mktemp "${TMPDIR:-/tmp}/quiz-import.XXXXXX") || exit 1
trap 'rm -f "$sql_file"' EXIT

# Parse + validate the file and generate SQL. Parts are separated by lines
# containing only '---', questions by lines containing only '###'.
# Each question has 7 parts (domain id, body, 4 answers, key) or 11 parts
# (the same, followed by an explanation for each of answers a-d).
awk -v dids="$dids" -v max_iid="$max_iid" -v has_exp="$has_explanations" -v src="$file" '
function trim(s) {
	sub(/^[ \t\n]+/, "", s)
	sub(/[ \t\n]+$/, "", s)
	return s
}
function q(s) {
	gsub(SQ, SQ SQ, s)
	return SQ s SQ
}
function err(msg) {
	printf "%s: question %d (line %d): %s\n", src, qn, qstart, msg > "/dev/stderr"
	errors++
}
function finish(   i, p, before, did, key, letter, n_exp) {
	if (np == 1 && trim(part[1]) == "") return   # blank, e.g. trailing ###
	before = errors
	for (i = 1; i <= np; i++) p[i] = trim(part[i])

	if (np != 7 && np != 11) {
		err("found " np " parts separated by ---; expected 7 (without explanations) or 11 (with explanations)")
		return
	}

	did = p[1]
	if (did !~ /^[0-9]+$/)
		err("domain id must be a number, got \"" did "\"")
	else if (!((did + 0) in valid))
		err("domain id " did " does not exist in the database (see utils/db-overview.sh)")

	if (p[2] == "") err("question body is empty")

	for (i = 3; i <= 6; i++) {
		letter = substr("abcd", i - 2, 1)
		if (p[i] == "") err("answer " letter " is empty")
		else if (index(p[i], "\n")) err("answer " letter " spans multiple lines; answers must fit on one line")
	}

	key = tolower(p[7])
	if (key !~ /^[abcd]$/) err("answer key must be a, b, c or d, got \"" p[7] "\"")

	n_exp = 0
	if (np == 11)
		for (i = 8; i <= 11; i++) if (p[i] != "") n_exp++
	if (n_exp && !has_exp)
		err("has explanations, but the database has no explanations table; run: utils/migrate.sh")

	if (errors > before) return

	iid++
	imported++
	if (n_exp) with_exp++
	printf "insert into items (iid, stem, ans1, ans2, ans3, ans4) values (%d, %s, %s, %s, %s, %s);\n", iid, q(p[2]), q(p[3]), q(p[4]), q(p[5]), q(p[6])
	printf "insert into keys (iid, key) values (%d, %s);\n", iid, q(key)
	printf "insert into items_domains (iid, did) values (%d, %d);\n", iid, did
	printf "insert into stats (iid, attempts, rights, streak, mastered) values (%d, 0, 0, 0, 0);\n", iid
	for (i = 8; i <= np; i++)
		if (p[i] != "")
			printf "insert into explanations (iid, opt, explanation) values (%d, %s, %s);\n", iid, q(substr("abcd", i - 7, 1)), q(p[i])
}
function start(line) {
	qn++; np = 1; part[1] = ""; qstart = line
}
BEGIN {
	SQ = "\047"
	n = split(dids, tmp, ",")
	for (i = 1; i <= n; i++) if (tmp[i] != "") valid[tmp[i] + 0] = 1
	iid = max_iid; imported = 0; with_exp = 0; errors = 0
	start(1)
}
{ sub(/\r$/, "") }                                   # tolerate CRLF files
/^[ \t]*###[ \t]*$/ { finish(); start(NR + 1); next }
/^[ \t]*---[ \t]*$/ { part[++np] = ""; next }
{ part[np] = part[np] $0 "\n" }
END {
	finish()
	if (errors) {
		printf "\n%d error(s) found; nothing was imported.\n", errors > "/dev/stderr"
		exit 1
	}
	printf "%d %d\n", imported, with_exp > "/dev/stderr"
}
' "$file" > "$sql_file" 2> "$sql_file.err"
awk_status=$?

if (( awk_status != 0 )); then
	cat "$sql_file.err" >&2
	rm -f "$sql_file.err"
	exit 1
fi
read -r imported with_exp < "$sql_file.err"
rm -f "$sql_file.err"

if (( imported == 0 )); then
	echo "No questions found in '$file'; nothing imported."
	exit 0
fi

if $check_only; then
	echo "OK: $imported valid question(s) in $file ($with_exp with explanations). Nothing imported (--check)."
	exit 0
fi

# -bail stops at the first error; the open transaction is then rolled back
# when sqlite3 exits, so a failed import never leaves partial data.
if ! { echo "BEGIN;"; cat "$sql_file"; echo "COMMIT;"; } | sqlite3 -bail "$db"; then
	echo "error: import failed; no changes were made to '$db'" >&2
	exit 1
fi

echo "Imported $imported question(s) into $db ($with_exp with explanations)."
