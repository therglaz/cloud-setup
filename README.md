# FlexRay cloud onboarding scripts

Least-privilege setup scripts run by the FlexRay connect wizard.

- **gcp-setup.sh** — launched by the GCP "Open in Cloud Shell" deep link. Enables APIs,
  creates a read-only audit service account, grants the tier roles (incl. least-privilege
  agent-deploy: `compute.instances.setMetadata` + `iam.serviceAccountUser` on the default
  compute SA), creates the BigQuery billing-export dataset, and reports back to FlexRay.

Invoked as: `bash gcp-setup.sh <STATE> <CALLBACK_URL>`
