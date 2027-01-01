#!/usr/bin/env bash
# Applies ruleset exports to GitHub. Requires gh (authenticated with admin on
# the target repository) and jq.
#
# Rulesets are managed as code: edit the JSON, merge via PR, then run this
# script. Applying is a separate, manual, post-merge step — merging the JSON
# changes nothing on its own.
#
#   ./apply.sh --dry-run                         # diff every export against live
#   ./apply.sh                                   # this checkout's repo, from this directory
#   ./apply.sh --repo jdwlabs/platform \
#              --dir ../../../platform/.github/rulesets
#   ./apply.sh --all --workspace ~/projects/jdwlabs
#
# Read docs/rulesets.md before renaming a required check. Changing a job name
# needs a three-step sequence across this script and a pull request, and the
# window between steps is one in which those checks are not enforced.
#
# The target repository defaults to whatever `origin` points at, so a copy of
# this script is correct wherever it is checked out. It used to be a hardcoded
# string, which meant each repository needed its own copy; `--repo` and `--dir`
# replace that, and one copy can now drive every repository.
#
# Every repository's exports are its own. Required status checks name that
# repository's CI jobs, and the four repositories legitimately require between
# 4 and 13 different contexts — so broadcasting one repository's `baseline.json`
# to another would delete the contexts it does not know about. Each export
# records the repository it came from in its `source` field, and applying a file
# to any other repository is refused unless `--force` says otherwise. `--all`
# walks a workspace of checkouts and applies each repository's *own* directory,
# never this one's.
#
# Matching, in order: the `id` embedded in the export if that id still exists on
# the target (PUT), else a ruleset on the target with the same `name` (PUT),
# else create (POST). Name matching is what makes an apply to a repository whose
# ids this file does not carry idempotent — without it, a second "Baseline"
# would be created alongside the existing one.
#
# Only GitHub answering "404 not found" for an id moves on to the name, and only
# a complete list without that name leads to a create. Any other failed or
# unusable read stops the run before the first write, because guessing would
# decide between overwriting and creating. So do two live rulesets with one
# name, two files that would write the same ruleset, and two files that end
# with one name where either creates or renames. Names are compared without
# regard to case; a live name that differs only in case stops the run as well.
# So does a rename onto a live ruleset that no file manages, and a new file that
# takes the name another file is renaming away from: do that in two runs. An id
# must be a positive whole number, and the list of live rulesets, read before one
# is matched by name or renamed, must hold every ruleset that was read by id.
#
# A write that fails stops the run, and so does Ctrl-C. What was written before
# stays written, and the message lists it and what is left.
#
#
# The whole run is planned before anything is written: every file is parsed,
# every target resolved and every export diffed against the ruleset in force,
# and any refusal aborts before the first write. A run that stopped halfway
# would leave some repositories reconciled and others not, which is the state
# hardest to notice and hardest to undo. Exports already identical to live are
# reported and skipped rather than rewritten.
#
# A change that removes a required status check, lowers the approval count,
# drops a rule or stops enforcing is refused unless `--allow-weakening` says it
# is deliberate. Step 1 of the rename sequence in docs/rulesets.md is exactly
# such a change, so that flag is part of the documented procedure rather than an
# escape hatch — it exists to make the weakening a thing someone typed.
#
# Re-export after any out-of-band UI change with:
#   gh api repos/<owner>/<repo>/rulesets/<id> | jq . > <name>.json
#
# jq emits CRLF on Windows; pipe through `tr -d '\r'` when re-exporting there,
# or the whole file reads as changed on the next diff.

set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POLICY="$DIR/org-policy.json"

# Fields GitHub returns but rejects or ignores on write. Stripping them from
# both sides is what makes a live-versus-committed diff mean something: without
# it every export differs by its own timestamps.
STRIP_READONLY='del(.id, .node_id, .source, .source_type, .created_at, .updated_at, .current_user_can_bypass, ._links)'

DRY_RUN=no
FORCE=no
ALL=no
ALLOW_WEAKENING=no
WORKSPACE=""
APPLY_DIR=""
REPOS=()

WORK=""
cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }
trap cleanup EXIT

die() {
  echo "apply.sh: $*" >&2
  exit 2
}

