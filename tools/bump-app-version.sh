#!/bin/bash

# Script: bump-app-version.sh
# Description: Opens a pull request that bumps a Helm chart's appVersion in a
#              deployments repo, waits for its required checks, merges it, and
#              confirms the bump reached main before reporting success.
#              Wrapped by actions/bump-app-version; also runnable by hand.
# Usage: bump-app-version.sh <chart_file_path> <version_number> <project_name>
#
# Required env:
#   BUMP_DEPLOYMENTS_REPO   Target repo slug, owner/name. No default: the caller
#                           names its own deployments repo.
# Auth (one of):
#   BUMP_APP_ID + BUMP_APP_PRIVATE_KEY
#                      GitHub App credentials. A fresh installation token scoped
#                      to the deployments repo (contents:write,
#                      pull_requests:write) is minted on every run, so a long
#                      build can never outlive it. Preferred in CI.
#   BUMP_TOKEN         A pre-minted token with the same access (escape hatch
#                      for local runs). Takes precedence if set.
#   Never GITHUB_TOKEN: Actions-created pull requests trigger no checks, so one
#   opened with it could never merge.
# Optional env:
#   BUMP_DEPLOYMENTS_HOST  Git host.                  Default: github.com
#   BUMP_DRY_RUN           1 to read the chart, show the change and stop before
#                          creating any branch, commit or pull request.
#   BUMP_CHECKS_TIMEOUT    Seconds to wait for the required checks. Default: 900.
#   BUMP_VERIFY_TIMEOUT    Seconds to wait for the bump to land on main.
#                          Default: 600. 0 skips the check.
#   BUMP_POLL_INTERVAL     Seconds between polls.             Default: 15
#   BUMP_MERGE_RETRY_DELAY Seconds between merge attempts.    Default: 15
#
# Requires gh, jq, curl, openssl and GNU base64. Every mutation goes through
# the API rather than a clone: the commit is then created server-side, signed
# by GitHub, which a signature-verifying deployments repo requires.

set -euo pipefail

deployments_repo="${BUMP_DEPLOYMENTS_REPO:-}"
deployments_host="${BUMP_DEPLOYMENTS_HOST:-github.com}"
poll_interval="${BUMP_POLL_INTERVAL:-15}"
merge_retry_delay="${BUMP_MERGE_RETRY_DELAY:-15}"

# Set once the pull request exists so every failure after that can point at it.
pr_url=""
run_args=""

require_tools() {
  local tool
  for tool in gh jq base64 curl openssl; do
    command -v "${tool}" >/dev/null 2>&1 || {
      echo "Error: ${tool} is required but was not found on PATH." >&2
      exit 1
    }
  done
}

base64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# Mint a short-lived installation token scoped to the deployments repo. Done at
# the moment of use: release builds run long, and a token minted at job start
# can expire before the bump.
mint_installation_token() {
  local app_id="${1}" private_key="${2}" repo="${3}"
  local api_url="${GITHUB_API_URL:-https://api.${deployments_host}}"
  local now jwt inst_id token

  now=$(date +%s)
  # iat is backdated to tolerate clock skew; exp stays under GitHub's 10 minute cap.
  jwt="$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | base64url).$(printf '{"iat":%s,"exp":%s,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "${app_id}" | base64url)"
  jwt="${jwt}.$(printf '%s' "${jwt}" | openssl dgst -sha256 -sign <(printf '%s' "${private_key}") -binary | base64url)"

  inst_id=$(curl -sf -H "Authorization: Bearer ${jwt}" -H "Accept: application/vnd.github+json" \
    "${api_url}/repos/${repo}/installation" | jq -r '.id // empty') || true
  [ -n "${inst_id}" ] || { echo "Error: no App installation found for ${repo} (is the App installed on it?)." >&2; return 1; }

  token=$(curl -sf -X POST -H "Authorization: Bearer ${jwt}" -H "Accept: application/vnd.github+json" \
    "${api_url}/app/installations/${inst_id}/access_tokens" \
    -d "{\"repositories\":[\"${repo#*/}\"],\"permissions\":{\"contents\":\"write\",\"pull_requests\":\"write\"}}" \
    | jq -r '.token // empty') || true
  [ -n "${token}" ] || { echo "Error: failed to mint an installation token for ${repo}." >&2; return 1; }
  printf '%s' "${token}"
}

