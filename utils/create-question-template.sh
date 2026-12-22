#!/bin/bash

# Create questions.txt with empty question templates.
#
#   utils/create-question-template.sh [-e] [number]
#
#   -e      include the four explanation parts (one per answer option)
#   number  how many question templates to create (default 1)

parts=7
if [[ "$1" == "-e" ]]; then
	parts=11
	shift
fi
count=${1:-1}

template() {
	local i
	echo
	for (( i=2; i<=parts; i++ )); do
		echo -e "---\n"
	done
}

{
	template
	for (( i=2; i<=count; i++ )); do
		echo "###"
		template
	done
} > questions.txt
