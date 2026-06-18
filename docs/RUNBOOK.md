# RUNBOOK: Cowork OTEL side-by-side redaction demo (Google Cloud Run + Honeycomb)

Follow this top to bottom. End state: Cowork streams events to one collector on Cloud Run, which fans them into two Honeycomb datasets, `cowork-raw` and `cowork-redacted`, that you view side by side.

Time: ~30 minutes the first time. Cost: effectively $0 (Cloud Run idles at zero, Honeycomb free tier).

You will run all commands in your own terminal (or Google Cloud Shell), because they use your Google login. Claude cannot run these for you.

---

## Prerequisites checklist
- [ ] A Google Cloud project with billing enabled. (Console > create project, confirm billing.)
- [ ] `gcloud` CLI installed and logged in, OR just open Google Cloud Shell in the browser (gcloud is preinstalled there).
- [ ] A free Honeycomb account.
- [ ] The two files from this folder: `collector-config.yaml` and the `Dockerfile` you create in Step 2.

---

## Step 1 — Honeycomb key
1. Create a free team at honeycomb.io.
2. Account/Environment settings > API Keys > copy the ingest key. This is your `HONEYCOMB_API_KEY`.
3. Datasets `cowork-raw` and `cowork-redacted` create themselves on first event. Nothing to set up.

---

## Step 2 — Put the build files in one folder
Put `collector-config.yaml` (already in this outputs folder) in an empty working directory, then create a `Dockerfile` beside it:

```dockerfile
# Pinned to a specific release for reproducible builds (verified latest 2026-06-18).
FROM otel/opentelemetry-collector-contrib:0.154.0
COPY collector-config.yaml /etc/otelcol/config.yaml
CMD ["--config=/etc/otelcol/config.yaml"]
```

A ready-made `Dockerfile` with this content is already in this outputs folder, so you can just use it.

The collector config listens on `:8080` because Cloud Run routes inbound 443 to the container's port. Leave it at 8080 for Cloud Run.

---

## Step 3 — One-time gcloud setup
```bash
gcloud auth login
gcloud config set project YOUR_PROJECT_ID
```
On the first deploy, gcloud will offer to enable the Cloud Run, Cloud Build, and Artifact Registry APIs. Say yes.

---

## Step 4 — Create two secrets in Secret Manager
The collector needs two values: the Honeycomb key (downstream auth) and an ingest token (the gate that authenticates Cowork to the collector). Both go in Secret Manager so neither sits in plaintext service config.
```bash
gcloud services enable secretmanager.googleapis.com

# 1) Honeycomb ingest key
printf "YOUR_HONEYCOMB_KEY" | gcloud secrets create honeycomb-key --data-file=-

# 2) A random ingest token Cowork will present. Generate and store it:
openssl rand -hex 32 | tr -d '\n' | gcloud secrets create otel-ingest-token --data-file=-

# Print the token so you can paste it into Cowork in Step 6:
gcloud secrets versions access latest --secret=otel-ingest-token; echo
```
Keep that token handy. It is the bearer token Cowork sends, and the collector rejects any request without it.

---

## Step 5 — Deploy
From the folder with the Dockerfile and yaml:
```bash
gcloud run deploy cowork-otel-collector \
  --source . \
  --region us-east1 \
  --allow-unauthenticated \
  --port 8080 \
  --set-secrets HONEYCOMB_API_KEY=honeycomb-key:latest,OTEL_INGEST_TOKEN=otel-ingest-token:latest
```

About `--allow-unauthenticated`: it disables Cloud Run's *Google IAM* gate, which is required because Cowork cannot present a Google identity token. It does NOT mean the endpoint is open. The collector enforces its own bearer-token check (the `OTEL_INGEST_TOKEN` above), so any request without the matching `Authorization: Bearer` header is rejected at the collector. That token check is your real auth boundary.

What happens: Cloud Build packages the Dockerfile into a container image, pushes it to Artifact Registry, and Cloud Run boots the first revision. It prints a URL like:
```
https://cowork-otel-collector-xxxx.us-east1.run.app
```
Copy that URL. That is your collector endpoint.

---

