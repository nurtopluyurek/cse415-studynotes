#!/usr/bin/env bash
# One-time manual bootstrap (see README "Resources created outside Terraform").
# Creates only what Terraform itself needs before it can run in CI:
#   1. remote-state stores (Azure Storage + S3) – Terraform cannot store its state in a resource it creates itself
#   2. GitHub OIDC identities on both clouds   – the pipeline needs them before it can authenticate
#   3. the Entra ID app registration            – creating apps needs tenant-wide Graph rights we do not give CI
# Run from Git Bash after `az login` and `aws login`. Idempotent: safe to re-run.
set -euo pipefail
export MSYS_NO_PATHCONV=1   # Git Bash: do not rewrite /subscriptions/... arguments
WORK=$(mktemp -d)
winpath() { command -v cygpath >/dev/null && cygpath -m "$1" || echo "$1"; }

GH_REPO="${GH_REPO:-nurtopluyurek/cse415-studynotes}"
AZ_LOCATION="${AZ_LOCATION:-northeurope}"
AWS_REGION="${AWS_REGION:-eu-north-1}"

SUB_ID=$(az account show --query id -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)
AWS_ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
SUFFIX=$(echo -n "$SUB_ID" | sha1sum | cut -c1-6)
ME_OID=$(az ad signed-in-user show --query id -o tsv)
# GitHub OIDC "sub" prefix – newer repos use immutable IDs (repo:owner@id/name@id), so ask GitHub.
SUB_PREFIX=$(gh api "repos/${GH_REPO}/actions/oidc/customization/sub" --jq '.sub_claim_prefix // empty' 2>/dev/null || true)
SUB_PREFIX="${SUB_PREFIX:-repo:${GH_REPO}}"

echo "== Azure: remote state storage"
TF_RG=rg-tfstate
TF_SA="sttfstate${SUFFIX}"
az group show -n "$TF_RG" -o none 2>/dev/null || az group create -n "$TF_RG" -l "$AZ_LOCATION" -o none
az storage account show -n "$TF_SA" -g "$TF_RG" -o none 2>/dev/null || \
  az storage account create -n "$TF_SA" -g "$TF_RG" -l "$AZ_LOCATION" --sku Standard_LRS \
    --allow-shared-key-access false --allow-blob-public-access false --min-tls-version TLS1_2 -o none
SA_ID=$(az storage account show -n "$TF_SA" -g "$TF_RG" --query id -o tsv)
az role assignment create --assignee-object-id "$ME_OID" --assignee-principal-type User \
  --role "Storage Blob Data Contributor" --scope "$SA_ID" -o none 2>/dev/null || true
az storage container create --name tfstate --account-name "$TF_SA" --auth-mode login -o none

echo "== Azure: GitHub OIDC identity"
GH_APP_ID=$(az ad app list --display-name "github-cse415-studynotes" --query "[0].appId" -o tsv)
if [ -z "$GH_APP_ID" ]; then
  GH_APP_ID=$(az ad app create --display-name "github-cse415-studynotes" --query appId -o tsv)
fi
az ad sp show --id "$GH_APP_ID" -o none 2>/dev/null || az ad sp create --id "$GH_APP_ID" -o none
GH_SP_OID=$(az ad sp show --id "$GH_APP_ID" --query id -o tsv)
for subject in "${SUB_PREFIX}:ref:refs/heads/main" "${SUB_PREFIX}:pull_request"; do
  name=$(echo "$subject" | tr -c 'a-zA-Z0-9-' '-' | cut -c1-100)
  az ad app federated-credential create --id "$GH_APP_ID" -o none --parameters \
    "{\"name\":\"${name}\",\"issuer\":\"https://token.actions.githubusercontent.com\",\"subject\":\"${subject}\",\"audiences\":[\"api://AzureADTokenExchange\"]}" \
    2>/dev/null || echo "   federated credential exists: $subject"
done
for role in "Contributor" "User Access Administrator"; do
  az role assignment create --assignee-object-id "$GH_SP_OID" --assignee-principal-type ServicePrincipal \
    --role "$role" --scope "/subscriptions/$SUB_ID" -o none 2>/dev/null || true
done
az role assignment create --assignee-object-id "$GH_SP_OID" --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Contributor" --scope "$SA_ID" -o none 2>/dev/null || true

echo "== Entra ID: StudyNotes app registration (SPA + API)"
APP_ID=$(az ad app list --display-name "StudyNotes" --query "[0].appId" -o tsv)
if [ -z "$APP_ID" ]; then
  APP_ID=$(az ad app create --display-name "StudyNotes" --sign-in-audience AzureADMyOrg --query appId -o tsv)
