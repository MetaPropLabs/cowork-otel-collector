# RUNBOOK: Cowork OTEL side-by-side redaction demo (Google Cloud Run + Honeycomb)

Follow this top to bottom. End state: Cowork streams events to one collector on Cloud Run, which fans them into two Honeycomb datasets, `cowork-raw` and `cowork-redacted`, that you view side by side.

Time: about 30 minutes the first time, plus however long your device management tool takes to apply the setting in Step 6.

Cost: usually free for a short demo. The deploy command keeps the CPU on for as long as an instance is running, which can be up to 15 minutes after the last request. Cloud Run's monthly free tier covers 240,000 vCPU-seconds of that, or about 66 hours at 1 vCPU. Steady traffic from many people can go past it, so check [Cloud Run pricing](https://cloud.google.com/run/pricing) and [Honeycomb pricing](https://www.honeycomb.io/pricing) before a wider rollout.

Run the commands in your own terminal or in Google Cloud Shell, because they use your Google login.

---

## Prerequisites checklist
- [ ] A Google Cloud project with billing enabled.
- [ ] The `gcloud` CLI installed and logged in, or Google Cloud Shell, where it is preinstalled.
- [ ] A free Honeycomb account.
- [ ] Permission to change your Claude organization's settings.
- [ ] One demo computer with Claude Desktop 1.15962.0 or later, and a device management tool that can deploy a setting to it (Step 6).

---

## Step 1: Honeycomb key
1. Create a free team at honeycomb.io.
2. In your environment's settings, under API Keys, create an **ingest key**. Turn on **Can create services/datasets** as you create it, because that permission can't be changed later. This key is your `HONEYCOMB_API_KEY`.
3. The datasets `cowork-raw` and `cowork-redacted` create themselves on the first event.

If your Honeycomb team is in the EU region, also set `HONEYCOMB_ENDPOINT` in Step 5.

---

## Step 2: Get the code
```bash
git clone https://github.com/MetaPropLabs/cowork-otel-collector.git
cd cowork-otel-collector
```
The [`Dockerfile`](../Dockerfile) packages [`honeycomb-sidebyside-collector.yaml`](../honeycomb-sidebyside-collector.yaml) into a pinned collector image. The config listens on `:8080`, the port Cloud Run sends traffic to.

If you have Docker, you can check the redaction before deploying. The test uses fake data and sends nothing to Honeycomb:
```bash
scripts/test-redaction.sh
```

---

## Step 3: One-time gcloud setup
```bash
gcloud auth login
gcloud config set project YOUR_PROJECT_ID
gcloud services enable run.googleapis.com cloudbuild.googleapis.com \
  artifactregistry.googleapis.com secretmanager.googleapis.com
```
Source deploys build and run as the Compute Engine default service account. On a new project, let it build:
```bash
PROJECT_ID="$(gcloud config get-value project)"
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
SERVICE_ACCOUNT="$PROJECT_NUMBER-compute@developer.gserviceaccount.com"

gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:$SERVICE_ACCOUNT" --role=roles/cloudbuild.builds.builder
```

---

## Step 4: Create three secrets
The collector won't start unless the ingest token and the hash key are set.
```bash
# 1) Honeycomb ingest key. Paste it at the prompt; it isn't shown or saved in your shell history.
read -rs HONEYCOMB_KEY && printf '%s' "$HONEYCOMB_KEY" | gcloud secrets create honeycomb-key --data-file=-
unset HONEYCOMB_KEY

# 2) The token Cowork presents to the collector
openssl rand -hex 32 | tr -d '\n' | gcloud secrets create otel-ingest-token --data-file=-

# 3) The key that hashes user.email in the redacted dataset
openssl rand -hex 32 | tr -d '\n' | gcloud secrets create redaction-hmac-key --data-file=-
```
Let the service read them, in the same terminal as Step 3:
```bash
for SECRET in honeycomb-key otel-ingest-token redaction-hmac-key; do
  gcloud secrets add-iam-policy-binding "$SECRET" \
    --member="serviceAccount:$SERVICE_ACCOUNT" --role=roles/secretmanager.secretAccessor
done
```

---

## Step 5: Deploy
From the repo folder:
```bash
gcloud run deploy cowork-otel-collector \
  --source . \
  --region us-east1 \
  --port 8080 \
  --memory 512Mi \
  --max-instances 2 \
  --no-cpu-throttling \
  --no-invoker-iam-check \
  --set-secrets HONEYCOMB_API_KEY=honeycomb-key:1,OTEL_INGEST_TOKEN=otel-ingest-token:1,REDACTION_HMAC_KEY=redaction-hmac-key:1
```
For a Honeycomb EU team, add `--set-env-vars HONEYCOMB_ENDPOINT=https://api.eu1.honeycomb.io`.