usage() {
  sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# The repository `origin` points at, so the default target follows the checkout
# rather than a string that has to be edited per copy.
repo_from_origin() {
  local url
  url=$(git -C "$DIR" remote get-url origin 2>/dev/null) || return 1
  printf '%s\n' "$url" | sed -E 's#^.*github\.com[:/]##; s#\.git$##'
}

# A value that looks like an option is one: taken as a value, a --dry-run would
# be swallowed and the run would be real.
need_value() {
  local option=$1 count=$2 value=$3 what=$4
  [[ $count -ge 2 && -n $value && $value != -* ]] || die "$option needs $what. Nothing was changed."
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=yes ;;
    --force) FORCE=yes ;;
    --all) ALL=yes ;;
    --allow-weakening) ALLOW_WEAKENING=yes ;;
    --repo)
      need_value "$1" $# "${2-}" "an <owner>/<repo> argument"
      REPOS+=("$2"); shift ;;
    --dir)
      need_value "$1" $# "${2-}" "a directory argument"
      APPLY_DIR="$2"; shift ;;
    --workspace)
      need_value "$1" $# "${2-}" "a directory argument"
      WORKSPACE="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done

# Ignored otherwise, and the run would write to this checkout's repository.
[ -z "$WORKSPACE" ] || [ "$ALL" = yes ] || die "--workspace only works with --all. Nothing was changed."

command -v gh >/dev/null 2>&1 || die "gh is not installed"
command -v jq >/dev/null 2>&1 || die "jq is not installed"

WORK=$(mktemp -d)

# The plan, one entry per export, built in full before anything is written.
PLAN_REPO=()
PLAN_FILE=()
PLAN_NAME=()
PLAN_METHOD=()
PLAN_ENDPOINT=()
PLAN_MATCH=()
PLAN_VERDICT=()   # create | change | unchanged
PLAN_DIFF=()      # path to the unified diff, empty for create/unchanged
PLAN_WEAKENS=()   # newline-separated reasons, empty when nothing is weakened

# Protections the committed export drops relative to what is live. Anything
# listed here makes the branch easier to push to after the apply than before.
# shellcheck disable=SC2016  # a jq program: $live and $new are jq bindings
weakening_filter='
  def contexts: [.rules[]? | select(.type == "required_status_checks")
                 | .parameters.required_status_checks[]? | .context];
  def approvals: [.rules[]? | select(.type == "pull_request")
                  | .parameters.required_approving_review_count // 0] | max;
  def types: [.rules[]?.type];
  . as $new
  | $live
  | [
      (((.  | contexts) - ($new | contexts))[] | "no longer requires the check: \(.)"),
      (((.  | types)    - ($new | types))[]    | "no longer has the rule: \(.)"),
      (if (.  | approvals) != null and ($new | approvals) != null
          and ($new | approvals) < (. | approvals)
       then "lowers required approvals from \(. | approvals) to \($new | approvals)"
       else empty end),
      (if .enforcement == "active" and $new.enforcement != "active"
       then "stops enforcing: active -> \($new.enforcement)"
       else empty end)
    ][]
'

# Returns 1 only when GitHub says there is no such ruleset. Every other failure
# ends the run here.
read_ruleset() {
  local repo=$1 id=$2 out=$3
  if gh api "repos/$repo/rulesets/$id" >"$out" 2>"$WORK/err"; then
    jq -es --argjson id "$id" 'length == 1 and .[0].id == $id' "$out" >/dev/null 2>&1 \
      || die "could not read ruleset $id of $repo: the answer is empty or is not that ruleset. Nothing was written."
    return 0
  fi
  ! grep -q '(HTTP 404)' "$WORK/err" || return 1
  die "could not read ruleset $id of $repo: $(cat "$WORK/err"). Nothing was written."
}

# Reads the repository's rulesets into LIVE_LIST, once per repository. Not run in a
# subshell, so that die ends the run.
declare -A LIST_OF=()
list_rulesets() {
  local repo=$1
  LIVE_LIST=${LIST_OF[$repo]:-}
  [ -z "$LIVE_LIST" ] || return 0
  LIVE_LIST="$WORK/list.${#LIST_OF[@]}"
  # Every page: a name missing from a partial list would be created twice.
  gh api --paginate "repos/$repo/rulesets?includes_parents=false&per_page=100" >"$LIVE_LIST" 2>"$WORK/err" \
    || die "could not list the rulesets of $repo: $(cat "$WORK/err"). Nothing was written."
  jq -es 'length > 0 and all(.[]; type == "array"
      and all(.[]; (.id | type) == "number" and (.name | type) == "string"
                   and (.source_type | type) == "string"))' "$LIVE_LIST" >/dev/null 2>&1 \
    || die "could not list the rulesets of $repo: the answer is empty or is not a list of rulesets. Nothing was written."
  LIST_OF[$repo]=$LIVE_LIST
}

