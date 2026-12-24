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
#   BUMP_ALLOW_DOWNGRADE   1 to explicitly allow a rollback to an older version.
#   BUMP_CHECKS_TIMEOUT    Seconds to wait for the required checks. Default: 900.
#   BUMP_VERIFY_TIMEOUT    Seconds to wait for the bump to land on main.
#                          Default: 600. 0 skips the check.
#   BUMP_VERIFY_ONLY       1 to mint the token, read the deployments repo with
#                          it and stop: a preflight a caller can run before it
#                          tags or pushes images. Chart, version and project
#                          arguments are then optional.
#   BUMP_POLL_INTERVAL     Seconds between polls (at least 1).     Default: 15
#   BUMP_MERGE_RETRY_DELAY Seconds between merge attempts (at least 1). Default: 15
#
# Requires gh, jq, curl, openssl and GNU base64. Every mutation goes through
# the API rather than a clone: the commit is then created server-side, signed
# by GitHub, which a signature-verifying deployments repo requires.

set -euo pipefail

# Take the credentials out of the environment before any child process starts,
# so gh, curl and openssl never inherit them.
app_private_key="${BUMP_APP_PRIVATE_KEY:-}"
static_token="${BUMP_TOKEN:-}"
unset BUMP_APP_PRIVATE_KEY BUMP_TOKEN

deployments_repo="${BUMP_DEPLOYMENTS_REPO:-}"
deployments_host="${BUMP_DEPLOYMENTS_HOST:-github.com}"

# A zero or garbled interval would turn every wait loop into a busy spin that
# never reaches its timeout.
clamp_interval() {
  if [[ "${1}" =~ ^[0-9]+$ ]] && [ "${1}" -ge 1 ]; then
    printf '%s' "${1}"
  else
    printf '1'
  fi
}
poll_interval=$(clamp_interval "${BUMP_POLL_INTERVAL:-15}")
merge_retry_delay=$(clamp_interval "${BUMP_MERGE_RETRY_DELAY:-15}")

# Set once the pull request exists so every failure after that can point at it.
pr_url=""
run_args=""

require_tools() {
  local tool
  for tool in gh jq base64 curl openssl python3; do
    command -v "${tool}" >/dev/null 2>&1 || {
      echo "Error: ${tool} is required but was not found on PATH." >&2
      exit 1
    }
  done
}

base64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# One GitHub API call authenticated as the App. The JWT travels on stdin, never
# in argv where any process on the runner could read it. Sets app_status and
# app_body.
app_request() {
  local method="${1}" url="${2}" data="${3:-}"
  local -a args=(-sS -w '\n%{http_code}' -X "${method}" -H @- -H "Accept: application/vnd.github+json")
  local out

  [ -z "${data}" ] || args+=(-d "${data}")
  out=$(printf 'Authorization: Bearer %s\n' "${jwt}" | curl "${args[@]}" "${url}" 2>/dev/null) || out=$'\n000'
  app_status="${out##*$'\n'}"
  app_body="${out%$'\n'*}"
}

# The status and message GitHub returned, so a bad key, a missing installation
# and a missing permission read differently.
report_app_error() {
  local what="${1}" msg
  msg=$(printf '%s' "${app_body}" | jq -r '.message // empty' 2>/dev/null | tr -d '\r\n') || true
  if [ "${app_status}" = "000" ]; then
    echo "Error: ${what}: no response from the GitHub API." >&2
  else
    echo "Error: ${what}: HTTP ${app_status}: ${msg:-no message in the response}" >&2
  fi
}

# Mint a short-lived installation token scoped to the deployments repo. Done at
# the moment of use: release builds run long, and a token minted at job start
# can expire before the bump.
mint_installation_token() {
  local app_id="${1}" key="${2}" repo="${3}"
  local api_url="${GITHUB_API_URL:-https://api.${deployments_host}}"
  local now jwt inst_id request app_status app_body

  now=$(date +%s)
  # iat is backdated to tolerate clock skew; exp stays under GitHub's 10 minute cap.
  jwt="$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | base64url).$(printf '{"iat":%s,"exp":%s,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "${app_id}" | base64url)"
  jwt="${jwt}.$(printf '%s' "${jwt}" | openssl dgst -sha256 -sign <(printf '%s' "${key}") -binary | base64url)"
  echo "::add-mask::${jwt}" >&2

  app_request GET "${api_url}/repos/${repo}/installation"
  if [ "${app_status:0:1}" != "2" ]; then
    report_app_error "could not read the App installation on ${repo}"
    return 1
  fi
  inst_id=$(printf '%s' "${app_body}" | jq -r '.id // empty')
  [ -n "${inst_id}" ] || { echo "Error: no App installation found for ${repo} (is the App installed on it?)." >&2; return 1; }

  request=$(jq -n --arg repo "${repo#*/}" '{repositories: [$repo], permissions: {contents: "write", pull_requests: "write"}}')
  app_request POST "${api_url}/app/installations/${inst_id}/access_tokens" "${request}"
  if [ "${app_status:0:1}" != "2" ]; then
    report_app_error "could not mint an installation token for ${repo}"
    return 1
  fi
  printf '%s' "${app_body}" | jq -r '.token // empty'
}

