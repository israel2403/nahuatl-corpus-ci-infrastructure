#!/usr/bin/env bash
set -euo pipefail
cd /home/runner/actions-runner

if [ ! -f .runner ]; then
  : "${GITHUB_URL:?Set the repository URL}"
  : "${RUNNER_TOKEN:?Supply a fresh registration token}"
  ./config.sh --unattended \
    --url "$GITHUB_URL" \
    --token "$RUNNER_TOKEN" \
    --name "${RUNNER_NAME:-nahuatl-rocky-01}" \
    --labels "${RUNNER_LABELS:-nahuatl-ci}" \
    --work /home/runner/_work
fi

unset RUNNER_TOKEN
exec ./run.sh
