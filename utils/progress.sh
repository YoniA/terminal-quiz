#!/bin/bash

# Show learning progress for a quiz database: per-topic status, upcoming
# reviews, and (schema v3) activity and accuracy over time.
#
#   utils/progress.sh [database]      (default: quiz.db)

# start on a clean screen (only in a terminal, so piped output stays clean)
[[ -t 1 ]] && clear

db=${1:-quiz.db}
readonly MASTERED_THRESHOLD=5   # keep in sync with quiz-runner.sh

if [[ ! -f "$db" ]]; then
	echo "error: database '$db' not found" >&2
	exit 1
fi
if [[ "$(sqlite3 "$db" "select count(*) from sqlite_master where type='table' and name='items'")" != "1" ]]; then
	echo "error: '$db' is not a quiz database (no items table)" >&2
	exit 1
fi

BOLD="$(tput bold 2>/dev/null)"
DIM="$(tput dim 2>/dev/null)"
BLUE="$(tput setaf 4 2>/dev/null)"
GREEN="$(tput setaf 2 2>/dev/null)"
RESET="$(tput sgr0 2>/dev/null)"

q() { sqlite3 -separator '|' "$db" "$1"; }

has_schedule=false
[[ "$(q "select count(*) from pragma_table_info('stats') where name='due'")" == "1" ]] && has_schedule=true
has_history=false
[[ "$(q "select count(*) from sqlite_master where type='table' and name='answers'")" == "1" ]] && has_history=true

# unix time of local midnight, $1 days from today
midnight() { echo "cast(strftime('%s', 'now', 'localtime', 'start of day', '$1 days', 'utc') as integer)"; }
NOW="cast(strftime('%s', 'now') as integer)"

pct() { (( $2 > 0 )) && echo "$(( ($1 * 100 + $2 / 2) / $2 ))%" || echo "-"; }

echo
echo "  ${BOLD}${BLUE}Progress${RESET} · $(basename "$db") · $(date '+%a %d %b %Y')"
echo

# ---- per topic ----------------------------------------------------------
if $has_schedule; then
	due_cols="sum(s.attempts > 0 and s.due <= $NOW), sum(s.attempts > 0 and s.due > $NOW and s.due < $(midnight +8))"
else
	due_cols="'-', '-'"