fi
APP_OBJ=$(az ad app show --id "$APP_ID" --query id -o tsv)
SCOPE_ID=$(az ad app show --id "$APP_ID" --query "api.oauth2PermissionScopes[?value=='access_as_user'].id | [0]" -o tsv)
[ -z "$SCOPE_ID" ] && SCOPE_ID=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || powershell -c "[guid]::NewGuid().ToString()" | tr -d '\r')
SPA_URIS=$(printf '"%s",' http://localhost:8080 ${SWA_URL:-} | sed 's/,$//')
cat > "$WORK/app.json" <<EOF
{
  "identifierUris": ["api://${APP_ID}"],
  "spa": { "redirectUris": [${SPA_URIS}] },
  "api": {
    "requestedAccessTokenVersion": 2,
    "oauth2PermissionScopes": [{
      "id": "${SCOPE_ID}", "value": "access_as_user", "type": "User", "isEnabled": true,
      "adminConsentDisplayName": "Access StudyNotes API", "adminConsentDescription": "Read and upload your study notes.",
      "userConsentDisplayName": "Access StudyNotes API", "userConsentDescription": "Read and upload your study notes."
    }]
  }
}
EOF
az rest --method PATCH --uri "https://graph.microsoft.com/v1.0/applications/${APP_OBJ}" \
  --headers "Content-Type=application/json" --body "@$(winpath "$WORK/app.json")"
az ad sp show --id "$APP_ID" -o none 2>/dev/null || az ad sp create --id "$APP_ID" -o none

echo "== AWS: remote state bucket"
TF_BUCKET="studynotes-tfstate-${AWS_ACCOUNT}"
aws s3api head-bucket --bucket "$TF_BUCKET" 2>/dev/null || \
  aws s3api create-bucket --bucket "$TF_BUCKET" --region "$AWS_REGION" \
    --create-bucket-configuration LocationConstraint="$AWS_REGION" >/dev/null
aws s3api put-bucket-versioning --bucket "$TF_BUCKET" --versioning-configuration Status=Enabled
aws s3api put-public-access-block --bucket "$TF_BUCKET" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

echo "== AWS: GitHub OIDC provider and role"
OIDC_ARN="arn:aws:iam::${AWS_ACCOUNT}:oidc-provider/token.actions.githubusercontent.com"
aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN" >/dev/null 2>&1 || \
  aws iam create-open-id-connect-provider --url https://token.actions.githubusercontent.com \
    --client-id-list sts.amazonaws.com >/dev/null
cat > "$WORK/trust.json" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "${OIDC_ARN}" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": { "token.actions.githubusercontent.com:aud": "sts.amazonaws.com" },
      "StringLike": { "token.actions.githubusercontent.com:sub": ["${SUB_PREFIX}:ref:refs/heads/main", "${SUB_PREFIX}:pull_request"] }
    }
  }]
}
EOF
ROLE_NAME=github-cse415-studynotes
if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$ROLE_NAME" --policy-document "file://$(winpath "$WORK/trust.json")"
else
  aws iam create-role --role-name "$ROLE_NAME" --assume-role-policy-document "file://$(winpath "$WORK/trust.json")" >/dev/null
fi
aws iam attach-role-policy --role-name "$ROLE_NAME" --policy-arn arn:aws:iam::aws:policy/AdministratorAccess
ROLE_ARN=$(aws iam get-role --role-name "$ROLE_NAME" --query Role.Arn --output text)

echo "== GitHub repository variables (identifiers only – no secrets)"
gh variable set AZURE_CLIENT_ID       -R "$GH_REPO" -b "$GH_APP_ID"
gh variable set AZURE_TENANT_ID       -R "$GH_REPO" -b "$TENANT_ID"
gh variable set AZURE_SUBSCRIPTION_ID -R "$GH_REPO" -b "$SUB_ID"
gh variable set AZURE_TFSTATE_SA      -R "$GH_REPO" -b "$TF_SA"
gh variable set AWS_ROLE_ARN          -R "$GH_REPO" -b "$ROLE_ARN"
gh variable set AWS_TFSTATE_BUCKET    -R "$GH_REPO" -b "$TF_BUCKET"
gh variable set ENTRA_CLIENT_ID       -R "$GH_REPO" -b "$APP_ID"
gh variable set GA_MEASUREMENT_ID     -R "$GH_REPO" -b "${GA_MEASUREMENT_ID:-G-Y651YD1GZX}"

echo
echo "Done. Entra app (StudyNotes) client id: $APP_ID"
echo "After the first deploy re-run with SWA_URL=https://<static-web-app-host> to add the redirect URI."
