# Integration decisions

Decisions from the platform and PolyFeed integration discussions. This is the working agreement. It does not replace `prompts/aevico-platform-prompt`.

PolyFeed stays the application. The platform repo owns the cluster, the edge, and the shared services. PolyFeed is brought in as a git submodule. The portal folder inside the submodule stays `aevico-web`. The Kubernetes Service name is `frontend`. `PolyFeed/frontend` (the other Next app, port 3001) is not the portal. `cmd/api` is not a standalone module: it imports the shared `internal/` packages, and the workers import most of the same packages. Copying only `cmd/api` does not build, and a second signup API is not written.

## Two products, one account

Intelligence (`news`, `mi`, `threat`, `monitor`) and Token Factory (`token_factory`) meet at the account and the wallet. After that they run apart.

They share one organization, one tenant, one Lago customer, and one wallet. Token Factory is another `tenant_products` row. There is no second user table and no second subscription.

| | Intelligence | Token Factory |
|---|---|---|
| Product ids | `news`, `mi`, `threat`, `monitor` | `token_factory` |
| What it runs | Sources, feeds, search, monitors in Postgres | A deployment row: model, serverless or dedicated, status, LiteLLM key |
| Request path | Portal to api-service to Postgres | Client to LiteLLM to the model |
| Meter | API calls, counted in Redis, posted to Lago as `aevico_api_calls` | `input_tokens` and `output_tokens` from LiteLLM into Lago |
| GPU | None | Later, and only for that deployment |

An intelligence request never goes through LiteLLM. A token request never writes a source or a feed. Both draw the same wallet.

`token_factory` is not a source `product_line`. Source rows stay `news`, `mi`, `threat`, or `monitor`. Stored values `leads` and `government` keep folding into `mi`.

Customer-facing names, from PolyFeed: Data Nexus, News & Media Intelligence, Market Intelligence, Threat Intelligence, Observability / Monitor, Token Factory. AI FinOps Governance is marketing only until it has a product id. `intelligence-spine`, `threat-guardrails`, and `finops-engine` are later private services, not products a customer buys.

Old entitlement codes are a one-time alias, not a second catalog: `polyfeed`, `polysearch`, `polymonitor`, `polyintel`, `polyrag` (product UUIDs `10000000-…0001` through `0005`) map onto `news`, `mi`, `threat`, `monitor`, and `token_factory`.

## Account, people, and billing

Signup creates the user, the tenant, one `tenant_products` row, and the organization in one transaction. `organizations.tenant_id` is required and the two records stay 1:1.

The organization is the people record: members, invites, roles. The tenant is the data-plane and billing record: sources, feeds, settings, `tenant_products`, plan, Lago customer. The person who signs up through the subscription page is the organization `owner`. That owner invites other people. An invite adds an `organization_members` row on the same organization, so every member resolves to the same `tenant_id` and the same plan.

Usage from the owner, an admin, an invited member, or an `sk-aevico-...` key increments that one tenant. Lago has one customer and one wallet for the tenant. Inviting a person does not open a second subscription. Per-user and per-key totals are for the usage screen. The invoice stays one. This is the normal B2B shape: the account is billed, the members sit on it.

## Identity

The identity design is `docs/design/iam.md`. Keycloak owns users and passwords. The Aevico portal is the only signup, organization, and subscription UI. The Keycloak admin console and the default registration page are not part of onboarding. Google and Microsoft consent screens appear only when the user chooses those identity providers. A later login redirect may be themed to look like Aevico.

`console_users` stays as the profile: `keycloak_sub`, email, display name, status. `password_hash` stops being the source of truth. `console_sessions` is not the login record.

Envoy validates bearer tokens locally with cached JWKS. It does not call Keycloak on each request. Access tokens stay short (about five minutes) and refresh tokens renew them. Authentication and authorization are separate. Envoy OIDC covers the portal route. `/api` uses the bearer JWT. `sk-aevico-...` keys live in the API and Redis and are not Keycloak tokens.

The in-cluster issuer used for discovery must be reachable from Envoy. The browser redirect URL stays the public URL. `http://localhost:8080/auth/realms/aevico` works for a browser on the lab machine and does not work as the issuer fetched from inside a pod.

## Billing

Stripe is out. India payments go through Razorpay into a Lago wallet. Razorpay collects the payment and the GST. Lago is the balance and the system of record. Razorpay is not a second subscription system.

