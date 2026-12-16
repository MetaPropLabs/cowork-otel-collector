# Cowork OTEL Collector → Honeycomb (raw + redacted)

A single [OpenTelemetry Collector](https://opentelemetry.io/docs/collector/) that
receives telemetry from Cowork (Claude) and fans it out into **two Honeycomb
datasets at once**:

- **`cowork-raw`** - everything, untouched, tagged `redaction.state=raw`
- **`cowork-redacted`** - the same events, limited to an allowlist of
  non-content fields with the email hashed, tagged `redaction.state=redacted`

The same `prompt.id` lands in both datasets, so you can pull up a redacted event
and its raw counterpart side by side.

> **Setting this up?** Follow the step-by-step [**deployment runbook**](./docs/RUNBOOK.md) -
> a ~30-minute, copy-paste guide to deploying the collector on Google Cloud Run,
> wiring up Honeycomb, pointing Cowork at it, and verifying the side-by-side
> datasets. Includes troubleshooting and teardown.

## Why

We want full-fidelity telemetry for debugging, but we don't want sensitive
content (prompt text, file paths, tool arguments, user email) sitting readable in
a dataset that more people can query. Rather than choose one or the other, the
collector duplicates each incoming log into two pipelines:

- The **raw** pipeline changes nothing - it just tags the event.
- The **redacted** pipeline keeps only an allowlist of fields, hashes
  `user.email` so it stays correlatable but not readable, and tags the event.

Access to each dataset can then be governed independently in Honeycomb.

## What the redacted pipeline removes

The redacted pipeline drops every field that isn't listed in `allowed_keys`. That
includes fields Anthropic adds later, so a new one can't leak by default. The
tradeoff is that a useful new field stays hidden until you add it.

| Removed | Examples |
| ------- | -------- |
| Content | `prompt`, `prompt_text`, `response`, `error`, `tool_input`, `tool_parameters`, raw API bodies, the log body text |
| Paths | `workspace.host_paths` |
| Personal data | `process.owner`, `host.name`, `user.groups`, `user.id` |
| Names that can identify a client or project | `vcs.*`, command, skill, plugin and MCP server names, custom resource attributes |

It keeps session, prompt and account IDs, the model, cost, tokens, durations,
sizes, tool names and approval decisions. Two limits to know about:

- `user.account_id` and `user.account_uuid` are kept for analytics. They aren't
  readable, but a Claude admin can look up the person behind them.
- `prompt.id` is the same in both datasets, so anyone who can read both can link
  a redacted event to its raw content.

To keep another field, add its exact name to `allowed_keys` in the config.

### What Cowork sends

Current versions of Claude Desktop send metadata only. Prompts, replies and tool
details are sent only when content capture is turned on, for example with the
`otlpContentCapture` key on a device. Some older versions can send content when
that key isn't set.

Connected folder paths (`workspace.host_paths`) and API error text are sent
whatever the content setting. So is `user.email` when people sign in with a
Claude account, although it can be missing from cloud sessions. See Anthropic's
[Cowork monitoring reference](https://claude.com/docs/cowork/monitoring).

## How it works

```
                ┌─────────────────────────────┐
                │  OTEL Collector (this repo)  │
 Cowork  ──OTLP─▶  bearer-token auth gate      │
 (HTTP)         │      │                        │
                │      ├─▶ tag raw ───────────────▶ Honeycomb: cowork-raw
                │      └─▶ redact + tag ───────────▶ Honeycomb: cowork-redacted
                └─────────────────────────────┘
```

- **Receiver:** OTLP over HTTP. Listens on `:8080` (Cloud Run routes `443 → $PORT`,
  which is `8080`). Running locally? Switch the receiver endpoint to
  `0.0.0.0:4318` - see the comment in the config.
- **Auth:** The collector enforces a `bearertokenauth` extension - any POST whose
  `Authorization` header doesn't match `OTEL_INGEST_TOKEN` is rejected. Cloud Run
  IAM is left open because Cowork can't present a Google identity token, so the
  bearer token *is* the gate.
- **Dataset naming:** Each pipeline routes to its own dataset two ways for safety -
  it sets `service.name` (`cowork-raw` / `cowork-redacted`) and the matching
  `x-honeycomb-dataset` header. In Honeycomb Environments mode, `service.name`
  takes precedence for logs; in Classic mode, the `x-honeycomb-dataset` header is
  required. Setting both means routing works in either mode.

Everything is defined in [`honeycomb-sidebyside-collector.yaml`](./honeycomb-sidebyside-collector.yaml).

## Configuration

Environment variables (see [`.env.example`](./.env.example)):

| Variable             | Purpose                                                        |
| -------------------- | ------------------------------------------------------------- |
| `HONEYCOMB_API_KEY`  | Honeycomb ingest key, sent as `x-honeycomb-team`.             |
| `OTEL_INGEST_TOKEN`  | Shared secret required in the `Authorization: Bearer` header. |
| `REDACTION_HMAC_KEY` | Key for hashing `user.email`, at least 32 bytes. The collector won't start without it. |

Copy the template and fill it in:

```bash
cp .env.example .env
# edit .env
```

`.env` is gitignored - keep real keys out of version control.

## Run locally

```bash
docker build -t cowork-otel .
docker run --rm -p 8080:8080 --env-file .env cowork-otel
```

(For local use you may prefer to switch the receiver endpoint to `0.0.0.0:4318`
in the config, the conventional OTLP/HTTP port.)

## Deploy (Cloud Run)

The [`Dockerfile`](./Dockerfile) bakes the config into the
`otel/opentelemetry-collector-contrib` image. Build, push, and deploy to Cloud
Run, supplying `HONEYCOMB_API_KEY` and `OTEL_INGEST_TOKEN` as service
environment variables / secrets. Cloud Run sends traffic to `$PORT` (`8080`),
which the receiver already listens on.

For a complete, copy-paste walkthrough (secrets, deploy command, pointing Cowork
at the endpoint, verification, and troubleshooting), see the
[**deployment runbook**](./docs/RUNBOOK.md).

## Files

- `honeycomb-sidebyside-collector.yaml` - the collector pipeline definition.
- `Dockerfile` - packages the config into the contrib collector image.
- `.env.example` - template for required environment variables.
- [`docs/RUNBOOK.md`](./docs/RUNBOOK.md) - step-by-step Cloud Run + Honeycomb deployment guide.

## License

[MIT](./LICENSE) © 2026 MetaProp Labs
