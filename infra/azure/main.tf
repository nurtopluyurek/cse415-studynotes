terraform {
  required_version = ">= 1.10"
  required_providers {
    azurerm = { source = "hashicorp/azurerm", version = "~> 4.40" }
  }
  # storage_account_name/container_name/key are passed with -backend-config.
  backend "azurerm" {
    use_azuread_auth = true
  }
}

provider "azurerm" {
  features {
    key_vault {
      purge_soft_delete_on_destroy    = true
      recover_soft_deleted_key_vaults = true
    }
    resource_group { prevent_deletion_if_contains_resources = false }
  }
  storage_use_azuread = true
}

data "azurerm_client_config" "current" {}

# Outputs of the AWS stack (bucket, table, API access key) – read from its S3 remote state.
data "terraform_remote_state" "aws" {
  backend = "s3"
  config = {
    bucket = var.aws_state_bucket
    key    = "aws/terraform.tfstate"
    region = var.aws_region
  }
}

locals {
  suffix = substr(sha1(data.azurerm_client_config.current.subscription_id), 0, 6)
  aws    = data.terraform_remote_state.aws.outputs
  tags   = { project = "studynotes", course = "cse415", managed_by = "terraform" }
}

resource "azurerm_resource_group" "main" {
  name     = "rg-studynotes"
  location = var.location
  tags     = local.tags
}

# ---------------- Front end ----------------
resource "azurerm_static_web_app" "web" {
  name                = "swa-studynotes"
  resource_group_name = azurerm_resource_group.main.name
  location            = var.swa_location
  sku_tier            = "Free"
  sku_size            = "Free"
  tags                = local.tags
}

# ---------------- Secrets ----------------
resource "azurerm_key_vault" "main" {
  name                       = "kv-studynotes-${local.suffix}"
  location                   = azurerm_resource_group.main.location
  resource_group_name        = azurerm_resource_group.main.name
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  purge_protection_enabled   = false
  soft_delete_retention_days = 7
  tags                       = local.tags
}

# The identity running Terraform (GitHub Actions OIDC principal) writes the secrets.
resource "azurerm_role_assignment" "deployer_kv" {
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "azurerm_key_vault_secret" "aws_key_id" {
  name         = "aws-access-key-id"
  value        = local.aws.azure_api_access_key_id
  key_vault_id = azurerm_key_vault.main.id
  depends_on   = [azurerm_role_assignment.deployer_kv]
}

resource "azurerm_key_vault_secret" "aws_secret" {
  name         = "aws-secret-access-key"
  value        = local.aws.azure_api_secret_access_key
  key_vault_id = azurerm_key_vault.main.id
  depends_on   = [azurerm_role_assignment.deployer_kv]
}

# ---------------- Backend API (Function App, Flex Consumption) ----------------
resource "azurerm_storage_account" "func" {
  name                            = "stnotesfn${local.suffix}"
  resource_group_name             = azurerm_resource_group.main.name
  location                        = azurerm_resource_group.main.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  shared_access_key_enabled       = false
  allow_nested_items_to_be_public = false
  min_tls_version                 = "TLS1_2"
  tags                            = local.tags
}

resource "azurerm_storage_container" "deploy" {
  name                  = "app-package"
  storage_account_id    = azurerm_storage_account.func.id
  container_access_type = "private"
}

resource "azurerm_log_analytics_workspace" "main" {
  name                = "log-studynotes"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  sku                 = "PerGB2018"
  retention_in_days   = 30
  daily_quota_gb      = 0.1
  tags                = local.tags
}

resource "azurerm_application_insights" "main" {
  name                = "appi-studynotes"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  workspace_id        = azurerm_log_analytics_workspace.main.id
  application_type    = "web"
  tags                = local.tags
}

resource "azurerm_service_plan" "func" {
  name                = "asp-studynotes"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  os_type             = "Linux"
  sku_name            = "FC1"
  tags                = local.tags
}

resource "azurerm_function_app_flex_consumption" "api" {
  name                = "func-studynotes-${local.suffix}"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  service_plan_id     = azurerm_service_plan.func.id

  storage_container_type      = "blobContainer"
  storage_container_endpoint  = "${azurerm_storage_account.func.primary_blob_endpoint}${azurerm_storage_container.deploy.name}"
  storage_authentication_type = "SystemAssignedIdentity"

  runtime_name           = "node"
  runtime_version        = "22"
  maximum_instance_count = 40
  instance_memory_in_mb  = 2048

  identity { type = "SystemAssigned" }

  site_config {
    application_insights_connection_string = azurerm_application_insights.main.connection_string
    # Wildcard is safe here: the API authenticates with a Bearer token, never cookies.
    # (A computed SWA hostname here triggers an azurerm "inconsistent final plan" bug on first create.)
    cors {
      allowed_origins = ["*"]
    }
  }

  # No secret values here: AWS credentials are Key Vault references resolved with the managed identity.
  app_settings = {
    AzureWebJobsStorage__accountName = azurerm_storage_account.func.name
    AWS_ACCESS_KEY_ID                = "@Microsoft.KeyVault(SecretUri=${azurerm_key_vault.main.vault_uri}secrets/${azurerm_key_vault_secret.aws_key_id.name}/)"
    AWS_SECRET_ACCESS_KEY            = "@Microsoft.KeyVault(SecretUri=${azurerm_key_vault.main.vault_uri}secrets/${azurerm_key_vault_secret.aws_secret.name}/)"
    AWS_REGION                       = local.aws.region
    NOTES_TABLE                      = local.aws.table_name
    NOTES_BUCKET                     = local.aws.bucket_name
    ENTRA_TENANT_ID                  = data.azurerm_client_config.current.tenant_id
    ENTRA_API_CLIENT_ID              = var.entra_client_id
  }

  tags = local.tags
}

resource "azurerm_role_assignment" "func_kv" {
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_function_app_flex_consumption.api.identity[0].principal_id
}

resource "azurerm_role_assignment" "func_storage" {
  scope                = azurerm_storage_account.func.id
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = azurerm_function_app_flex_consumption.api.identity[0].principal_id
}