# Report a failure with the way out: the bump is not deployed until its pull
# request merges, and the image is already published by then.
fail_with_recovery() {
  echo "Error: ${1}" >&2
  if [ -n "${pr_url}" ]; then
    echo "       Pull request: ${pr_url}" >&2
  fi
  echo "       Recover: merge ${pr_url:-the open pull request on ${deployments_repo}} by hand, or rerun: bash ${0} ${run_args}" >&2
  return 1
}

# Block until every required status check context has reported on the pull
# request and passed.
#
# The contexts come from the branch's ruleset, not from the pull request:
# `gh pr checks --required` lists only the checks registered so far, so an early
# poll can see one check pass and call that done while the others have not
# started. A context that has not appeared yet counts as not ready, and the
# lookup failing counts as an error rather than as "nothing is required".
#
# The wait lives here because the App's pull-request bypass exempts it from
# every rule, required checks included: a merge by the App would land the bump
# whatever the checks say.
wait_for_checks() {
  local branch="${1}" project_name="${2}"
  local timeout waited required checks states total passed pending failed

  required=$(gh api "repos/${deployments_repo}/rules/branches/main" \
    --jq '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context] | unique' 2>/dev/null) || true
  total=$(printf '%s' "${required:-[]}" | jq 'length' 2>/dev/null || echo 0)
  if [ "${total}" -eq 0 ]; then
    fail_with_recovery "could not read the required status checks of ${deployments_repo} main; refusing to merge unverified."
    return 1
  fi

  timeout="${BUMP_CHECKS_TIMEOUT:-900}"
  waited=0
  passed=0; pending="${total}"; failed=0

  while [ "${waited}" -lt "${timeout}" ]; do
    # A transient gh failure must read as "not ready yet": the timeout bounds it.
    checks=$(gh pr checks "${branch}" -R "${deployments_repo}" --json name,bucket 2>/dev/null) || true
    checks=${checks:-[]}
    # "cancel" counts as a failure: nobody knows whether the change is good.
    # "skipping" counts as a pass: several jobs skip on every pull request by
    # design. A context with no check yet is "missing".
    states=$(jq -c -n --argjson req "${required}" --argjson checks "${checks}" '
      [ $req[] as $r
        | ($checks | map(select(.name == $r))) as $m
        | if ($m | length) == 0 then "missing"
          elif any($m[]; .bucket == "fail" or .bucket == "cancel") then "fail"
          elif any($m[]; .bucket == "pending") then "pending"
          else "pass" end ]' 2>/dev/null) || true
    if [ -n "${states}" ]; then
      passed=$(printf '%s' "${states}" | jq '[.[] | select(. == "pass")] | length')
      failed=$(printf '%s' "${states}" | jq '[.[] | select(. == "fail")] | length')
      pending=$((total - passed - failed))

      if [ "${failed}" -gt 0 ]; then
        gh pr checks "${branch}" -R "${deployments_repo}" >&2 || true
        fail_with_recovery "${failed} of ${total} required checks did not pass on ${branch}; refusing to merge the bump."
        return 1
      fi
      if [ "${passed}" -eq "${total}" ]; then
        echo "[${project_name}]: all ${total} required checks passed on ${branch} after ${waited}s."
        return 0
      fi
    fi

    sleep "${poll_interval}"
    waited=$((waited + poll_interval))
  done

  fail_with_recovery "required checks on ${branch} did not all pass within ${timeout}s (${passed} of ${total} passed, ${pending} not finished)."
  return 1
}

# Wait for the checks, then merge the pull request ourselves.
#
# Auto-merge is avoided on purpose: it only fires once branch protection is
# satisfied without counting a bypass, so with an App that bypasses the review
# rule it sits armed forever while the release reports success. Merging
# explicitly makes the outcome known here. The retries cover a rebase losing a
# race against another project's bump landing first; they are generous because
# several projects can release in one run and each bump rebases onto the last.
merge_pr() {
  local branch="${1}" project_name="${2}"
  local attempt attempts state

  wait_for_checks "${branch}" "${project_name}"

  attempts=8
  attempt=1
  while [ "${attempt}" -le "${attempts}" ]; do
    # A merge call can fail on the client after the server has merged, so a
    # merged pull request is success whatever the last attempt reported.
    state=$(gh pr view "${branch}" -R "${deployments_repo}" --json state --jq .state 2>/dev/null) || true
    if [ "${state}" = "MERGED" ]; then
      echo "[${project_name}]: ${branch} is merged."
      return 0
    fi
    if gh pr merge -R "${deployments_repo}" "${branch}" --rebase --delete-branch; then
      echo "[${project_name}]: merged ${branch}."
      return 0
    fi
    echo "[${project_name}]: merge attempt ${attempt}/${attempts} failed; retrying." >&2
    attempt=$((attempt + 1))
    sleep "${merge_retry_delay}"
  done

  state=$(gh pr view "${branch}" -R "${deployments_repo}" --json state --jq .state 2>/dev/null) || true
  if [ "${state}" = "MERGED" ]; then
    echo "[${project_name}]: ${branch} is merged."
    return 0
  fi
  fail_with_recovery "could not merge ${branch} after ${attempts} attempts."
  return 1
}

# Block until the bump is actually on main, or fail.
#
# A successful merge call is not proof the chart moved, and a release whose
# bump never lands is otherwise indistinguishable from one that shipped,
# because every job upstream has already reported success. Set
# BUMP_VERIFY_TIMEOUT=0 to skip the wait.
verify_landed() {
  local file_path="${1}" new_version="${2}" project_name="${3}"
  local timeout waited landed

  timeout="${BUMP_VERIFY_TIMEOUT:-600}"
  if [ "${timeout}" -eq 0 ]; then
    echo "[${project_name}]: verification disabled; not confirming ${new_version} reached main."
    return 0
  fi

  waited=0
  while [ "${waited}" -lt "${timeout}" ]; do
    landed=$(gh api "repos/${deployments_repo}/contents/${file_path}?ref=main" --jq .content 2>/dev/null \
      | tr -d '\r' | base64 -d 2>/dev/null \
      | sed -n 's/^appVersion:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' | head -1) || true
    if [ "${landed}" = "${new_version}" ]; then
      echo "[${project_name}]: confirmed ${file_path} on main is ${new_version} after ${waited}s."
      return 0
    fi
    sleep "${poll_interval}"
    waited=$((waited + poll_interval))
  done

  fail_with_recovery "${file_path} on main is still '${landed:-unknown}', not ${new_version}, after ${timeout}s. The image was published but nothing deploys it."
  return 1
}

# Point the branch at the current main tip, creating it if absent. Rebuilding
# rather than appending keeps a rerun idempotent and the diff a single commit.
reset_branch_to_main() {
  local branch="${1}" main_sha="${2}"

  if gh api "repos/${deployments_repo}/git/ref/heads/${branch}" >/dev/null 2>&1; then
    gh api -X PATCH "repos/${deployments_repo}/git/refs/heads/${branch}" \
      -f sha="${main_sha}" -F force=true >/dev/null
  else
    gh api -X POST "repos/${deployments_repo}/git/refs" \
      -f ref="refs/heads/${branch}" -f sha="${main_sha}" >/dev/null
  fi
}

update_file() {
  local file_path="${1}" new_version="${2}" project_name="${3}"
  local main_sha branch payload current file_sha before after changed removed open_prs

  main_sha=$(gh api "repos/${deployments_repo}/git/ref/heads/main" --jq .object.sha)
  # The deployments ruleset only accepts branches with a conventional prefix.
  branch="chore/${project_name}-appversion-${new_version}"

  payload=$(gh api "repos/${deployments_repo}/contents/${file_path}?ref=${main_sha}")
  # jq builds that open stdout in text mode terminate lines with CRLF; the stray
  # CR corrupts the blob sha and makes base64 reject the content outright.
  file_sha=$(printf '%s' "${payload}" | jq -r .sha | tr -d '\r')
  before=$(mktemp); after=$(mktemp)
  trap 'rm -f "${before}" "${after}"' RETURN
  printf '%s' "${payload}" | jq -r .content | tr -d '\r' | base64 -d > "${before}"

  # Fail loudly if the line is absent: otherwise sed is a no-op and the
  # misleading failure surfaces later as an empty commit.
  if ! grep -q '^appVersion:' "${before}"; then
    echo "Error: no 'appVersion:' line found in ${file_path}." >&2
    exit 1
  fi

  current=$(sed -n 's/^appVersion:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' "${before}" | head -1)
  if [ "${current}" = "${new_version}" ]; then
    echo "[${project_name}]: ${file_path} already pins ${new_version}; nothing to do."
    return 0
  fi

  sed "s/^appVersion: .*/appVersion: \"${new_version}\"/" "${before}" > "${after}"

  # Guard the blast radius of the sed: anything other than one appVersion line
  # means the chart's shape changed and this script should not be writing to it.
  removed=$(diff "${before}" "${after}" | grep '^<' || true)
  changed=$(printf '%s\n' "${removed}" | grep -c '^<' || true)
  if [ "${changed}" -ne 1 ] || ! printf '%s\n' "${removed}" | grep -q '^< appVersion:'; then
    echo "Error: expected exactly one changed line (appVersion) in ${file_path}, got ${changed}." >&2
    exit 1
  fi

  if [ "${BUMP_DRY_RUN:-0}" = "1" ]; then
    echo "[${project_name}]: dry run, would open ${branch} against ${deployments_repo}:"
    diff "${before}" "${after}" || true
    return 0
  fi

  reset_branch_to_main "${branch}" "${main_sha}"

  # Commit through the contents API so GitHub creates and signs the commit.
  gh api -X PUT "repos/${deployments_repo}/contents/${file_path}" \
    -f message="chore(${project_name}): update app version to version ${new_version}" \
    -f branch="${branch}" \
    -f sha="${file_sha}" \
    -f content="$(base64 -w0 "${after}")" >/dev/null

  open_prs=$(gh pr list -R "${deployments_repo}" --head "${branch}" --state open --json number --jq length)
  if [ "${open_prs}" -gt 0 ]; then
    echo "[${project_name}]: pull request already open for ${branch}; branch updated in place."
  else
    gh pr create -R "${deployments_repo}" --base main --head "${branch}" \
      --title "chore(${project_name}): update app version to version ${new_version}" \
      --body "Automated appVersion bump opened by a release pipeline.

| | |
|---|---|
| Chart | \`${file_path}\` |
| appVersion | \`${current}\` -> \`${new_version}\` |

This pull request changes **only** the \`appVersion\` line in \`${file_path}\`." >/dev/null \
      || { fail_with_recovery "could not open a pull request for ${branch}, which was pushed with the bump."; return 1; }
  fi
  pr_url=$(gh pr list -R "${deployments_repo}" --head "${branch}" --state open --json url --jq '.[0].url // empty') || true
  echo "[${project_name}]: pull request ${pr_url:-for ${branch}}"

  merge_pr "${branch}" "${project_name}"

  echo "[${project_name}]: appVersion in ${file_path} set to ${new_version} via pull request on ${branch}."
  verify_landed "${file_path}" "${new_version}" "${project_name}"
}

require_tools

if [ "${#}" -lt 3 ]; then
  echo "Usage: ${0} <file_path> <version_number> <project_name>"
  exit 1
fi

if [ -z "${deployments_repo}" ]; then
  echo "Error: BUMP_DEPLOYMENTS_REPO (owner/name) is required." >&2
  exit 1
fi

# The version arrives through command substitution, and a substitution that fails
# still leaves a well-formed call with an empty argument. Without this the chart
# gets an empty appVersion and the pull request looks like any other bump.
if [ -z "${2//[[:space:]]/}" ]; then
  echo "Error: refusing to set an empty appVersion in ${1}." >&2
  exit 1
fi

run_args="${1} ${2} ${3}"

if [ -n "${BUMP_TOKEN:-}" ]; then
  deployments_token="${BUMP_TOKEN}"
elif [ -n "${BUMP_APP_ID:-}" ] && [ -n "${BUMP_APP_PRIVATE_KEY:-}" ]; then
  deployments_token=$(mint_installation_token "${BUMP_APP_ID}" "${BUMP_APP_PRIVATE_KEY}" "${deployments_repo}")
else
  echo "Error: set BUMP_APP_ID + BUMP_APP_PRIVATE_KEY (a GitHub App; never GITHUB_TOKEN) or BUMP_TOKEN." >&2
  exit 1
fi

echo "::add-mask::${deployments_token}"
export GH_TOKEN="${deployments_token}"
export GH_HOST="${deployments_host}"

update_file "${1}" "${2}" "${3}"
