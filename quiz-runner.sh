#!/bin/bash

# constants
readonly SEPARATOR="\n\n"
readonly MASTERED_THRESHOLD=5
# spaced repetition: days until the next review after the 1st, 2nd, ...
# consecutive correct answer (the last value repeats). A wrong answer brings
# the question back after RELEARN_DELAY seconds and restarts the ladder.
INTERVALS=(1 3 7 16 35 75 160 365)
readonly RELEARN_DELAY=300
readonly MAX_CONTENT_WIDTH=78

# terminal ANSI colors
readonly RED="$(tput setaf 1)"
readonly GREEN="$(tput setaf 2)"
readonly YELLOW="$(tput setaf 3)"
readonly BLUE="$(tput setaf 4)"
readonly CYAN="$(tput setaf 6)"
readonly BOLD="$(tput bold)"
readonly BLINK="$(tput blink)"
readonly RESET="$(tput sgr0)"

# default values
db="quiz.db"
did=0
tiebreak="random()"   # tie-breaker among questions sharing the lowest streak
practice_ahead=false

while getopts "d:t:oah" opt
	do
        case $opt in
        d)
					db=$OPTARG
					;;

        t)
					did=$OPTARG ;;

        o)
					tiebreak="iid" ;;

        a)
					practice_ahead=true ;;

				h)
					echo -e "USAGE:"
					echo -e "quiz [-d database] [-t topic_id] [-o] [-a]"
					echo -e "  -d  a path, or a name looked up in \$QUIZ_DB_DIR"
					echo -e "      (e.g. -d frontier finds \$QUIZ_DB_DIR/frontier.db)"
					echo -e "  -o  fetch questions in order (by id) instead of randomly,"
					echo -e "      among questions with the same streak"
					echo -e "  -a  practice ahead: also ask questions that aren't due yet"
					echo -e "      (correct early answers don't change their schedule)"
					echo -e "List topic ids with: utils/db-overview.sh"
					exit
					;;
        esac
done

# -d takes a path, or a name in $QUIZ_DB_DIR (".db" optional). Never create a
# database by accident: sqlite3 would make an empty file for a mistyped name.
resolve_db() {
	local c
	for c in "$1" "$1.db" ${QUIZ_DB_DIR:+"$QUIZ_DB_DIR/$1" "$QUIZ_DB_DIR/$1.db"}; do
		if [[ -f "$c" ]]; then echo "$c"; return; fi
	done
	return 1
}
db_name=$db
if ! db=$(resolve_db "$db_name"); then
	echo "error: database '$db_name' not found${QUIZ_DB_DIR:+ (also looked in $QUIZ_DB_DIR)}" >&2
	exit 1
fi

# databases migrated with utils/migrate.sh have an explanations table;
# older ones still work, just without explanations
has_explanations=false
if [[ "$(sqlite3 "$db" "select count(*) from sqlite_master where type='table' and name='explanations'")" == "1" ]]; then
	has_explanations=true
fi

# databases migrated to schema v2 schedule reviews (spaced repetition); older
# ones keep the original behavior (mastered questions are never shown again)
has_schedule=false
if [[ "$(sqlite3 "$db" "select count(*) from pragma_table_info('stats') where name='due'")" == "1" ]]; then
	has_schedule=true
fi

# databases migrated to schema v3 keep a history of answers (utils/progress.sh)
has_history=false
if [[ "$(sqlite3 "$db" "select count(*) from sqlite_master where type='table' and name='answers'")" == "1" ]]; then
	has_history=true
fi
readonly SESSION_START=$(date +%s)

# session metrics, summarized whenever the quiz exits
session_answered=0
session_correct=0
session_skipped=0
session_mastered=0
session_run=0        # current run of consecutive correct answers
session_best_run=0
session_seen=0       # iids answered correctly; not asked again when practicing ahead
SECONDS=0

print_summary() {
	(( session_answered + session_skipped == 0 )) && return
	local wrong=$((session_answered - session_correct))
	local pct=0
	(( session_answered > 0 )) && pct=$(( (session_correct * 100 + session_answered / 2) / session_answered ))
	local mins=$((SECONDS / 60)) secs=$((SECONDS % 60))

	echo
	print_divider
	echo -e "${PAD}  ${BOLD}${BLUE}Session summary${RESET}"
	echo
	echo -e "${PAD}  ${BOLD}Answered:${RESET} ${session_answered}   ${BOLD}Correct:${RESET} ${GREEN}${session_correct}${RESET} (${pct}%)   ${BOLD}Wrong:${RESET} ${RED}${wrong}${RESET}"
	echo -e "${PAD}  ${BOLD}Skipped:${RESET} ${session_skipped}   ${BOLD}Mastered:${RESET} ${session_mastered}   ${BOLD}Best run:${RESET} ${session_best_run}   ${BOLD}Time:${RESET} ${mins}m ${secs}s"
	print_divider
	echo
}