# Sets LIVE_ID to the id of the repository's own ruleset of that name, or to
# nothing when there is none.
find_by_name() {
  local repo=$1 name=$2
  list_rulesets "$repo"
  # shellcheck disable=SC2016  # $n is a jq binding
  local same='add | map(select((.name | ascii_downcase) == ($n | ascii_downcase) and .source_type == "Repository"))'
  LIVE_ID=$(jq -rs --arg n "$name" "$same"' | map(.id | floor | tostring) | join(" ")' "$LIVE_LIST")
  LIVE_ID=${LIVE_ID%$'\r'}
  [[ $LIVE_ID != *" "* ]] \
    || die "$repo has more than one ruleset named \"$name\" (ids $LIVE_ID), so which one to write is unknown. Nothing was written."
  [ -z "$LIVE_ID" ] || jq -es --arg n "$name" "$same"' | .[0].name == $n' "$LIVE_LIST" >/dev/null \
    || die "$repo has a ruleset (id $LIVE_ID) whose name differs from \"$name\" only in case. Nothing was written."
}

# What one directory's plan says about the live rulesets, checked against the
# list once every file has been read.
check_against_list() {
  local repo=$1 id
  [ -n "${LIST_OF[$repo]:-}" ] || [ ${#RENAMES[@]} -gt 0 ] || return 0
  list_rulesets "$repo"
  local listed
  listed=" $(jq -rs 'add | map(.id | floor | tostring) | join(" ")' "$LIVE_LIST") "
  listed=${listed//$'\r'/}
  for id in "${!MANAGED[@]}"; do
    [[ $listed == *" $id "* ]] \
      || die "${MANAGED[$id]}: ruleset $id of $repo was read, but the list of live rulesets does not have it, so the list is incomplete. Nothing was written."
  done
  local new_name other
  for id in "${!RENAMES[@]}"; do
    new_name=${RENAMES[$id]}
    while IFS= read -r other; do
      other=${other%$'\r'}
      [ -z "$other" ] || [ -n "${MANAGED[$other]:-}" ] \
        || die "${MANAGED[$id]}: renaming to \"$new_name\" would leave $repo with two rulesets of that name: ruleset $other has it and no file manages it. Nothing was written."
    done < <(jq -rs --arg n "$new_name" \
      'add[] | select((.name | ascii_downcase) == ($n | ascii_downcase)) | .id | floor' "$LIVE_LIST")
  done
}

# Refuses two files that would write one ruleset. When one renames it by id and
# the other, matched only by name, takes the name it is leaving, says how to get
# there. Two files with one id are a mistake, not that.
refuse_shared_target() {
  local first=$1 first_by=$2 first_to=$3 second=$4 second_by=$5 second_to=$6 from=$7 endpoint=$8
  local renamer="" taker to
  if [ "$first_by" = id ] && [ "$second_by" = name ]; then
    renamer=$first to=$first_to taker=$second
  elif [ "$second_by" = id ] && [ "$first_by" = name ]; then
    renamer=$second to=$second_to taker=$first
  fi
  if [ -n "$renamer" ] && [ "${from,,}" != "${to,,}" ]; then
    die "$renamer renames the ruleset \"$from\" to \"$to\", and $taker takes the name \"$from\". Do it in two runs: first with $taker moved out of the directory, then with it back. Nothing was written."
  fi
  die "$second and $first would both PUT $endpoint. Nothing was written."
}

# What each planned write targets, so that no two files share one.
declare -A PLANNED=() PLANNED_BY=() PLANNED_TO=()
# For the directory being planned: the file that writes each id, and the new name
# of each id that is renamed.
declare -A MANAGED=() RENAMES=()
# Per repository and lower-cased name: the first file with it, and whether that
# file creates it, renames to it or keeps it.
declare -A NAMED_BY=() NAMED_KIND=()

plan_dir_for_repo() {
  local repo=$1 dir=$2
  [ -d "$dir" ] || die "$dir: not a directory"
  MANAGED=() RENAMES=()

  local found=no file
  for file in "$dir"/*.json; do
    [ -e "$file" ] || continue

    # -s so that an empty or half-written file is not passed over as "no target".
    jq -es 'length == 1 and (.[0] | type == "object")' "$file" >/dev/null 2>&1 \
      || die "${file}: not valid JSON"

    # The one file here that is configuration. Anything else without a `target`
    # is a broken export, and skipping it would report a clean run.
    [ "${file##*/}" != org-policy.json ] || continue
    local target
    target=$(jq -r '.target // empty' "$file"); target=${target%$'\r'}
    [ -n "$target" ] || die "${file}: no \"target\", so it is not a ruleset export. Nothing was written."
    found=yes

    local name id source
    # A jq that ends lines with CRLF would leave the CR on the value, and nothing
    # would then match what GitHub holds.
    name=$(jq -r '.name // empty' "$file"); name=${name%$'\r'}
    jq -e '.id == null or (.id | type == "number" and . > 0 and . == floor
        and . <= 9007199254740991)' "$file" >/dev/null 2>&1 \
      || die "${file}: \"id\" is not a positive whole number"
    # floor: 1 and 1.0 are one ruleset.
    id=$(jq -r '.id // empty | floor' "$file"); id=${id%$'\r'}
    source=$(jq -r '.source // empty' "$file"); source=${source%$'\r'}
    [ -n "$name" ] || die "${file}: has a \"target\" but no \"name\" — it cannot be matched against anything live"

    # Refusing rather than skipping: a broadcast that silently dropped the
    # exports it should not have applied would report a clean run over a
    # repository it never touched.
    if [ -n "$source" ] && [ "$source" != "$repo" ] && [ "$FORCE" = no ]; then
      die "${file##*/} was exported from $source, not $repo. Applying it here would overwrite that repository's own rules with another's — including required status checks naming CI jobs that do not exist here. Point --dir at $repo's own rulesets directory, or pass --force if replacing them is the intent."
    fi

    local slot=${#PLAN_REPO[@]}
    local live="$WORK/live.$slot.json"
    local method endpoint match verdict="" diff="" weakens=""

    if [ -n "$id" ] && read_ruleset "$repo" "$id" "$live"; then
      method=PUT; endpoint="repos/$repo/rulesets/$id"; match="id $id"
    else
      find_by_name "$repo" "$name"
      if [ -n "$LIVE_ID" ]; then
        read_ruleset "$repo" "$LIVE_ID" "$live" \
          || die "ruleset $LIVE_ID of $repo is listed as \"$name\" but reading it says not found. Nothing was written."
        method=PUT; endpoint="repos/$repo/rulesets/$LIVE_ID"; match="name \"$name\" (id $LIVE_ID)"
      else
        method=POST; endpoint="repos/$repo/rulesets"; match="no live ruleset named \"$name\""
        rm -f "$live"
      fi
    fi

    local kind=create
    if [ "$method" = PUT ]; then
      local live_name
      live_name=$(jq -r '.name // ""' "$live"); live_name=${live_name%$'\r'}
      [ -z "${PLANNED[$endpoint]:-}" ] \
        || refuse_shared_target "${PLANNED[$endpoint]}" "${PLANNED_BY[$endpoint]}" "${PLANNED_TO[$endpoint]}" \
          "${file##*/}" "${match%% *}" "$name" "$live_name" "$endpoint"
      PLANNED[$endpoint]=${file##*/}
      PLANNED_BY[$endpoint]=${match%% *}
      PLANNED_TO[$endpoint]=$name
      MANAGED[${endpoint##*/}]=${file##*/}
      [ "$live_name" = "$name" ] || RENAMES[${endpoint##*/}]=$name
      kind=keep
      [ "$live_name" = "$name" ] || kind=rename
    fi

    local name_key="$repo ${name,,}"
    if [ -z "${NAMED_BY[$name_key]:-}" ]; then
      NAMED_BY[$name_key]=${file##*/}
      NAMED_KIND[$name_key]=$kind
    elif [ "$kind" != keep ] || [ "${NAMED_KIND[$name_key]}" != keep ]; then
      die "${NAMED_BY[$name_key]} and ${file##*/} would leave $repo with two rulesets named \"$name\". Nothing was written."
    fi

    if [ "$method" = POST ]; then
      verdict=create
    else
      diff="$WORK/diff.$slot.txt"
      if diff -u \
        --label "live   $endpoint" <(jq -S "$STRIP_READONLY" "$live") \
        --label "commit ${file##*/}" <(jq -S "$STRIP_READONLY" "$file") \
        >"$diff"; then
        verdict=unchanged
        diff=""
      else
        verdict=change
        weakens=$(jq -r --slurpfile l <(jq "$STRIP_READONLY" "$live") \
          '$l[0] as $live | '"$weakening_filter" "$file")
      fi
    fi

    PLAN_REPO+=("$repo")
    PLAN_FILE+=("$file")
    PLAN_NAME+=("$name")
    PLAN_METHOD+=("$method")
    PLAN_ENDPOINT+=("$endpoint")
    PLAN_MATCH+=("$match")
    PLAN_VERDICT+=("$verdict")
    PLAN_DIFF+=("$diff")
    PLAN_WEAKENS+=("$weakens")
  done

  check_against_list "$repo"

  # An empty directory is not a clean run. Nothing was applied and the caller
  # would otherwise read the exit code as everything being in place.
  [ "$found" = yes ] || die "$dir contains no ruleset exports (no *.json with a \"target\" field)"
}

if [ "$ALL" = yes ]; then
  [ ${#REPOS[@]} -eq 0 ] || die "--all and --repo are mutually exclusive"
  [ -z "$APPLY_DIR" ] || die "--all and --dir are mutually exclusive: --all resolves each repository's own directory"
  [ -n "$WORKSPACE" ] || die "--all needs --workspace <dir>, the parent directory holding a checkout of each repository"
  [ -f "$POLICY" ] || die "$POLICY: not found — --all reads the repository list from it"

  owner=$(jq -r '.owner' "$POLICY"); owner=${owner%$'\r'}
  mapfile -t names < <(jq -r '.repos[]' "$POLICY" | sed 's/\r$//')
  [ ${#names[@]} -gt 0 ] || die "$POLICY declares no repositories"

  for short in "${names[@]}"; do
    rulesets="$WORKSPACE/$short/.github/rulesets"
    if [ ! -d "$rulesets" ]; then
      die "$rulesets: not found. --all applies each repository's own exports, so every repository in $POLICY needs a checkout under $WORKSPACE."
    fi
    plan_dir_for_repo "$owner/$short" "$rulesets"
  done
else
  if [ ${#REPOS[@]} -eq 0 ]; then
    default_repo=$(repo_from_origin) \
      || die "cannot read the origin remote of $DIR — pass --repo <owner>/<repo>"
    [ -n "$default_repo" ] || die "origin remote of $DIR is not a github.com URL — pass --repo <owner>/<repo>"
    REPOS=("$default_repo")
  fi
  [ -n "$APPLY_DIR" ] || APPLY_DIR="$DIR"

  for repo in "${REPOS[@]}"; do
    plan_dir_for_repo "$repo" "$APPLY_DIR"
  done
fi

[ ${#PLAN_REPO[@]} -gt 0 ] || die "nothing to do: no ruleset exports were found"

# Every weakening in one message. Reporting them one at a time would have the
# operator re-run to discover the next.
weakening_report=""
for i in "${!PLAN_REPO[@]}"; do
  [ -n "${PLAN_WEAKENS[$i]}" ] || continue
  weakening_report+="  ${PLAN_REPO[$i]}  ${PLAN_FILE[$i]##*/}"$'\n'
  while IFS= read -r reason; do
    [ -n "$reason" ] || continue
    weakening_report+="      $reason"$'\n'
  done <<<"${PLAN_WEAKENS[$i]}"
done

if [ -n "$weakening_report" ] && [ "$ALLOW_WEAKENING" = no ] && [ "$DRY_RUN" = no ]; then
  die "this run would weaken branch protection and nothing was written:
$weakening_report
Re-run with --dry-run to read the full diff. If the weakening is the intent —
step 1 of the rename sequence in docs/rulesets.md is exactly this — re-run with
--allow-weakening."
fi

# One block per repository, so a per-repository result is never folded into an
# aggregate count that hides which repository failed.
changes=0
creates=0
unchanged=0
current=""

for i in "${!PLAN_REPO[@]}"; do
  if [ "${PLAN_REPO[$i]}" != "$current" ]; then
    current="${PLAN_REPO[$i]}"
    printf '\n== %s\n' "$current"
  fi

  file=${PLAN_FILE[$i]##*/}
  case "${PLAN_VERDICT[$i]}" in
    unchanged)
      unchanged=$((unchanged + 1))
      printf '   %-10s %-32s %s\n' unchanged "$file" "${PLAN_NAME[$i]}"
      continue ;;
    create)
      creates=$((creates + 1))
      printf '   %-10s %-32s %s\n' create "$file" "${PLAN_NAME[$i]}"
      printf '              %s %s — %s\n' "${PLAN_METHOD[$i]}" "${PLAN_ENDPOINT[$i]}" "${PLAN_MATCH[$i]}" ;;
    change)
      changes=$((changes + 1))
      printf '   %-10s %-32s %s\n' change "$file" "${PLAN_NAME[$i]}"
      printf '              %s %s — matched by %s\n' "${PLAN_METHOD[$i]}" "${PLAN_ENDPOINT[$i]}" "${PLAN_MATCH[$i]}"
      sed 's/^/              /' "${PLAN_DIFF[$i]}"
      if [ -n "${PLAN_WEAKENS[$i]}" ]; then
        while IFS= read -r reason; do
          [ -n "$reason" ] || continue
          printf '              !! %s\n' "$reason"
        done <<<"${PLAN_WEAKENS[$i]}"
      fi ;;
  esac

done

# The plan entries still to be written, and how far the writing has got.
pending=()
done_count=0
writing=no

label() { printf '  %s  %s (%s)\n' "${PLAN_REPO[$1]}" "${PLAN_FILE[$1]##*/}" "${PLAN_METHOD[$1]}"; }

stop_half_done() {
  local i next=$done_count
  {
    echo "apply.sh: $1"
    echo "applied:"
    for i in "${pending[@]:0:done_count}"; do label "$i"; done
    [ "$done_count" -gt 0 ] || echo "  none"
    if [ "$writing" = yes ]; then
      # A write that timed out may still have reached GitHub.
      echo "unknown, check on GitHub before re-running:"
      label "${pending[$next]}"
      next=$((next + 1))
    fi
    echo "not applied:"
    for i in "${pending[@]:next}"; do label "$i"; done
    [ "$next" -lt ${#pending[@]} ] || echo "  none"
  } >&2
  exit 1
}

if [ "$DRY_RUN" = no ]; then
  printf '\n-- applying\n'
  for i in "${!PLAN_REPO[@]}"; do
    [ "${PLAN_VERDICT[$i]}" = unchanged ] || pending+=("$i")
  done
  trap 'stop_half_done interrupted' INT TERM HUP
  for i in "${pending[@]}"; do
    payload=$(jq "$STRIP_READONLY" "${PLAN_FILE[$i]}")
    writing=yes
    printf '%s' "$payload" | gh api -X "${PLAN_METHOD[$i]}" "${PLAN_ENDPOINT[$i]}" --input - >/dev/null \
      || stop_half_done "a write failed"
    done_count=$((done_count + 1))
    writing=no
    printf '   ok    %s  %s (%s)\n' "${PLAN_REPO[$i]}" "${PLAN_FILE[$i]##*/}" "${PLAN_METHOD[$i]}"
  done
  trap - INT TERM HUP
fi

printf '\n'
if [ "$DRY_RUN" = yes ]; then
  echo "dry run over ${#PLAN_REPO[@]} export(s): $changes would change, $creates would be created, $unchanged already match — nothing was written"
  [ -z "$weakening_report" ] || printf 'applying this would weaken branch protection and needs --allow-weakening:\n%s' "$weakening_report"
  exit 0
fi

echo "applied: $changes changed, $creates created, $unchanged left alone"