fi
rows=$(q "select d.did, d.title, count(*), sum(s.attempts = 0),
		sum(s.attempts > 0 and s.streak < $MASTERED_THRESHOLD),
		sum(s.streak >= $MASTERED_THRESHOLD or s.mastered), $due_cols
	from domains d join items_domains using (did) join stats s using (iid)
	group by d.did order by d.did")

fmt="  %-3s %-25s %5s %4s %8s %10s %4s %7s\n"
printf "${BOLD}$fmt${RESET}" "#" "Topic" "Total" "New" "Learning" "Mastered" "Due" "Next 7d"
t_total=0 t_new=0 t_learn=0 t_mast=0 t_due=0 t_week=0
while IFS='|' read -r did title total new learn mast due week; do
	[[ -z "$did" ]] && continue
	(( ${#title} > 25 )) && title="${title:0:24}…"
	printf "$fmt" "$did" "$title" "$total" "$new" "$learn" "$mast ($(pct $mast $total))" "$due" "$week"
	t_total=$((t_total + total)) t_new=$((t_new + new)) t_learn=$((t_learn + learn)) t_mast=$((t_mast + mast))
	if $has_schedule; then t_due=$((t_due + due)) t_week=$((t_week + week)); fi
done <<< "$rows"
$has_schedule || { t_due="-"; t_week="-"; }
printf "${BOLD}$fmt${RESET}" "" "Total" "$t_total" "$t_new" "$t_learn" "$t_mast ($(pct $t_mast $t_total))" "$t_due" "$t_week"
echo

# ---- upcoming reviews -------------------------------------------------------
if $has_schedule; then
	IFS='|' read -r today tomorrow week <<< "$(q "select
		coalesce(sum(due < $(midnight +1)), 0),
		coalesce(sum(due >= $(midnight +1) and due < $(midnight +2)), 0),
		coalesce(sum(due < $(midnight +8)), 0)
		from stats where attempts > 0")"
	echo "  ${BOLD}Reviews due${RESET}   today ${today} · tomorrow ${tomorrow} · next 7 days ${week}     ${BOLD}New${RESET} ${t_new}"
else
	echo "  ${DIM}No review schedule yet: run utils/migrate.sh $db to enable spaced repetition.${RESET}"
fi
echo

# ---- activity ---------------------------------------------------------------
echo "  ${BOLD}${BLUE}Activity${RESET}"
if ! $has_history; then
	echo "  ${DIM}No answer history yet: run utils/migrate.sh $db to start recording it.${RESET}"
	echo
	exit 0
fi
if [[ "$(q "select count(*) from answers")" == "0" ]]; then
	echo "  ${DIM}No answers recorded yet. History starts with your next session.${RESET}"
	echo
	exit 0
fi

DAYS_AGO="cast(julianday(date('now','localtime')) - julianday(date(answered_at,'unixepoch','localtime')) as integer)"

# answers per day over the last 14 days, as a sparkline (oldest -> today)
counts=(0 0 0 0 0 0 0 0 0 0 0 0 0 0)
while IFS='|' read -r ago n; do
	[[ -n "$ago" ]] && counts[$ago]=$n
done <<< "$(q "select $DAYS_AGO, count(*) from answers where answered_at >= $(midnight -13) group by 1")"
max=1
for n in "${counts[@]}"; do (( n > max )) && max=$n; done
bars=(▁ ▂ ▃ ▄ ▅ ▆ ▇ █)
spark=""
for (( ago = 13; ago >= 0; ago-- )); do
	n=${counts[$ago]}
	if (( n == 0 )); then spark+="·"; else spark+="${bars[$(( (n * 7 + max - 1) / max ))]}"; fi
done

IFS='|' read -r c7 n7 c30 n30 <<< "$(q "select
	coalesce(sum(correct) filter (where answered_at >= $(midnight -6)), 0),
	count(*) filter (where answered_at >= $(midnight -6)),
	coalesce(sum(correct) filter (where answered_at >= $(midnight -29)), 0),
	count(*) filter (where answered_at >= $(midnight -29))
	from answers")"

IFS='|' read -r rc rn <<< "$(q "select coalesce(sum(correct), 0), count(*) from answers
	where streak_before > 0 and early = 0 and answered_at >= $(midnight -29)")"

# consecutive days with at least one answer, ending today (or yesterday)
streak=0 expect=-1
while read -r ago; do
	[[ -z "$ago" ]] && continue
	if (( expect == -1 )); then
		(( ago > 1 )) && break
		expect=$ago
	fi
	(( ago != expect )) && break
	streak=$((streak + 1)) expect=$((expect + 1))
done <<< "$(q "select distinct $DAYS_AGO from answers order by 1")"

IFS='|' read -r sessions secs <<< "$(q "select count(*), coalesce(sum(len), 0) from (
	select max(answered_at) - session as len from answers
	where answered_at >= $(midnight -29) group by session)")"

day_word() { (( $1 == 1 )) && echo "day" || echo "days"; }

printf "  %-15s %s   ${DIM}today: %s${RESET}\n" "Last 14 days" "$spark" "${counts[0]}"
printf "  %-15s %s (7 days) · %s (30 days)\n" "Accuracy" "$(pct $c7 $n7)" "$(pct $c30 $n30)"
if (( rn > 0 )); then
	printf "  %-15s %s of %s reviews of learned questions (30 days)\n" "Retention" "${GREEN}$(pct $rc $rn)${RESET}" "$rn"
else
	printf "  %-15s %s\n" "Retention" "${DIM}not enough reviews yet${RESET}"
fi
printf "  %-15s %s %s\n" "Study streak" "$streak" "$(day_word $streak)"
printf "  %-15s %s sessions · %s answers · %sh %sm\n" "Last 30 days" "$sessions" "$n30" "$((secs / 3600))" "$(( (secs % 3600) / 60 ))"
echo
echo "  ${DIM}Retention: how often you recalled a question you'd already learned when it came due.${RESET}"
echo
