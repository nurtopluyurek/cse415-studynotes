variable "region" {
  type    = string
  default = "eu-north-1"
}

variable "allowed_origins" {
  description = "Origins allowed to PUT/GET objects with presigned URLs (the Static Web App URL)."
  type        = list(string)
  default     = ["*"]
}
