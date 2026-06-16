#!/usr/bin/env bash
#
# FlexRay GCP onboarding — runs in Google Cloud Shell as the signed-in user.
#
# Invoked by the "Open in Cloud Shell" deep link from the FlexRay connect wizard:
#   bash gcp-setup.sh <STATE> <CALLBACK_URL>
#
# It enables the required APIs, creates a least-privilege service account, grants the
# tier roles, creates a BigQuery dataset for the billing export, generates an SA key,
# and POSTs everything back to FlexRay's setup-callback so the connection is created
# automatically.
#
# NOTE: enabling the *Detailed* Cloud Billing export to BigQuery is the one step GCP
# only exposes in the Cloud Console (no gcloud/API). The script creates the dataset and
# prints the exact console step; cost data flows once the user enables the export there.
set -euo pipefail

STATE="${1:-${FLEXRAY_STATE:-}}"
CALLBACK_URL="${2:-${FLEXRAY_CALLBACK:-}}"
PROJECT="${FLEXRAY_PROJECT:-$(gcloud config get-value project 2>/dev/null)}"
SA_NAME="flexray-audit"
DATASET="flexray_billing_export"

if [[ -z "$STATE" || -z "$CALLBACK_URL" || -z "$PROJECT" ]]; then
  echo "ERROR: missing STATE / CALLBACK_URL / project. Re-open the link from FlexRay." >&2
  exit 1
fi

echo "▸ Project: $PROJECT"
SA_EMAIL="${SA_NAME}@${PROJECT}.iam.gserviceaccount.com"

echo "▸ Enabling required APIs…"
gcloud services enable \
  compute.googleapis.com \
  osconfig.googleapis.com \
  bigquery.googleapis.com \
  cloudbilling.googleapis.com \
  cloudresourcemanager.googleapis.com \
  --project "$PROJECT" --quiet

# Enable VM Manager so the OS Config agent actually applies OS Policy assignments (fleet agent
# deploy). Without enable-osconfig=TRUE the agent runs on each VM but never polls/enforces policies.
echo "▸ Enabling VM Manager (enable-osconfig=TRUE)…"
gcloud compute project-info add-metadata --project "$PROJECT" \
  --metadata enable-osconfig=TRUE --quiet >/dev/null 2>&1 || true

echo "▸ Creating service account ${SA_EMAIL} (idempotent)…"
gcloud iam service-accounts create "$SA_NAME" \
  --project "$PROJECT" \
  --display-name "FlexRay Audit (read-only + agent deploy)" --quiet 2>/dev/null || true

# Tier roles: ReadOnly (compute/bigquery/monitoring viewer) + AgentDeploy (OS Policy)
# + NetworkManage (firewall via security admin). All are scoped read/manage, not owner.
for ROLE in \
  roles/compute.viewer \
  roles/monitoring.viewer \
  roles/bigquery.jobUser \
  roles/bigquery.dataViewer \
  roles/osconfig.osPolicyAssignmentAdmin \
  roles/compute.securityAdmin ; do
  echo "▸ Granting ${ROLE}…"
  gcloud projects add-iam-policy-binding "$PROJECT" \
    --member "serviceAccount:${SA_EMAIL}" --role "$ROLE" \
    --condition=None --quiet >/dev/null
done

# Least-privilege custom role for the INSTANT per-instance SSH agent deploy. The push injects
# an ephemeral SSH key into the target VM's metadata, so it needs compute.instances.setMetadata
# (NOT instanceAdmin, which could stop/delete VMs). Idempotent: create, or update if it exists.
DEPLOY_ROLE_ID="flexray_agent_deploy"
echo "▸ Ensuring custom role ${DEPLOY_ROLE_ID} (compute.instances.setMetadata)…"
if gcloud iam roles describe "$DEPLOY_ROLE_ID" --project "$PROJECT" --quiet >/dev/null 2>&1; then
  gcloud iam roles update "$DEPLOY_ROLE_ID" --project "$PROJECT" \
    --add-permissions compute.instances.setMetadata,compute.instances.get --quiet >/dev/null 2>&1 || true
else
  gcloud iam roles create "$DEPLOY_ROLE_ID" --project "$PROJECT" \
    --title "FlexRay Agent Deploy" --stage GA \
    --permissions compute.instances.setMetadata,compute.instances.get --quiet >/dev/null 2>&1 || true
fi
gcloud projects add-iam-policy-binding "$PROJECT" \
  --member "serviceAccount:${SA_EMAIL}" \
  --role "projects/${PROJECT}/roles/${DEPLOY_ROLE_ID}" \
  --condition=None --quiet >/dev/null 2>&1 || true

# GCP requires actAs (iam.serviceAccountUser) on a VM's ATTACHED service account before you can
# setMetadata on that instance. Grant it on the default compute SA so the instant per-instance SSH
# deploy works on VMs using it. (VMs with a custom SA need the same grant on that SA, or fleet deploy.)
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT" --format='value(projectNumber)' 2>/dev/null)"
COMPUTE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
echo "▸ Granting iam.serviceAccountUser on ${COMPUTE_SA} (per-instance SSH deploy needs actAs)…"
gcloud iam service-accounts add-iam-policy-binding "$COMPUTE_SA" \
  --member "serviceAccount:${SA_EMAIL}" --role "roles/iam.serviceAccountUser" \
  --quiet >/dev/null 2>&1 || true

echo "▸ Creating BigQuery dataset ${DATASET} for the billing export (idempotent)…"
bq --project_id="$PROJECT" mk --dataset --location=US "${PROJECT}:${DATASET}" 2>/dev/null || true

echo "▸ Generating service account key…"
KEY_FILE="$(mktemp)"
gcloud iam service-accounts keys create "$KEY_FILE" \
  --iam-account "$SA_EMAIL" --project "$PROJECT" --quiet

# The detailed export table name is derived from the billing account id once the export
# is enabled. FlexRay validates the table exists on first sync and surfaces a fix link if
# the export step below hasn't been completed yet.
BILLING_ACCOUNT="$(gcloud billing projects describe "$PROJECT" \
  --format='value(billingAccountName)' 2>/dev/null | sed 's#billingAccounts/##' || true)"
TABLE="gcp_billing_export_resource_v1_$(echo "${BILLING_ACCOUNT:-PENDING}" | tr '-' '_')"

echo "▸ Reporting back to FlexRay…"
SA_JSON="$(cat "$KEY_FILE")"
curl -fsS -X POST "$CALLBACK_URL" \
  -H 'Content-Type: application/json' \
  -d "$(jq -n \
        --arg state "$STATE" \
        --arg sa "$SA_JSON" \
        --arg project "$PROJECT" \
        --arg dataset "$DATASET" \
        --arg table "$TABLE" \
        '{state:$state, service_account_json:$sa, bigquery_project:$project, bigquery_dataset:$dataset, bigquery_table:$table}')"
rm -f "$KEY_FILE"

echo ""
echo "✅ Service account + roles created and reported to FlexRay."
echo "⚠️  ONE MANUAL STEP — enable the Detailed billing export to BigQuery:"
echo "    Console → Billing → Billing export → BigQuery export → Edit settings →"
echo "    Detailed usage cost → Project '${PROJECT}', Dataset '${DATASET}'."
echo "    (FlexRay shows real cost once this finishes its first daily load.)"
