#!/usr/bin/env bash
# Deploys clipboard2-api to Cloud Run (rohams-tools). The DB lives on a shared Cloud SQL instance,
# so instances and the pool stay small: at most 3 × 4 connections. Name that instance in
# INSTANCE_CONNECTION_NAME (project:region:instance) before running this. The API authenticates its own
# callers; --no-invoker-iam-check because the org's domain-restricted sharing forbids allUsers.
set -euo pipefail
: "${INSTANCE_CONNECTION_NAME:?set INSTANCE_CONNECTION_NAME to project:region:instance}"
cd "$(dirname "$0")"
gcloud run deploy clipboard2-api \
  --project=rohams-tools \
  --region=europe-west1 \
  --source=. \
  --service-account=clipboard2@rohams-tools.iam.gserviceaccount.com \
  --no-invoker-iam-check \
  --min-instances=0 \
  --max-instances=3 \
  --concurrency=40 \
  --cpu=1 \
  --memory=512Mi \
  --set-env-vars=INSTANCE_CONNECTION_NAME="$INSTANCE_CONNECTION_NAME",DB_USER=clipboard2@rohams-tools.iam,DB_NAME=clipboard2-db,DB_POOL_MAX=4,BUCKET=clipboard2 \
  --set-secrets=SERVER_SECRET=clipboard2-server-secret:latest
