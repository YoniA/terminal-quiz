#!/bin/bash

echo "This will reset the database to an empty state, removing all questions and stats."
read -p "Type 'confirm' to continue; any other key to abort: " response

case $response in
	confirm)
		if [[ "$(sqlite3 quiz.db "select count(*) from sqlite_master where type='table' and name='explanations'")" == "1" ]]; then
			sqlite3 quiz.db "delete from explanations"
		fi
		sqlite3 quiz.db "delete from stats"
		sqlite3 quiz.db "delete from items_domains"
		sqlite3 quiz.db "delete from domains"
		sqlite3 quiz.db "delete from keys"
		sqlite3 quiz.db "delete from items"
		echo "Done. Database is empty and ready to use."
		;;
	*)
		echo "Aborted."
		exit
		;;
esac