trap print_summary EXIT
trap 'echo; exit 130' INT



show_random_item() {
	while true; do
		clear
		compute_layout
		pick_question
		if [[ -z "$iid" ]]; then
			nothing_to_show
			exit
		fi

		stem=$(sqlite3 $db "select stem from items where iid=${iid}")
		ans1=$(sqlite3 $db "select ans1 from items where iid=${iid}")
		ans2=$(sqlite3 $db "select ans2 from items where iid=${iid}")
		ans3=$(sqlite3 $db "select ans3 from items where iid=${iid}")
		ans4=$(sqlite3 $db "select ans4 from items where iid=${iid}")
		load_explanations

		shuffle_answers

		print_title $iid
		print_item "$stem" "$ans1" "$ans2" "$ans3" "$ans4"

		check_response

		print_divider
		next_prompt
	done
}

# set iid to the next question to ask, or to "" if there is none
pick_question() {
	local from="from stats natural join items_domains where did=${did}"
	if ! $has_schedule; then
		# original behavior: questions that are not mastered, weakest first
		iid=$(sqlite3 "$db" "select iid $from and mastered=0 order by streak, ${tiebreak} limit 1")
	elif $practice_ahead; then
		# due questions first, then the ones due soonest. Skip questions
		# answered correctly this session, and wrong ones until they're due
		# again (they come back after RELEARN_DELAY, as in normal mode)
		iid=$(sqlite3 "$db" "select iid $from and iid not in (${session_seen}) and (due <= strftime('%s','now') or interval_days > 0) order by due > strftime('%s','now'), attempts = 0, due, streak, ${tiebreak} limit 1")
	else
		# due reviews first (weakest first), then new questions
		iid=$(sqlite3 "$db" "select iid $from and due <= strftime('%s','now') order by attempts = 0, streak, ${tiebreak} limit 1")
	fi
}

# explain why there is no question to ask
nothing_to_show() {
	local total=$(sqlite3 "$db" "select count(*) from items_domains where did=${did}")
	if [[ "$total" == "0" ]] || ! $has_schedule; then
		echo -e "${PAD}no items to show. exiting."
		return
	fi
	local seen_filter=""
	$practice_ahead && seen_filter="and iid not in (${session_seen})"
	local next=$(sqlite3 "$db" "select min(due) from stats natural join items_domains where did=${did} ${seen_filter}")
	echo
	if [[ -z "$next" ]]; then
		echo -e "${PAD}  ${GREEN}${BOLD}✓  You've practiced every question in this topic.${RESET}"
	else
		echo -e "${PAD}  ${GREEN}${BOLD}✓  Nothing due right now.${RESET} Next review $(describe_due "$next")."
		$practice_ahead || echo -e "${PAD}     To keep going anyway, run with -a (practice ahead)."
	fi
}

# when a review is due (unix time $1): "in 5 minutes", "in 3 hours" (today),
# "tomorrow", "in 4 days" (calendar days)
describe_due() {
	local when=$(sqlite3 -separator ' ' "$db" "select $1 - strftime('%s','now'), cast(julianday(date($1,'unixepoch','localtime')) - julianday(date('now','localtime')) as integer)")
	local secs=${when% *} days=${when#* }
	if (( days >= 1 )); then describe_days $days
	elif (( secs < 60 )); then echo "in under a minute"
	elif (( secs < 3600 )); then echo "in $(( (secs + 59) / 60 )) minutes"
	else echo "in $(( (secs + 1800) / 3600 )) hours"
	fi
}

describe_days() {
	if (( $1 == 1 )); then echo "tomorrow"; else echo "in $1 days"; fi
}

# ask whether to continue; offer explanations if the question has any
next_prompt() {
	local more=false
	has_any_explanation && more=true

	local prompt="Press Enter for next question, or any other key to exit: "
	$more && prompt="Enter for next question, e for explanations, any other key to exit: "

	read -p "${PAD}${prompt}" choice
	case $choice in
		"" | y)
			;;
		e)
			if ! $more; then
				exit
			fi
			print_all_explanations
			print_divider
			read -p "${PAD}Press Enter for next question, or any other key to exit: " choice
			case $choice in
				"" | y) ;;
				*) exit ;;
			esac
			;;
		*)
			exit
			;;
	esac
}

