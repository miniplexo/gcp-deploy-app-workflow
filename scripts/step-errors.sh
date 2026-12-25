#!/usr/bin/env bash
# Called from a workflow step's EXIT trap:  trap 'bash shared/scripts/step-errors.sh "$?" "Title" "$err"' EXIT
# On success it only shows the warnings collected in ERRFILE. On failure it also puts the cause into the run summary, so it is
# not buried in the log annotations, and never changes the step's own exit status.
rc="${1:?exit code}"; title="${2:?title}"; file="${3:?error file}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
[ ! -s "$file" ] || cat "$file"
[ "$rc" != 0 ] || exit 0
{
  echo "### $title"
  if [ -s "$file" ]; then
    echo "Fix the following, then run the workflow again:"
    echo '```'
    sed -E 's/^(::error::|::warning::|error: |warning: )//' "$file"
    echo '```'
  else
    echo "No message was captured: see the log of this step."
  fi
} >> "$summary"
exit 0