## Step 6 — Point Cowork at it
Admin settings > Cowork:
- OTLP endpoint: the Cloud Run URL (no port; 443 maps to the container's 8080)
- OTLP protocol: `http/protobuf`
- OTLP headers: `Authorization=Bearer <the otel-ingest-token from Step 4>`
- Save.
- Start a NEW Cowork session. Settings load at session start, so existing sessions will not pick this up.
- If your org has network egress restrictions on, add the Cloud Run domain under Admin settings > Capabilities > Network egress, or events are silently dropped.

---

## Step 7 — Verify
1. In Cowork, run any prompt (e.g. "list files in this folder").
2. Check the collector is receiving:
   ```bash
   gcloud run services logs read cowork-otel-collector --region us-east1
   ```
3. In Honeycomb, open the `cowork-raw` dataset. You should see `user_prompt`, `tool_result`, `api_request` events with a `prompt` field populated.
4. Open `cowork-redacted`. Same events, same `prompt.id`, but `prompt` / `tool_input` are gone and `user.email` is hashed.

### The side-by-side
Open both datasets in two tabs, grab the `prompt.id` from any event, and query each with `prompt.id = <that id>`. Identical event, sensitive columns present in one and stripped in the other. That is the demo.

---

## Updating later
Edit `collector-config.yaml`, rerun the Step 5 deploy command. That creates a new revision live in seconds. To roll back, use the Revisions tab in the Console (or `gcloud run services update-traffic`) to send traffic to the prior revision.

## Tear down (stops everything)
```bash
gcloud run services delete cowork-otel-collector --region us-east1
```

---

## Troubleshooting
- **No events anywhere.** Did you start a NEW Cowork session after saving settings? Old sessions don't reload config.
- **No events, egress on.** Allowlist the Cloud Run domain under Capabilities > Network egress.
- **Collector logs show auth 401 from Honeycomb.** Key wrong or secret not mounted. Re-check `HONEYCOMB_API_KEY`.
- **First event after idle is slow.** Cold start while Cloud Run spins an instance up from zero. Normal. Ignore for a demo.
- **Browser GET to the URL 404s.** Expected. The collector only answers OTLP POSTs on `/v1/logs`, not a root GET.
- **Events rejected / 401 at the collector.** The `Authorization: Bearer` header in Cowork doesn't match `OTEL_INGEST_TOKEN`. Re-print the token with `gcloud secrets versions access latest --secret=otel-ingest-token` and paste it exactly.
- **Rotating the token later.** Add a new secret version (`... | gcloud secrets versions add otel-ingest-token --data-file=-`), redeploy, update the header in Cowork.
- **Deploy warns "Setting IAM policy failed ... allUsers", and the URL returns a Google `403 Forbidden` HTML page.** Your Google org enforces Domain Restricted Sharing, which blocks the `allUsers` binding that `--allow-unauthenticated` needs. Google's recommended fix for this is to disable the Cloud Run Invoker IAM check on the service (needs `roles/run.admin`, no org-policy change):
  ```bash
  gcloud run services update cowork-otel-collector --region=us-east1 --no-invoker-iam-check
  ```
  This makes the service publicly reachable without an `allUsers` binding. The collector's own bearer-token check is still your auth boundary. Re-enable later with `--invoker-iam-check` if needed.
  - **After disabling the invoker check, drop `--allow-unauthenticated` from future deploys.** It's now redundant and will keep printing a harmless "Setting IAM policy failed ... allUsers" warning on every deploy because DRS blocks the binding. The disabled invoker check (which persists across deploys) is what keeps the service public. Verify public access any time with a GET to the URL: the collector's `401` (missing auth header) means open; a Google `403` HTML page means re-locked.
- **First-deploy IAM gaps.** Source deploys build/run as the Compute Engine default service account. On a new project grant it `roles/cloudbuild.builds.builder` (build) and `roles/secretmanager.secretAccessor` on each secret (runtime) before deploy succeeds.

---

## What the redaction does (edit to taste, in the yaml)
- `prompt` deleted
- `tool_input` deleted
- `tool_parameters` deleted
- `user.email` hashed (still correlatable, not readable)
- everything else passes through unchanged

Swap a `delete` for a transform-processor `replace_pattern` if you want partial masking instead of full removal.
