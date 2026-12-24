#!/bin/bash

# Study the quiz databases in the browser, with rendered math and chemistry.
# Shares databases and progress with quiz-runner.sh.
#
#   ./quiz-web.sh [-p port] [-n] [-d folder]     (-h for help)

exec python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/web/server.py" "$@"
