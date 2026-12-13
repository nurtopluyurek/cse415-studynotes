// Copy to config.js for local testing. In CI, config.js is generated from Terraform outputs.
// None of these values are secrets (they are public identifiers visible in any browser).
window.STUDYNOTES_CONFIG = {
  tenantId: "<entra-tenant-id>",
  spaClientId: "<entra-app-client-id>",
  apiScope: "api://<entra-app-client-id>/access_as_user",
  apiBaseUrl: "https://<function-app>.azurewebsites.net/api",
  gaMeasurementId: "G-XXXXXXXXXX",
};
