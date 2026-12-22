#!/bin/bash

# Bring one or more quiz databases up to the current schema version.
#
#   utils/migrate.sh [database ...]      (default: quiz.db)
#
# Safe to run repeatedly: the schema version is tracked in the database's
# `PRAGMA user_version`, and a database that is already current is left
# untouched. Before a database is changed, a timestamped backup is written
# next to it (e.g. quiz.db.bak-20261222-161500) and checked for integrity.
# All steps for one database run in a single transaction, so a failed
# migration leaves it exactly as it was.

readonly SCHEMA_VERSION=1

# SQL that takes a database from version $1-1 to version $1.
migration_sql() {
	case $1 in
		1)
			# one optional explanation per answer option (a-d); questions
			# without rows here simply have no explanations
			cat <<-'SQL'
			CREATE TABLE IF NOT EXISTS explanations(
				iid integer not null,
				opt text not null check (opt in ('a','b','c','d')),
				explanation text not null,
				primary key (iid, opt),
				foreign key (iid) references items (iid)
			);
			SQL
			;;
	esac
}

sql_quote() {
	printf "'%s'" "${1//\'/\'\'}"
}

migrate() {
	local db="$1"

	if [[ ! -f "$db" ]]; then
		echo "$db: no such file, skipped" >&2
		return 1
	fi

	local has_items
	has_items=$(sqlite3 "$db" "select count(*) from sqlite_master where type='table' and name='items'") || return 1
	if [[ "$has_items" != "1" ]]; then
		echo "$db: not a quiz database (no items table), skipped" >&2
		return 1
	fi

	local version
	version=$(sqlite3 "$db" "pragma user_version") || return 1
	if (( version >= SCHEMA_VERSION )); then
		echo "$db: already up to date (schema v$version)"
		return 0
	fi

	local backup="$db.bak-$(date +%Y%m%d-%H%M%S)"
	if [[ -e "$backup" ]]; then
		echo "$db: backup $backup already exists, skipped" >&2
		return 1
	fi
	if ! sqlite3 "$db" "vacuum into $(sql_quote "$backup")" \
		|| [[ "$(sqlite3 "$backup" "pragma integrity_check")" != "ok" ]]; then
		echo "$db: backup failed, database NOT migrated" >&2
		return 1
	fi

	local sql="BEGIN;"$'\n'
	local v
	for (( v = version + 1; v <= SCHEMA_VERSION; v++ )); do
		sql+="$(migration_sql $v)"$'\n'"PRAGMA user_version = $v;"$'\n'
	done
	sql+="COMMIT;"

	if ! sqlite3 -bail "$db" <<< "$sql"; then
		echo "$db: migration failed and was rolled back; backup at $backup" >&2
		return 1
	fi

	echo "$db: migrated v$version -> v$SCHEMA_VERSION (backup: $backup)"
}

(( $# == 0 )) && set -- quiz.db

status=0
for db in "$@"; do
	migrate "$db" || status=1
done
exit $status
