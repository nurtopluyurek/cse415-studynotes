// Validates Microsoft Entra ID access tokens (v2.0) issued for this API.
import { createRemoteJWKSet, jwtVerify } from "jose";

const TENANT_ID = process.env.ENTRA_TENANT_ID;
const API_CLIENT_ID = process.env.ENTRA_API_CLIENT_ID;
const REQUIRED_SCOPE = "access_as_user";

const jwks = createRemoteJWKSet(
  new URL(`https://login.microsoftonline.com/${TENANT_ID}/discovery/v2.0/keys`)
);

export class AuthError extends Error {}

// Returns the caller's identity or throws AuthError.
export async function authenticate(request) {
  const header = request.headers.get("authorization") ?? "";
  const match = header.match(/^Bearer (.+)$/i);
  if (!match) throw new AuthError("missing bearer token");

  let payload;
  try {
    ({ payload } = await jwtVerify(match[1], jwks, {
      issuer: `https://login.microsoftonline.com/${TENANT_ID}/v2.0`,
      audience: [API_CLIENT_ID, `api://${API_CLIENT_ID}`],
    }));
  } catch (err) {
    throw new AuthError(`invalid token: ${err.code ?? err.message}`);
  }

  const scopes = String(payload.scp ?? "").split(" ");
  if (!scopes.includes(REQUIRED_SCOPE)) throw new AuthError("missing scope");

  return { userId: payload.oid, name: payload.name ?? payload.preferred_username };
}