# exp1..exp4 hold the explanations for answers a..d (empty when missing)
load_explanations() {
	exp1="" exp2="" exp3="" exp4=""
	$has_explanations || return
	exp1=$(sqlite3 "$db" "select explanation from explanations where iid=${iid} and opt='a'")
	exp2=$(sqlite3 "$db" "select explanation from explanations where iid=${iid} and opt='b'")
	exp3=$(sqlite3 "$db" "select explanation from explanations where iid=${iid} and opt='c'")
	exp4=$(sqlite3 "$db" "select explanation from explanations where iid=${iid} and opt='d'")
}



shuffle_answers() {
	local db_key=$(sqlite3 $db "select key from keys where iid=$iid")
	local correct_idx
	case $db_key in
		a) correct_idx=0 ;;
		b) correct_idx=1 ;;
		c) correct_idx=2 ;;
		d) correct_idx=3 ;;
	esac

	local answers=("$ans1" "$ans2" "$ans3" "$ans4")
	local explanations=("$exp1" "$exp2" "$exp3" "$exp4")
	for ((i=3; i>0; i--)); do
		local j=$((RANDOM % (i+1)))
		local tmp="${answers[$i]}"
		answers[$i]="${answers[$j]}"
		answers[$j]="$tmp"
		tmp="${explanations[$i]}"
		explanations[$i]="${explanations[$j]}"
		explanations[$j]="$tmp"
		if [[ $correct_idx -eq $i ]]; then
			correct_idx=$j
		elif [[ $correct_idx -eq $j ]]; then
			correct_idx=$i
		fi
	done

	ans1="${answers[0]}"
	ans2="${answers[1]}"
	ans3="${answers[2]}"
	ans4="${answers[3]}"
	exp1="${explanations[0]}"
	exp2="${explanations[1]}"
	exp3="${explanations[2]}"
	exp4="${explanations[3]}"

	case $correct_idx in
		0) shuffled_key=a ;;
		1) shuffled_key=b ;;
		2) shuffled_key=c ;;
		3) shuffled_key=d ;;
	esac
}

# compute a centered content area: CONTENT_WIDTH columns wide, capped at
# MAX_CONTENT_WIDTH, with PAD spaces of margin on each side
compute_layout() {
	local term_width=$(tput cols)
	CONTENT_WIDTH=$term_width
	if (( CONTENT_WIDTH > MAX_CONTENT_WIDTH )); then
		CONTENT_WIDTH=$MAX_CONTENT_WIDTH
	fi
	PAD=$(printf '%*s' $(( (term_width - CONTENT_WIDTH) / 2 )) '')
}

# print $3, word-wrapped to CONTENT_WIDTH, indented by PAD.
# $1 is printed before the first line, $2 is its visible width (used to
# align continuation lines under it; may contain color codes)
# If $4 is "raw", the text is printed as it is stored (used for explanations,
# which store real newlines); otherwise it goes through unescape first.
print_wrapped() {
	local prefix="$1" prefix_width="$2" text="$3" mode="$4"
	local indent=$(printf '%*s' "$prefix_width" '')
	local wrap_width=$((CONTENT_WIDTH - prefix_width))
	(( wrap_width < 10 )) && wrap_width=10

	local first=true lead
	while IFS= read -r line; do
		if $first; then
			lead="${prefix}"
			first=false
		else
			lead="${indent}"
		fi
		printf '%s%s%s\n' "$PAD" "$lead" "$line"
	done < <(if [[ "$mode" == "raw" ]]; then printf '%s\n' "$text"; else unescape "$text"; fi | fold -s -w "$wrap_width")
}