# Report a failure with the way out: the bump is not deployed until its pull
# request merges, and the image is already published by then.
fail_with_recovery() {
  echo "Error: ${1}" >&2
  if [ -n "${pr_url}" ]; then
    echo "       Pull request: ${pr_url}" >&2
    echo "       Recover: merge ${pr_url} by hand, or rerun the bump-app-version step (${run_args})." >&2
  else
    echo "       Recover: fix the cause above and rerun the bump-app-version step (${run_args})." >&2
  fi
  return 1
}

# Compare strict SemVer values without shell integer overflow. Build metadata
# does not affect precedence; numeric prerelease identifiers sort numerically.
compare_versions() {
  python3 - "${1}" "${2}" <<'PY'
import re
import sys

pattern = re.compile(r"^v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$")

def parse(value):
    match = pattern.fullmatch(value)
    if not match:
        raise ValueError(value)
    major, minor, patch, prerelease = match.groups()
    ids = None if prerelease is None else prerelease.split(".")
    if ids and any(part.isdigit() and len(part) > 1 and part[0] == "0" for part in ids):
        raise ValueError(value)
    return (int(major), int(minor), int(patch)), ids

def compare(left, right):
    if left[0] != right[0]:
        return (left[0] > right[0]) - (left[0] < right[0])
    a, b = left[1], right[1]
    if a is None or b is None:
        return 0 if a is b else (1 if a is None else -1)
    for x, y in zip(a, b):
        if x == y:
            continue
        xn, yn = x.isdigit(), y.isdigit()
        if xn and yn:
            return (int(x) > int(y)) - (int(x) < int(y))
        if xn != yn:
            return -1 if xn else 1
        return (x > y) - (x < y)
    return (len(a) > len(b)) - (len(a) < len(b))

try:
    print(compare(parse(sys.argv[1]), parse(sys.argv[2])))
except ValueError:
    sys.exit(2)
PY
}

chart_version() {
  local value="${1}"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  if [ "${value:0:1}" = '"' ] && [ "${value: -1}" = '"' ]; then
    value="${value:1:${#value}-2}"
  elif [ "${value:0:1}" = "'" ] && [ "${value: -1}" = "'" ]; then
    value="${value:1:${#value}-2}"
  fi
  printf '%s' "${value}"
}

