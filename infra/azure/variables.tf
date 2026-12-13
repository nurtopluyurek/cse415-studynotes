variable "location" {
  type    = string
  default = "northeurope"
}

variable "entra_client_id" {
  description = "Client ID of the StudyNotes Entra ID app registration (created in bootstrap, not a secret)."
  type        = string
}

variable "aws_state_bucket" {
  description = "S3 bucket holding the AWS stack's remote state."
  type        = string
}

variable "aws_region" {
  type    = string
  default = "eu-north-1"
}

variable "swa_location" {
  description = "Static Web Apps is only offered in a few regions; content is served globally anyway."
  type        = string
  default     = "eastus2"
}