# Questions and answers may contain the escapes \n, \t and \\. Everything
# else, including all LaTeX between \( \) or \[ \], is printed as it is.
# The web app follows the same rule (unescape in web/static/text.js).
unescape() {
	printf '%s\n' "$1" | awk '
		{ s = s (NR > 1 ? "\n" : "") $0 }
		END {
			while (match(s, /\\[(\[\\nt]/)) {
				out = out substr(s, 1, RSTART - 1)
				c = substr(s, RSTART + 1, 1)
				s = substr(s, RSTART + 2)
				if (c == "n") out = out "\n"
				else if (c == "t") out = out "\t"
				else if (c == "\\") out = out "\\"
				else {
					out = out "\\" c
					close_at = index(s, c == "(" ? "\\)" : "\\]")
					if (close_at) {
						out = out substr(s, 1, close_at + 1)
						s = substr(s, close_at + 2)
					}
				}
			}
			print out s
		}'
}

print_divider() {
	printf "%s${BLUE}" "$PAD"
	printf '─%.0s' $(seq 1 "$CONTENT_WIDTH")
	printf "${RESET}\n"
}

print_title() {
	local topic=$(sqlite3 $db "select title from domains natural join items_domains where iid=$1")
	print_divider
	if $has_schedule; then
		local counts=$(sqlite3 -separator ' ' "$db" "select coalesce(sum(attempts > 0 and due <= strftime('%s','now')), 0), coalesce(sum(attempts = 0), 0) from stats natural join items_domains where did=${did}")
		local due=${counts% *} new=${counts#* } mode=""
		$practice_ahead && mode="   ${YELLOW}practice ahead${RESET}"
		echo -e "${PAD}  ${BOLD}${BLUE}Topic:${RESET} ${topic}   ${BLUE}Due:${RESET} ${due}   ${BLUE}New:${RESET} ${new}${mode}"
	else
		local remaining=$(sqlite3 $db "select count(*) from stats natural join items_domains where did=${did} and mastered=0")
		echo -e "${PAD}  ${BOLD}${BLUE}Topic:${RESET} ${topic}   ${BLUE}Remaining:${RESET} ${remaining}"
	fi
	print_divider
	echo
}

print_item() {
	printf "${BOLD}"
	print_wrapped "" 0 "$1"
	printf "${RESET}\n"

	print_wrapped "  ${CYAN}a)${RESET}  " 6 "$2"
	print_wrapped "  ${CYAN}b)${RESET}  " 6 "$3"
	print_wrapped "  ${CYAN}c)${RESET}  " 6 "$4"
	print_wrapped "  ${CYAN}d)${RESET}  " 6 "$5"
	echo
}

get_answer() {
	case $1 in
		a) echo "$ans1" ;;
		b) echo "$ans2" ;;
		c) echo "$ans3" ;;
		d) echo "$ans4" ;;
	esac
}

get_explanation() {
	case $1 in
		a) printf '%s' "$exp1" ;;
		b) printf '%s' "$exp2" ;;
		c) printf '%s' "$exp3" ;;
		d) printf '%s' "$exp4" ;;
	esac
}

# Reflow explanation text so it wraps to the terminal instead of to the line
# breaks typed in the questions file: single line breaks become spaces, while
# blank lines (paragraphs), indented lines (code) and list items keep theirs.
reflow() {
	printf '%s\n' "$1" | awk '
		/^[ \t]*$/                       { if (buf != "") print buf; buf = ""; print ""; next }
		/^[ \t]/                         { if (buf != "") print buf; buf = ""; print; next }
		/^([-*+]|[0-9]+[.)])[ \t]/       { if (buf != "") print buf; buf = $0; next }
		                                 { buf = (buf == "") ? $0 : buf " " $0 }
		END                              { if (buf != "") print buf }'
}

# print the explanation for answer $1 (if any), indented by $2 columns
print_explanation() {
	local text
	text=$(get_explanation $1)
	[[ -z "$text" ]] && return
	print_wrapped "$(printf '%*s' "$2" '')" "$2" "$(reflow "$text")" raw
}

# explanations are never shown here; the user asks for them with 'e'
print_feedback() {
	echo
	if [[ "$shuffled_key" == "$2" ]]; then
		echo -e "${PAD}  ${GREEN}${BOLD}✓  Correct!${RESET}"
	else
		echo -e "${PAD}  ${RED}${BOLD}✗  Wrong.${RESET}"
		print_wrapped "  Correct answer: ${BOLD}${shuffled_key})${RESET}  " 22 "$(get_answer $shuffled_key)"
	fi
}

has_any_explanation() {
	[[ -n "$exp1$exp2$exp3$exp4" ]]
}

# explanations for all options, in order; the correct option's letter is
# green and a wrong choice's letter is red
print_all_explanations() {
	local letter color
	echo
	for letter in a b c d; do
		[[ -z "$(get_explanation $letter)" ]] && continue
		color=$CYAN
		[[ "$letter" == "$response" ]] && color=$RED
		[[ "$letter" == "$shuffled_key" ]] && color=$GREEN
		print_wrapped "  ${color}${BOLD}${letter})${RESET}  " 6 "$(get_answer $letter)"
		print_explanation $letter 6
		echo
	done
}

