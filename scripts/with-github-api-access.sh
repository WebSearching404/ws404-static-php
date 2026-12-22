#!/usr/bin/env bash
# SPC records curl's command line in its diagnostic files. Keep credentials
# out of those commands and scoped to the GitHub API during downloads.
set -euo pipefail
auth_dir=$(mktemp -d)
trap 'rm -rf -- "$auth_dir"' EXIT
umask 077
printf 'machine api.github.com login x-access-token password %s\n' "${SPC_GITHUB_API_TOKEN:?missing GitHub API token}" > "$auth_dir/netrc"
unset SPC_GITHUB_API_TOKEN
printf 'netrc-optional\nnetrc-file = "%s/netrc"\n' "$auth_dir" > "$auth_dir/.curlrc"
CURL_HOME="$auth_dir" "$@"
