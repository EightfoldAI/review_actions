#!/bin/bash
# Varun Chopra <vchopra@eightfold.ai>
#
# This action runs every time a review is approved.

set -e

if [[ -z "$GITHUB_TOKEN" ]]; then
  echo "Set the GITHUB_TOKEN env variable."
  exit 1
fi

if [[ -z "$GITHUB_REPOSITORY" ]]; then
  echo "Set the GITHUB_REPOSITORY env variable."
  exit 1
fi

if [[ -z "$GITHUB_EVENT_PATH" ]]; then
  echo "Set the GITHUB_EVENT_PATH env variable."
  exit 1
fi

add_label(){
  curl -sSL \
    -H "${AUTH_HEADER}" \
    -H "${API_HEADER}" \
    -X POST \
    -H "Content-Type: application/json" \
    -d "{\"labels\":[\"${1}\"]}" \
    "${URI}/repos/${GITHUB_REPOSITORY}/issues/${number}/labels"
}

cat $GITHUB_EVENT_PATH

URI="https://api.github.com"
API_HEADER="Accept: application/vnd.github.v3+json"
AUTH_HEADER="Authorization: token ${GITHUB_TOKEN}"

# --- CI k8s --------------------------------------------------------------------------
# When the repository variable CI_K8S_TRIGGER (passed in by the calling workflow) is
# "true", every needs_ci / needs_ci:lite this action adds also starts the matching CI k8s
# workflow. A label added with GITHUB_TOKEN starts no workflow, so it is started with
# workflow_dispatch, which GITHUB_TOKEN may trigger (needs `actions: write`). Never fails
# the action.
ci_k8s_request() {  # ci_k8s_request <workflow file> [ef_region]: start a CI k8s run of this PR
  [[ "${CI_K8S_TRIGGER:-false}" == "true" ]] || return 0
  local ref inputs
  ref=$(jq -r '.repository.default_branch // "master"' "$GITHUB_EVENT_PATH")
  # ef_region: dev-us runs in the dev region (the workflow's dev job); none: us-west-2.
  inputs="\"pr\":\"${number}\"${2:+,\"ef_region\":\"$2\"}"
  curl -sSL -o /dev/null -w "dispatch $1 ${2:-us-west-2}: HTTP %{http_code}\n" \
    -H "${AUTH_HEADER}" -H "${API_HEADER}" -X POST -H "Content-Type: application/json" \
    -d "{\"ref\":\"${ref}\",\"inputs\":{${inputs}}}" \
    "${URI}/repos/${GITHUB_REPOSITORY}/actions/workflows/${1}/dispatches" || true
}

# Every needs_ci / needs_ci:lite this action adds asks for the dev region's run too
# (ENG-232724, ENG-233642): its own label, its own dispatch, and its own run that removes the
# label. As in comment_actions and prepare_pull_request.
mirror_to_dev() {  # mirror_to_dev <full|lite>: ask for this PR's dev-us run of that mode
  local dev_label workflow existing
  if [[ "$1" == "lite" ]]; then
    dev_label="needs_ci_dev:lite"
    workflow="ci_k8s_lite.yml"
  else
    dev_label="needs_ci_dev"
    workflow="ci_k8s_full.yml"
  fi
  for existing in $labels; do
    if [[ "$existing" == "$dev_label" ]]; then
      echo "$dev_label is already present"
      return 0
    fi
  done
  add_label "$dev_label"
  ci_k8s_request "$workflow" dev-us
}
# --------------------------------------------------------------------------------------

number=$(jq --raw-output .pull_request.number "$GITHUB_EVENT_PATH")
labels=$(jq --raw-output .pull_request.labels[].name "$GITHUB_EVENT_PATH")
sha=$(jq --raw-output .pull_request.head.sha "$GITHUB_EVENT_PATH")

already_needs_ci_lite=false
already_needs_ci=false
already_needs_alt_ci=false
curr_python_version="3.13"
alt_python_version="3.13"

# Check for both needs_ci:lite and needs_ci labels
for label in $labels; do
  case $label in
    needs_ci:lite)
      already_needs_ci_lite=true
      ;;
    needs_ci)
      already_needs_ci=true
      ;;
    "needs_ci:${alt_python_version}")
      already_needs_alt_ci=true
      ;;
    needs_ci_dev|needs_ci_dev:lite)
      echo "$label is already present"
      ;;
    *)
      echo "Unknown label $label"
      ;;
  esac
done

statuses=$(curl -sSL -H "${AUTH_HEADER}" -H "${API_HEADER}" -H "Content-Type: application/json" "${URI}/repos/${GITHUB_REPOSITORY}/statuses/${sha}")

# Handle needs_ci:lite label
if [[ "$already_needs_ci_lite" == false ]]; then
  status_lite=$(echo "$statuses" | jq -r '.[] | select(.context=="Requisites (Python '"${curr_python_version}"') lite") | .state' | head -1)
  if [[ $status_lite != "success" ]]; then
    echo "Adding label needs_ci:lite"
    add_label "needs_ci:lite"
    ci_k8s_request "ci_k8s_lite.yml"
    mirror_to_dev lite
  fi
fi

# Handle needs_ci label
if [[ "$already_needs_ci" == false ]]; then
  status_ci=$(echo "$statuses" | jq -r '.[] | select(.context=="Requisites (Python '"${curr_python_version}"')") | .state' | head -1)
  if [[ $status_ci != "success" ]]; then
    echo "Adding label needs_ci"
    add_label "needs_ci"
    ci_k8s_request "ci_k8s_full.yml"
    mirror_to_dev full
  fi
fi

# Handle needs_ci:alt label
if [[ "$already_needs_alt_ci" == false && "$curr_python_version" != "$alt_python_version" ]]; then
  status_alt_ci=$(echo "$statuses" | jq -r '.[] | select(.context=="Requisites (Python '"${alt_python_version}"')") | .state' | head -1)
  if [[ $status_alt_ci != "success" ]]; then
    echo "Adding label needs_ci:${alt_python_version}"
    add_label "needs_ci:${alt_python_version}"
  fi
fi

# TODO: Handle needs_ci:alt:lite label