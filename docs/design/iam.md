# Identity and access

How a person signs up, signs in, and calls the API. Billing, product ids, and meters stay in `prompts/integration-decisions.md`. This document is only the identity design.

## Decision

Upstream Keycloak is the identity provider. The image is `quay.io/keycloak/keycloak:26.4.2`, Apache 2.0. There is no per-user license. The cost is the pod and the `keycloak` database on the Postgres we already run.

Red Hat build of Keycloak is the same project sold as a support subscription inside Red Hat Runtimes or OpenShift. That subscription is optional. Auth0, Clerk, Cognito, and WorkOS are other identity products. Keycloak does not wrap them, and we do not run one in front of another.

Zitadel or Authentik would be the self-hosted replacements if we ever left Keycloak. We are not leaving it.

## What Keycloak stores

Keycloak stores the login: email, a password hash, and the link to a Google or Microsoft account when the person used one. The password is a hash. The api-service never reads it.

`console_users` stays the application profile: `keycloak_sub`, email, display name, status. `password_hash` stops being the source of truth. `console_sessions` stops being the login record.

`sk-aevico-...` keys are a second credential. They live in the API and Redis. They are not Keycloak users and they are not JWTs.

## One realm

Every customer uses realm `aevico`. Google and Microsoft are identity providers inside that realm. They are not realms of their own.

Postgres separates customers. The person who completes signup is the organization `owner`. Invited people are `organization_members` of that organization and resolve to the same tenant. Keycloak does not hold the organization, the plan, or the wallet.

The client the portal uses is `aevico-portal`. Its secret is `aevico-portal-oidc`.

## Three ways to sign in

All three create or match a user in realm `aevico`, then a profile row in `console_users`.

**Email and password.** The person types an address and a password on the Aevico signup page. The portal creates the Keycloak user through the admin API and sets the password there. An address ending in `gmail.com` or `outlook.com` is still a local user. Google and Microsoft are not involved. Verification mail goes out through SMTP. That mailbox is not an identity provider.

**Google.** The person chooses Google on the portal. The browser goes to Google, then back to Keycloak. The OAuth client id and secret come from Google Cloud and are stored in secret `aevico-idp-google`. This provider stays off until that secret exists.

**Microsoft.** Same flow, with an app registration in Microsoft Entra. The id and secret are stored in `aevico-idp-microsoft`. This provider stays off until that secret exists.

The Aevico portal is the only signup, organization, and subscription screen. The Keycloak account console and the Keycloak registration page are not part of onboarding. Google and Microsoft show their own consent screen only after the person chooses that provider. A later login redirect may be themed to look like Aevico.

`keycloak.registrationAllowed` is `true` in the lab values today. The target is off: the hosted registration page is disabled, and only the portal creates users.

## Tokens

Envoy validates bearer tokens locally with the realm's cached JWKS. It does not call Keycloak on each request. Access tokens last about five minutes. A refresh token renews them.

Authorization is separate. The token proves who the person is (`sub`, email). The api-service loads `console_users` by `keycloak_sub`, then the organization role and the tenant plan. A valid token does not by itself grant a product.

Envoy OIDC, when enabled, covers the portal route. `/api` accepts the bearer JWT. The issuer Envoy fetches must be reachable from the pod. The browser redirect stays on the public URL. `http://localhost:8080/auth/realms/aevico` works in a browser on the lab machine and fails as the in-cluster discovery URL.

`auth.oidc.enabled` is `false` today. Envoy only reverse-proxies `/auth` to Keycloak. It does not authenticate yet.

## Production posture

The lab is reachable at `http://localhost:8080/auth/`, and `/auth/` currently redirects to the admin console. Keycloak also uses the Postgres superuser. That is lab-only.

Before a public hostname:

- Serve the realm over HTTPS. Leave the admin console off the public Gateway.
- Give Keycloak its own database user on the `keycloak` database.
- Turn off hosted registration. Keep brute-force protection and a password policy on.
- Configure SMTP for verification and password reset.
- Point Envoy's issuer at the in-cluster realm URL, and keep the public URL for the browser only.
- Back up the realm keys with the database. A lost signing key invalidates every session.

## Current lab

| Item | State |
|---|---|
| Realm `aevico`, client `aevico-portal` | Created by `kcadm` in `infra/scripts/bootstrap.sh` |
| Demo user `demo@aevico.com` | Created with the lab password in `infra/.local/credentials.txt` |
| Google and Microsoft providers | Values exist, `enabled: false` |
| Envoy OIDC | `auth.oidc.enabled: false` |
| Health | Management port 9000, paths `/auth/health/started` and `/auth/health/ready` |

## Out of scope

- A realm per customer, per product, or per email domain.
- Auth0, Clerk, Cognito, or WorkOS in front of or behind Keycloak.
- Letting the api-service store or check passwords.
- Metering, Lago, and Razorpay. Those stay on the tenant wallet.