update_stats() {
	attempts=$(sqlite3 $db "select attempts from stats where iid=$1")
	((attempts++))
	
	rights=$(sqlite3 $db "select rights from stats where iid=$1")
	streak=$(sqlite3 $db "select streak from stats where iid=$1")
	local streak_before=$streak

	# answering before the due date (practice ahead) is not a review
	local early=false
	if $has_schedule && [[ "$(sqlite3 "$db" "select due > strftime('%s','now') from stats where iid=$1")" == "1" ]]; then
		early=true
	fi
	local schedule_sql="" next_msg=""

	((session_answered++))
	if [[ "$shuffled_key" == "$2" ]]; then
		((rights++))
		((session_correct++))
		((session_run++))
		(( session_run > session_best_run )) && session_best_run=$session_run

		session_seen+=",$1"
		if $early; then
			next_msg="Answered early, so its schedule is unchanged."
		else
			((streak++))
			if $has_schedule; then
				local n=${#INTERVALS[@]}
				local iv=${INTERVALS[$(( streak <= n ? streak - 1 : n - 1 ))]}
				local fuzz=$(( (iv + 5) / 10 ))   # ~10%, so reviews don't bunch up
				(( fuzz > 0 )) && iv=$(( iv + RANDOM % (2 * fuzz + 1) - fuzz ))
				schedule_sql=", interval_days=${iv}, due=cast(strftime('%s','now','localtime','start of day','+${iv} days','utc') as integer)"
				next_msg="Next review: $(describe_days $iv)."
			fi
			if [[ "$streak" == "$MASTERED_THRESHOLD" ]]; then
				((session_mastered++))
				echo
				if $has_schedule; then
					echo -e "${PAD}  ${BLINK}${BOLD}${YELLOW}★  Mastered!${RESET} You'll still see it now and then, at long intervals."
				else
					echo -e "${PAD}  ${BLINK}${BOLD}${YELLOW}★  Mastered!${RESET} This question won't appear again."
				fi
			fi
		fi
	else
		streak=0
		session_run=0
		if $has_schedule; then
			schedule_sql=", interval_days=0, due=strftime('%s','now') + ${RELEARN_DELAY}"
			next_msg="It will come back in a few minutes."
		fi
	fi
	local mastered=$(( streak >= MASTERED_THRESHOLD ? 1 : 0 ))
	
	local history_sql=""
	if $has_history; then
		local ok=0 was_early=0
		[[ "$shuffled_key" == "$2" ]] && ok=1
		$early && was_early=1
		history_sql="insert into answers (iid, answered_at, session, correct, streak_before, early) values ($1, strftime('%s','now'), ${SESSION_START}, ${ok}, ${streak_before}, ${was_early});"
	fi

	sqlite3 $db "begin; update stats set attempts=${attempts}, rights=${rights}, streak=${streak}, mastered=${mastered}${schedule_sql} where iid=$1; ${history_sql} commit;"

	local bar="" shown=$(( streak < MASTERED_THRESHOLD ? streak : MASTERED_THRESHOLD ))
	for ((i=0; i<shown; i++)); do bar+="█"; done
	for ((i=shown; i<MASTERED_THRESHOLD; i++)); do bar+="░"; done

	echo
	echo -e "${PAD}  ${BOLD}Attempts:${RESET} ${attempts}   ${BOLD}Correct:${RESET} ${rights}   ${BOLD}Streak:${RESET} ${GREEN}${bar}${RESET} ${streak}"
	[[ -n "$next_msg" ]] && echo -e "${PAD}  ${next_msg}"
	echo
}


delete_question() {
	read -p "${PAD}Delete this question permanently? Type 'confirm' to delete, anything else to cancel: " confirmation
	if [[ "$confirmation" == "confirm" ]]; then
		$has_explanations && sqlite3 "$db" "delete from explanations where iid=$iid"
		sqlite3 $db "delete from keys where iid=$iid"
		sqlite3 $db "delete from items_domains where iid=$iid"
		sqlite3 $db "delete from stats where iid=$iid"
		sqlite3 $db "delete from items where iid=$iid"
		echo
		echo -e "${PAD}  ${RED}Question deleted.${RESET}"
		return 0
	else
		echo
		echo -e "${PAD}  Deletion cancelled."
		return 1
	fi
}

check_response() {
	while true; do
		read -p "${PAD}Answer (a/b/c/d, s to skip, x to delete, X to quit): " response
		case $response in
			a|b|c|d)
				print_feedback $iid $response
				update_stats $iid $response
				return
				;;

			X)
				exit
				;;

			s)
				((session_skipped++))
				show_random_item
				return
				;;

			x)
				if delete_question; then
					show_random_item
					return
				fi
				;;
			*)
				echo -e "${PAD}Invalid response. Try again."
				;;
		esac
	done
}

show_random_item


# colors: 
# https://misc.flogisoft.com/bash/tip_colors_and_formatting
# https://wiki.bash-hackers.org/scripting/terminalcodes