# Wait until the pull request's head is the commit the contents API just
# returned. Reading checks any earlier would judge the previous head of a
# reused branch and could merge a bump nobody has checked.
wait_for_head() {
  local branch="${1}" commit_sha="${2}"
  local timeout waited head

  timeout="${BUMP_CHECKS_TIMEOUT:-900}"
  waited=0
  while [ "${waited}" -lt "${timeout}" ]; do
    head=$(gh pr view "${branch}" -R "${deployments_repo}" --json headRefOid --jq .headRefOid 2>/dev/null) || true
    [ "${head}" != "${commit_sha}" ] || return 0
    sleep "${poll_interval}"
    waited=$((waited + poll_interval))
  done
  fail_with_recovery "the pull request head on ${branch} never reached the bump commit within ${timeout}s."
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
  local timeout waited required checks states total passed pending any_failed

  required=$(gh api "repos/${deployments_repo}/rules/branches/main" \
    --jq '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context] | unique' 2>/dev/null) || true
  total=$(printf '%s' "${required:-[]}" | jq 'length' 2>/dev/null || echo 0)
  if [ "${total}" -eq 0 ]; then
    fail_with_recovery "could not read the required status checks of ${deployments_repo} main; refusing to merge unverified."
    return 1
  fi

  timeout="${BUMP_CHECKS_TIMEOUT:-900}"
  waited=0
  passed=0; pending="${total}"

  while [ "${waited}" -lt "${timeout}" ]; do
    # A transient gh failure must read as "not ready yet": the timeout bounds it.
    checks=$(gh pr checks "${branch}" -R "${deployments_repo}" --json name,bucket 2>/dev/null) || true
    checks=${checks:-[]}
    # Any reported check that failed blocks the merge, required or not: a
    # failure the ruleset does not name still says the change is not good.
    # "cancel" counts as a failure: nobody knows whether the change is good.
    any_failed=$(printf '%s' "${checks}" | jq -r '[.[] | select(.bucket == "fail" or .bucket == "cancel") | .name] | join(", ")' 2>/dev/null) || true
    if [ -n "${any_failed}" ]; then
      fail_with_recovery "check(s) failed on ${branch}: ${any_failed}; refusing to merge the bump."
      return 1
    fi
    # "skipping" counts as a pass: several jobs skip on every pull request by
    # design. A context with no check yet is "missing".
    states=$(jq -c -n --argjson req "${required}" --argjson checks "${checks}" '
      [ $req[] as $r
        | ($checks | map(select(.name == $r))) as $m
        | if ($m | length) == 0 then "missing"
          elif any($m[]; .bucket == "pending") then "pending"
          else "pass" end ]' 2>/dev/null) || true
    if [ -n "${states}" ]; then
      passed=$(printf '%s' "${states}" | jq '[.[] | select(. == "pass")] | length')
      pending=$((total - passed))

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
  local branch="${1}" project_name="${2}" commit_sha="${3}"
  local attempt attempts state

  wait_for_head "${branch}" "${commit_sha}"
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
    if gh pr merge -R "${deployments_repo}" "${branch}" --rebase --delete-branch --match-head-commit "${commit_sha}"; then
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
  local timeout waited landed landed_raw

  timeout="${BUMP_VERIFY_TIMEOUT:-600}"
  if [ "${timeout}" -eq 0 ]; then
    echo "[${project_name}]: verification disabled; not confirming ${new_version} reached main."
    return 0
  fi

  waited=0
  while [ "${waited}" -lt "${timeout}" ]; do
    landed_raw=$(gh api "repos/${deployments_repo}/contents/${file_path}?ref=main" --jq .content 2>/dev/null \
      | tr -d '\r' | base64 -d 2>/dev/null \
      | sed -n 's/^appVersion:[[:space:]]*//p' | head -1) || true
    landed=$(chart_version "${landed_raw}")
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
  local main_sha branch payload current file_sha before after removed added delta open_prs commit_sha
  local comparison pending open_branches candidate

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

  current=$(chart_version "$(sed -n 's/^appVersion:[[:space:]]*//p' "${before}" | head -1)")
  comparison=$(compare_versions "${new_version#v}" "${current#v}") || {
    echo "Error: cannot compare requested version '${new_version}' with chart appVersion '${current}' in ${file_path}; both must be valid semantic versions." >&2
    return 1
  }
  if [ "${comparison}" -lt 0 ] && [ "${BUMP_ALLOW_DOWNGRADE:-0}" != "1" ]; then
    echo "Error: refusing to downgrade ${file_path} from '${current}' to '${new_version}'. Set BUMP_ALLOW_DOWNGRADE=1 to allow a rollback." >&2
    return 1
  fi

  if [ "${BUMP_ALLOW_DOWNGRADE:-0}" != "1" ]; then
    open_branches=$(gh pr list -R "${deployments_repo}" --state open --limit 1000 --json headRefName --jq '.[].headRefName') || {
      echo "Error: could not inspect open pull requests in ${deployments_repo}; refusing to compare against an unknown pending version." >&2
      return 1
    }
    while IFS= read -r candidate; do
      [[ "${candidate}" == "chore/${project_name}-appversion-"* ]] || continue
      candidate="${candidate#chore/"${project_name}"-appversion-}"
      pending=$(compare_versions "${new_version#v}" "${candidate#v}") || {
        echo "Error: cannot compare requested version '${new_version}' with open bump version '${candidate}' on ${deployments_repo}; refusing to guess." >&2
        return 1
      }
      if [ "${pending}" -lt 0 ]; then
        echo "Error: refusing version '${new_version}'; open bump pull request targets newer version '${candidate}'." >&2
        return 1
      fi
    done <<< "${open_branches}"
  fi

  # Exact match, not equal precedence: the value is an image tag, so v1.0.0 and
  # 1.0.0 name different images.
  if [ "${current}" = "${new_version}" ]; then
    echo "[${project_name}]: ${file_path} already pins ${new_version}; nothing to do."
    return 0
  fi

  # The version reaches awk through the environment, never through the program
  # text, so no value can change what the edit does.
  NEW_VERSION="${new_version}" awk '/^appVersion:/ { print "appVersion: \"" ENVIRON["NEW_VERSION"] "\""; next } { print }' "${before}" > "${after}"

  # Guard the blast radius of the edit: anything other than exactly one
  # appVersion line replaced by one appVersion line means the chart's shape
  # changed and this script should not be writing to it.
  delta=$(diff "${before}" "${after}" || true)
  removed=$(printf '%s\n' "${delta}" | grep -c '^<' || true)
  added=$(printf '%s\n' "${delta}" | grep -c '^>' || true)
  if [ "${removed}" -ne 1 ] || [ "${added}" -ne 1 ] \
    || ! printf '%s\n' "${delta}" | grep -q '^< appVersion:' \
    || ! printf '%s\n' "${delta}" | grep -q '^> appVersion:'; then
    echo "Error: expected exactly one appVersion line replaced in ${file_path}, got ${removed} removed and ${added} added." >&2
    exit 1
  fi

  if [ "${BUMP_DRY_RUN:-0}" = "1" ]; then
    echo "[${project_name}]: dry run, would open ${branch} against ${deployments_repo}:"
    diff "${before}" "${after}" || true
    return 0
  fi

  reset_branch_to_main "${branch}" "${main_sha}"

  # Commit through the contents API so GitHub creates and signs the commit.
  commit_sha=$(gh api -X PUT "repos/${deployments_repo}/contents/${file_path}" \
    -f message="chore(${project_name}): update app version to version ${new_version}" \
    -f branch="${branch}" \
    -f sha="${file_sha}" \
    -f content="$(base64 < "${after}" | tr -d '\n')" \
    --jq .commit.sha)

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

  merge_pr "${branch}" "${project_name}" "${commit_sha}"

  echo "[${project_name}]: appVersion in ${file_path} set to ${new_version} via pull request on ${branch}."
  verify_landed "${file_path}" "${new_version}" "${project_name}"
}

require_tools

verify_only="${BUMP_VERIFY_ONLY:-0}"
file_arg="${1:-}"
version_arg="${2:-}"
project_arg="${3:-}"

# Everything below is validated before the first API call. These values end up
# in URLs, branch names, commit messages and a file edit, so each is held to a
# narrow alphabet rather than escaped.
invalid() { echo "Error: invalid ${1}: ${2}" >&2; exit 1; }

[[ "${deployments_repo}" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] \
  || invalid "BUMP_DEPLOYMENTS_REPO" "expected owner/name"
for timeout_var in BUMP_CHECKS_TIMEOUT BUMP_VERIFY_TIMEOUT; do
  [[ "${!timeout_var:-0}" =~ ^[0-9]+$ ]] || invalid "${timeout_var}" "expected whole seconds"
done

if [ "${verify_only}" != "1" ]; then
  if [ "${#}" -lt 3 ]; then
    echo "Usage: ${0} <file_path> <version_number> <project_name>"
    exit 1
  fi
  [[ "${version_arg}" =~ ^[0-9A-Za-z][0-9A-Za-z.+_-]*$ ]] \
    || invalid "version" "expected letters, digits, '.', '+', '_' or '-', starting with a letter or digit"
  [[ "${project_arg}" =~ ^[a-z0-9][a-z0-9._-]*$ ]] \
    || invalid "project name" "expected lowercase letters, digits, '.', '_' or '-'"
  if [[ "${file_arg}" == *..* || "${file_arg}" == /* ]] \
    || ! [[ "${file_arg}" =~ ^[A-Za-z0-9._/-]+$ ]] \
    || ! [[ "${file_arg}" =~ (^|/)Chart\.yaml$ ]]; then
    invalid "chart path" "expected a relative path ending in Chart.yaml, without '..'"
  fi
fi

run_args="chart-path=${file_arg} version=${version_arg} project-name=${project_arg}"

if [ -n "${static_token}" ]; then
  deployments_token="${static_token}"
elif [ -n "${BUMP_APP_ID:-}" ] && [ -n "${app_private_key}" ]; then
  deployments_token=$(mint_installation_token "${BUMP_APP_ID}" "${app_private_key}" "${deployments_repo}") \
    || { fail_with_recovery "could not obtain a deployments token."; exit 1; }
  [ -n "${deployments_token}" ] || { fail_with_recovery "the token response carried no token."; exit 1; }
else
  echo "Error: set BUMP_APP_ID + BUMP_APP_PRIVATE_KEY (a GitHub App; never GITHUB_TOKEN) or BUMP_TOKEN." >&2
  exit 1
fi
unset app_private_key static_token

echo "::add-mask::${deployments_token}"
export GH_TOKEN="${deployments_token}"
export GH_HOST="${deployments_host}"

if [ "${verify_only}" = "1" ]; then
  gh api "repos/${deployments_repo}" >/dev/null \
    || { fail_with_recovery "the minted token cannot read ${deployments_repo}."; exit 1; }
  echo "verify-only: minted a token and read ${deployments_repo}; nothing changed."
  exit 0
fi

update_file "${file_arg}" "${version_arg}" "${project_arg}"