`stripe_customer_id`, `stripe_subscription_id`, `stripe_checkout_session_id`, and `stripe_webhook_events` are leftover. `billing_status` remains only as a local copy of the Lago wallet state. The Lago customer id lives on the tenant, because billing is already keyed by `tenant_id`.

Plans in `tenant_plans` stay the allowance: sources, items per day, automations, actions per day, languages. `tenant_usage_daily` and `UsageLimiter` keep enforcing those caps. They are not the money meter.

## Metering

Two meters, one wallet.

**Intelligence API calls.** The api-service resolves `tenant_id` from the user token or the `sk-aevico-...` key. It increments Redis (`aevico:usage:{tenant_id}:api_calls:{utc_day}`) and returns. Postgres is not written on that request. About once a minute a rollup writes a small chart row and sends Lago the metric `aevico_api_calls` for that tenant. The api-service holds a short-lived copy of the wallet balance and refuses the call when the balance is empty, so Lago is not on the request path.

Count search, ingest, export, and monitor runs. A page load is not a billable call. `tenant_llm_usage` stays the intelligence product's own rewrite counter. It is not the customer Token Factory meter and it is not the HTTP request counter.

**Token Factory.** LiteLLM meters inference tokens only. Those sync to Lago as `input_tokens` and `output_tokens` on the same tenant wallet. Later serverless and dedicated deployments are `inference_deployments` rows (tenant, mode, model, status, LiteLLM key) and use this same token path. They do not add user or subscription tables.

## What the cluster runs

Platform services deploy to kind or a real cluster from one Helm values file. User model pods (vLLM) stay out until GPU nodes exist. llm-d is installed with an empty pool (`app: aevico-vllm`) and creates no model pods.

Installed by `infra/scripts/bootstrap.sh` on the existing kind cluster `platform-lab`: Gateway API CRDs, inference-extension CRDs, cert-manager, the existing Envoy Gateway controller (not a second one), Postgres, Redis, NATS, LiteLLM, llm-d, then the platform chart (ClusterIssuer `letsencrypt-prod`, GatewayClass `aevico`, Gateway `aevico-public`, Keycloak, LiteLLM route, Keycloak route).

The lab edge is HTTP on host port 8080. The Envoy proxy is pinned to the kind control-plane with host ports because a NodePort through docker-proxy did not return traffic. That hostname is kind-specific. Let's Encrypt does not issue for localhost. HTTPS stays unprogrammed until a real DNS name and certificate exist.

Keycloak is our Deployment (`/auth`, management health on port 9000 at `/auth/health/*`), not the codecentric chart. Realm `aevico`, client `aevico-portal`, and the demo user are created by `kcadm` in the bootstrap script. Google and Microsoft identity providers stay off until their secrets exist. `auth.oidc.enabled` is false: Envoy reverse-proxies `/auth` and `/v1` and does not authenticate yet. Frontend and api-service routes stay off until the submodule images exist.

Postgres, Redis, and NATS come from upstream charts. LiteLLM and Keycloak are Deployments in the platform chart because no suitable upstream chart was found. cert-manager and the Envoy controller are cluster-scoped and stay their own releases. The chart does not also create the `aevico` namespace, because bootstrap creates it first.

Lab shortcuts still in place: Postgres superuser shared by Keycloak and LiteLLM, Bitnami images swapped to `bitnamilegacy`, and realm setup done imperatively in the bootstrap script rather than by the chart.

## Not done yet

- PolyFeed is the `polyfeed` submodule, tracking `main` of `fyviro/PolyFeed` (`0d8d3b57`). The portal and api-service are running on kind: `http://localhost:8080/` serves `aevico-web`, and the API uses the `polyfeed` database with its SQL migrations. The public `/api` route stays off because the portal's Next.js handlers own that prefix and call `api-service` in-cluster. `/v1` stays on LiteLLM. The local PolyFeed branch `aevico-tokenfactory` is not on the remote, so its Token Factory commit and uncommitted files are not in the submodule.
- Portal signup that hides Keycloak, then Envoy JWT on `/api` with an in-cluster issuer.
- `keycloak_sub` on `console_users`, `password_hash` no longer required, `organizations.tenant_id` required.
- Alias the old `poly*` product codes. Add `token_factory`.
- Replace Stripe fields with the Lago customer. Razorpay wallet top-up. Redis meter, rollup, and the `aevico_api_calls` metric.
- `inference_deployments` when Token Factory serverless or dedicated work starts.
- A public hostname and a real certificate. Identity-provider secrets for Google and Microsoft.
