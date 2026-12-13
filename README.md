# StudyNotes – multi-cloud course notes app (Azure + AWS)

CSE 415 Cloud Computing term project. Students sign in with Microsoft Entra ID, upload course notes (PDF, Markdown, images), and browse and open them later. The front end and API run on **Azure**. Storage, the database and the event-driven function run on **AWS**. The two clouds talk to each other on every request.

- **Live app:** https://blue-ocean-0ae9b880f.4.azurestaticapps.net (torn down after the demo recording to keep the cost at zero)
- **Demo video:** https://youtu.be/yVnqicvkmMg

## Architecture

```mermaid
flowchart LR
  user([Student browser])

  subgraph Azure
    swa[Static Web Apps<br/>HTML/CSS/JS + MSAL.js + GA4]
    entra[Microsoft Entra ID<br/>app registration]
    func[Function App – Flex Consumption<br/>Node 22 HTTP API]
    kv[(Key Vault<br/>AWS access key)]
    ai[App Insights]
  end

  subgraph AWS
    s3[(S3 bucket – private<br/>uploads/)]
    lambda[Lambda<br/>on-upload]
    ddb[(DynamoDB<br/>notes table)]
  end

  ga[Google Analytics 4]

  user -- loads --> swa
  user -- sign in --> entra
  user -- "Bearer token" --> func
  func -- validates JWT via JWKS --> entra
  func -- managed identity --> kv
  func -- "Query / PutItem" --> ddb
  func -- presigned URL --> user
  user -- "PUT file (presigned)" --> s3
  s3 -- ObjectCreated event --> lambda
  lambda -- "status = UPLOADED" --> ddb
  swa -- "gtag upload_note" --> ga
  func --> ai
```

**Upload flow**
1. The browser gets an access token for `api://<app>/access_as_user` through MSAL.
2. `POST /api/notes`: the Function validates the token (issuer, audience, signature, scope), writes a `PENDING` item to DynamoDB and returns a 5-minute presigned S3 `PUT` URL.
3. The browser uploads the file straight to the private S3 bucket. The file never passes through Azure.
4. S3 `ObjectCreated` triggers the Lambda, which updates the item to `UPLOADED` with its size and time. This is the event-driven, non-HTTP function.
5. The front end sends the GA4 custom event `upload_note` (`course`, `file_type`, `file_size_kb`) and refreshes the list.

### Which component runs where, and why

| Component | Cloud / service | Why |
|---|---|---|
| Web interface | Azure Static Web Apps (Free) | Free global static hosting with HTTPS. |
| Authentication | Microsoft Entra ID | Required by the brief. MSAL.js in the SPA, JWT validation (JWKS) in the API. |
| Backend API | Azure Functions, Flex Consumption | Scales to zero; free grant of 100k GB-s per month. Flex supports managed identity for its own storage, so the app settings hold no connection string. |
| Secrets | Azure Key Vault (RBAC) | Holds the AWS access key used by the API. App settings contain only `@Microsoft.KeyVault(...)` references, resolved with the Function's managed identity. |
| Object storage | AWS S3 (private, SSE, public access blocked) | Presigned URLs let the browser upload directly. The S3 → Lambda trigger is native. |
| Serverless function (event) | AWS Lambda (Node 22) | Triggered by `s3:ObjectCreated`, not by HTTP. |
| Database | AWS DynamoDB (on-demand) | Pay per request and always free up to 25 GB. Key schema: `ownerId` + `noteId`. |
| Analytics | Google Analytics 4 | `gtag` with the custom events `upload_note`, `open_note` and `login`. |
| Monitoring | Application Insights / CloudWatch Logs | Logs on both sides (7–30 days retention). |

**Cross-cloud link:** the Azure Function calls AWS DynamoDB and S3 (presigning) with a least-privilege IAM user. That user can only `Query/PutItem/GetItem` on the table and `PutObject/GetObject` on `uploads/*`.

## Repository layout

```
frontend/        Static web app (index.html, app.js, style.css)
api/             Azure Functions HTTP API (Node 22, v4 programming model)
lambda/          AWS Lambda triggered by S3 uploads
infra/aws/       Terraform stack – S3, DynamoDB, Lambda, IAM (state in S3)
infra/azure/     Terraform stack – SWA, Function App, Key Vault, storage, App Insights (state in Azure Storage)
bootstrap/       One-time script for what must exist before Terraform/CI can run
.github/workflows/  pr.yml (checks + plan) and deploy.yml (apply + deploy)
```

## Infrastructure as code

- Two Terraform stacks, one per cloud, each with **remote state**:
  - **AWS:** S3 backend `studynotes-tfstate-<account>`, with native S3 locking (`use_lockfile`), versioning and encryption.
  - **Azure:** `azurerm` backend in a storage account with shared keys disabled, accessed with Entra ID (`use_azuread_auth`).
- The Azure stack reads the AWS stack's outputs through `terraform_remote_state`. These include the table name, the bucket name and the API access key, which goes straight into Key Vault.