What the less obvious flags do:
- **`--no-cpu-throttling`** keeps the CPU on between requests. The collector answers Cowork first and sends to Honeycomb a moment later. Without this flag Cloud Run can pause it in between, and events can be delayed or lost.
- **`--no-invoker-iam-check`** turns off Google's own sign-in check, because Cowork can't present a Google identity token. The endpoint still isn't open: the collector rejects any request without the matching `Authorization: Bearer` header. That token is your auth boundary. This is [Google's recommended way](https://docs.cloud.google.com/run/docs/authenticating/public) to make a service public, and it works in organizations that block public access bindings.
- **`:1`** pins each secret to a version, as [Google recommends](https://docs.cloud.google.com/run/docs/configuring/services/secrets) for secrets used as environment variables. If a secret already existed, use its current version number.

The command prints a URL like this, which is your collector endpoint:
```
https://cowork-otel-collector-xxxx.us-east1.run.app
```

---

## Step 6: Point Cowork at it

### Connect the organization
In Claude, go to **Organization settings > Data and privacy > Monitoring** and open the Cowork item:
- **OTLP endpoint:** the Cloud Run URL, with no port
- **OTLP protocol:** `http/protobuf`
- **OTLP headers:** `Authorization=Bearer <token>`. Print the token with:
  ```bash
  gcloud secrets versions access 1 --secret=otel-ingest-token; echo
  ```

Save. This applies to the whole organization, so everyone's Cowork metadata starts flowing to both datasets, including emails and folder paths in `cowork-raw`. Cowork adds the collector to its own network allowlist.

### Turn on content for the demo computer only
By default, current versions of Claude Desktop send metadata only. Prompts and tool details are missing from **both** datasets, so there is little to compare.

With your device management tool, set this managed key for Claude Desktop (`com.anthropic.claudefordesktop` on macOS) on the demo computer:

| Key | Value |
| --- | ----- |
| `otlpContentCapture` | `["userPrompts","toolDetails"]` |

`userPrompts` also turns on Claude's replies. Anthropic documents [the key](https://claude.com/docs/cowork/monitoring) and [where it goes on each operating system](https://claude.com/docs/third-party/claude-desktop/configuration-format.md).

> **Leave the Content capture checkboxes in Organization settings alone for a demo.** They apply to everyone, and would send the whole organization's prompts to `cowork-raw`.

Quit and reopen Claude Desktop, then start a **new** Cowork session. Sessions that are already running keep their old settings.

---

## Step 7: Verify
1. In Cowork on the demo computer, run any prompt, for example "list files in this folder".
2. Check the collector's logs for errors. It doesn't log each event, so no output after startup is normal:
   ```bash
   gcloud run services logs read cowork-otel-collector --region us-east1
   ```
3. In Honeycomb, open `cowork-raw`. You should see `user_prompt`, `tool_result` and `api_request` events, with `prompt` filled in.
4. Open `cowork-redacted`. The same events are there with the same `prompt.id`. `prompt`, `response`, `tool_input`, `error` and `workspace.host_paths` are gone, and `user.email` is a hash.

### The side-by-side
Open both datasets in two tabs, take the `prompt.id` from any event, and query each with `prompt.id = <that id>`. It is the same event, with the sensitive columns present in one and missing from the other. That is the demo.

---

## Updating later
Edit the config, run `scripts/test-redaction.sh`, then rerun the Step 5 command. To roll back, send traffic to the prior revision from the Revisions tab in the Console, or with `gcloud run services update-traffic`.

**Keeping another field.** Add its exact name to `allowed_keys` in `honeycomb-sidebyside-collector.yaml`. Add it to `test/fixtures/claude-events.json` and `test/expected-redacted-fields.txt` too, or the test fails.

**Rotating a secret.** Add a new version, for example:
```bash
openssl rand -hex 32 | tr -d '\n' | gcloud secrets versions add otel-ingest-token --data-file=-
```
Then redeploy with the new version number in `--set-secrets`. For the ingest token, update the header in Claude's settings straight after, because events are rejected until the two match. Changing `redaction-hmac-key` changes every email hash, so new events no longer line up with old ones.

## Tear down
First clear the endpoint in Claude's Monitoring settings, so Cowork stops sending. Then:
```bash
gcloud run services delete cowork-otel-collector --region us-east1
for SECRET in honeycomb-key otel-ingest-token redaction-hmac-key; do
  gcloud secrets delete "$SECRET"
done
```
Remove the `otlpContentCapture` key from the demo computer. The datasets stay in Honeycomb until you delete them there.

---

## Troubleshooting
- **No events anywhere.** Start a new Cowork session after saving the settings. Then check that the endpoint starts with `https://` and has no port.
- **Events arrive, but `prompt` is missing from `cowork-raw`.** Content capture isn't on for that computer. Check the key from Step 6, quit and reopen Claude Desktop, and start a new session.
- **The collector returns 401.** The `Authorization: Bearer` header doesn't match `OTEL_INGEST_TOKEN`. Print the token again with the Step 6 command and paste it exactly.
- **Opening the URL in a browser shows 401.** Expected. It means the service is reachable and the collector's token check is working.
- **The URL shows a Google `403 Forbidden` page.** Google's sign-in check is on again. Turn it off with `gcloud run services update cowork-otel-collector --region us-east1 --no-invoker-iam-check`, which needs `roles/run.admin`.
- **The collector logs show 401 from Honeycomb.** The ingest key is wrong, or your team is in the EU region and `HONEYCOMB_ENDPOINT` isn't set.
- **Honeycomb accepts the key, but no datasets appear.** The ingest key can't create datasets. Create a new key with that permission (Step 1).
- **The deploy fails and the logs show `hmac_key must not be empty` or `no bearer token provided`.** A secret isn't mounted. Check `--set-secrets` in the deploy command.
- **The deploy fails with a permission error on a build or a secret.** Repeat the role commands in Steps 3 and 4.
- **The first event after a quiet period is slow.** Cloud Run is starting an instance. This is normal.

---

## What the redaction does
The redacted pipeline keeps only the fields listed under `allowed_keys` and drops everything else, including fields Anthropic adds later. It replaces `user.email` with a keyed hash, and replaces the log body with the event name. The [README](../README.md#what-the-redacted-pipeline-removes) lists what is removed and why.
