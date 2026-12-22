#!/bin/bash

# constants
readonly SEPARATOR="\n\n"
readonly MASTERED_THRESHOLD=5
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

while getopts "d:t:oh" opt
	do
        case $opt in
        d)
					db=$OPTARG
					;;

        t)
					did=$OPTARG ;;

        o)
					tiebreak="iid" ;;

				h)
					echo -e "USAGE:"
					echo -e "./quiz-runner.sh [-d database] [-t topic_id] [-o]"
					echo -e "  -o  fetch questions in order (by id) instead of randomly,"
					echo -e "      among questions with the same streak"
					echo -e "List topic ids with: utils/db-overview.sh"
					exit
					;;
        esac
done

# databases migrated with utils/migrate.sh have an explanations table;
# older ones still work, just without explanations
has_explanations=false
if [[ "$(sqlite3 "$db" "select count(*) from sqlite_master where type='table' and name='explanations'")" == "1" ]]; then
	has_explanations=true
fi



show_random_item() {
	while true; do
		clear
		compute_layout
		size=$(sqlite3 $db "select count(*) from stats natural join items_domains where did=${did} and mastered=0")
		if [[ "$size" == "0" ]]; then
			echo -e "${PAD}no items to show. exiting."
			exit
		fi

		# show only items that are not mastered yet
		iid=$(sqlite3 $db "select iid from stats natural join items_domains where did=${did} and mastered=0 order by streak, ${tiebreak} limit 1")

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
# If $4 is "raw", backslashes in the text are printed as-is instead of being
# interpreted as escapes (used for explanations, which store real newlines).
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
		if [[ "$mode" == "raw" ]]; then
			printf '%s%s%s\n' "$PAD" "$lead" "$line"
		else
			echo -e "${PAD}${lead}${line}"
		fi
	done < <(if [[ "$mode" == "raw" ]]; then printf '%s\n' "$text"; else echo -e "$text"; fi | fold -s -w "$wrap_width")
}

print_divider() {
	printf "%s${BLUE}" "$PAD"
	printf '─%.0s' $(seq 1 "$CONTENT_WIDTH")
	printf "${RESET}\n"
}

print_title() {
	local topic=$(sqlite3 $db "select title from domains natural join items_domains where iid=$1")
	local remaining=$(sqlite3 $db "select count(*) from stats natural join items_domains where did=${did} and mastered=0")
	print_divider
	echo -e "${PAD}  ${BOLD}${BLUE}Topic:${RESET} ${topic}   ${BLUE}Remaining:${RESET} ${remaining}"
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
	mastered=0;

	if [[ "$shuffled_key" == "$2" ]]; then
		((rights++))
		((streak++))
		
		if [[ "$streak" == "$MASTERED_THRESHOLD" ]]; then
			((mastered++))
			echo
			echo -e "${PAD}  ${BLINK}${BOLD}${YELLOW}★  Mastered!${RESET} This question won't appear again."
		fi
	else
		zero=0
		streak=$zero
		mastered=$zero
	fi
	
	sqlite3 $db "update stats set attempts=${attempts}, rights=${rights}, streak=${streak}, mastered=$mastered where iid=$1"

	local bar=""
	for ((i=0; i<streak; i++)); do bar+="█"; done
	for ((i=streak; i<MASTERED_THRESHOLD; i++)); do bar+="░"; done

	echo
	echo -e "${PAD}  ${BOLD}Attempts:${RESET} ${attempts}   ${BOLD}Correct:${RESET} ${rights}   ${BOLD}Streak:${RESET} ${GREEN}${bar}${RESET} ${streak}/${MASTERED_THRESHOLD}"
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
		read -p "${PAD}Answer (a/b/c/d, s to skip, x to delete): " response
		case $response in
			a|b|c|d)
				print_feedback $iid $response
				update_stats $iid $response
				return
				;;

			s)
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