### Resources created outside Terraform (and why)

All of these are created by [`bootstrap/bootstrap.sh`](bootstrap/bootstrap.sh). It is idempotent and safe to re-run.

| Resource | Why it is not in Terraform |
|---|---|
| Azure resource group `rg-tfstate` and storage account `sttfstate…` | Holds the Azure Terraform state. A stack cannot store its state in a resource it creates itself (chicken-and-egg). |
| S3 bucket `studynotes-tfstate-<account>` | Same reason, for the AWS stack. |
| Entra app `github-cse415-studynotes` + federated credentials + role assignments | The GitHub OIDC identity. CI needs it **before** it can log in and run Terraform. |
| AWS IAM OIDC provider + role `github-cse415-studynotes` | Same reason, for AWS. |
| Entra app registration `StudyNotes` (SPA + API scope `access_as_user`) | Managing app registrations from CI would require tenant-wide Microsoft Graph permissions (`Application.ReadWrite.All`). We do not give the pipeline those rights. |
| GitHub repository variables | Plain identifiers only (client IDs, tenant ID, bucket names, GA4 ID). None of them are secrets. |
| Budget alerts ($5) on both accounts | Created first, before any resources, as required. |

## CI/CD (GitHub Actions + OIDC)

- **`pr.yml`** runs on every pull request to `main`:
  - `npm install` and syntax checks for the API, the Lambda and the front end
  - `terraform fmt -check` and `validate`
  - `terraform plan` for both clouds
  - posts the plan summary as a PR comment
- **`deploy.yml`** runs on every push or merge to `main`:
  - `terraform apply` for AWS, then for Azure
  - deploys the Function code
  - generates `config.js` from Terraform outputs
  - deploys the Static Web App. Its deployment token is fetched at run time with `az` and masked; it is never stored.
- **Cloud access:** OIDC only (`azure/login` + `aws-actions/configure-aws-credentials`). The repository has **no GitHub secrets** and no secret has ever been committed.

## How to deploy

Prerequisites: Azure CLI, AWS CLI v2, Terraform ≥ 1.10, GitHub CLI and Git Bash.

```bash
az login                      # subscription that will host the app
aws login --region eu-north-1
gh auth login
gh repo fork / clone ...      # or create the repo
GH_REPO=<owner>/<repo> bash bootstrap/bootstrap.sh
git push origin main          # triggers deploy.yml
# after the first deploy, add the site URL as an Entra SPA redirect URI:
SWA_URL=https://<static-web-app-host> GH_REPO=<owner>/<repo> bash bootstrap/bootstrap.sh
```

Tear down after the demo:

```bash
terraform -chdir=infra/azure destroy -var entra_client_id=<id> -var aws_state_bucket=<bucket>
terraform -chdir=infra/aws destroy
```

## Cost

| Service | Free tier / offer used | Expected cost |
|---|---|---|
| Static Web Apps | Free plan | $0 |
| Azure Functions Flex Consumption | 100k GB-s + 250k executions per month free | $0 |
| Key Vault | ~$0.03 per 10k operations | < $0.01 |
| Storage account (function package) | LRS, a few MB | < $0.01 |
| Log Analytics / App Insights | 5 GB per month free, daily cap 0.1 GB | $0 |
| S3 | 5 GB / 20k GET / 2k PUT (free tier) | $0 |
| Lambda | 1M requests + 400k GB-s per month, always free | $0 |
| DynamoDB on-demand | 25 GB storage, always free | $0 |
| **Total** | | **≈ $0 (well under the $30 limit)** |

Budget alerts of **$5 per month** exist on both accounts, at 50%, 100% and forecast 100%.

**Actual cost** on 13 December 2026, the day of the demo: $0.00 on both accounts. Billing data can lag by up to a day.

Azure – $5 budget, $0.00 spent:

![Azure budget page showing $0.00 spent of $5.00](docs/cost-azure.png)

AWS – $5 budget, $0.00 spent:

![AWS budget page showing $0.00 used of $5.00](docs/cost-aws.png)

## What we would improve

- Restrict CORS to the Static Web App origin. S3 and the Function App use `*` now. For S3, a specific origin would make the two stacks depend on each other. For the Function, a computed hostname triggers an azurerm provider bug on first create. The risk is low because the API uses Bearer tokens, not cookies.
- Replace the IAM access key in Key Vault with Azure → AWS workload identity federation (`AssumeRoleWithWebIdentity` using the Function's managed identity token). That would remove the long-lived key entirely.
- Narrow the CI roles, which are `AdministratorAccess` on AWS and Contributor + User Access Administrator on Azure, to least privilege.
- Add virus scanning or thumbnails in the Lambda, plus delete and share features.

## Contributions

| Member | Contribution |
|---|---|
| Münevver Nur Topluyürek | Sole member: all parts (architecture, application code, Terraform, CI/CD, documentation and demo) |
