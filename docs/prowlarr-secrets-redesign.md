# Prowlarr secrets redesign

This is the migration plan for moving Prowlarr indexer credentials out of
tracked or runtime-rendered indexer definitions and into the phillias BWS
project. It is deliberately scoped to Prowlarr; the full Pirate stack
migration is tracked by [pirate#43](https://github.com/phillias/pirate/issues/43).

## Target model

Each indexer credential gets one BWS secret in the `phillias` project with a
`PIRATE_PROWLARR_` prefix. The stable name is derived from the Prowlarr
definition id and credential field, for example:

```text
PIRATE_PROWLARR_RETROTOON_API_KEY
PIRATE_PROWLARR_EXAMPLETRACKER_PASSKEY
```

The secret value is never committed. A chezmoi source file under
`deploy/chezmoi/prowlarr/config/Definitions/` uses `bitwardenSecrets` with the
BWS secret UUID and renders the value only on the destination host. The
checked-in source retains the definition structure and the non-secret
metadata, so the resulting file remains reviewable without exposing a key.

The initial inventory must cover every definition setting whose name or
semantics carries an API key, passkey, token, cookie, or account credential.
For each credential, record the definition id, setting name, BWS key, and
whether the provider calls the value an API key or passkey. Definitions that
need no credential remain ordinary static YAML. Provider-specific values must
come from the existing account/vault; this migration does not invent or
rotate credentials.

## Canary: RetroToon

RetroToon is the worked example in
`deploy/chezmoi/prowlarr/config/Definitions/retrotoon.yml.tmpl`. Its API
credential is sourced from the phillias BWS secret
`PIRATE_PROWLARR_RETROTOON_API_KEY` and is referenced by UUID in the template.
The source template contains no secret value. The canary is applied with:

```bash
chezmoi --source deploy/chezmoi --destination . apply -- prowlarr
```

After rendering, Prowlarr reloads the Definition and the canary is created
through `POST /api/v1/indexer` using the rendered credential. The proof for
this change is a successful Prowlarr indexer test/search against RetroToon;
the credential itself is never included in logs, API payload captures, or git.

On oci1, the rendered Definition loaded into the live schema and
`POST /api/v1/indexer/test` executed the real RetroToon search request. The
provider returned HTTP 401 for the existing account credential, so Prowlarr
returned HTTP 400 and correctly refused to save the canary. This is an
intentional failing-indexer canary: it proves the BWS-rendered value reached
the provider without claiming that the provider account is currently valid.
Once the provider credential is repaired, rerun the same test and create the
indexer through `POST /api/v1/indexer`; no source-template change is needed.

## Compose and deployment wiring

The compose service continues to mount `./prowlarr/config:/config`; compose
does not receive individual indexer credentials as environment variables.
The host-side chezmoi render is the secret boundary, and Prowlarr reads the
rendered Definition from `/config/Definitions`. `PIRATE_PROWLARR_API_KEY`
remains the Prowlarr application API key used by compose consumers and is
separate from indexer-provider credentials.

The deployment sequence is:

1. Add or verify the BWS secret in the phillias project, using the
   `PIRATE_PROWLARR_<DEFINITION_ID>_<FIELD>` name.
2. Review and apply the matching chezmoi template on the target host.
3. Confirm the rendered file contains the expected definition structure but
   do not print or persist the credential in diagnostics.
4. Reload/restart only Prowlarr if needed, create or update the indexer via
   its API, and run the built-in indexer test plus one representative search.
5. Remove the old runtime/static credential source only after the new path is
   proven and backed up.

## Rotation order

Rotation is intentionally deferred until templating is proven. Once the
pattern is accepted, rotate one provider at a time:

1. Create the replacement value in the existing provider account and update
   the corresponding BWS secret.
2. Re-render the chezmoi source on the target host.
3. Test the indexer and run a representative search.
4. Update downstream consumers only if the Prowlarr application API key is
   being rotated; provider keys stay inside Prowlarr.
5. Revoke the old provider value after the live test succeeds, then continue
   to the next indexer.

No application API-key rotation is part of this canary.

## Guardrails

- Run gitleaks on the branch and review the report for credential findings;
  any newly introduced finding fails the change.
- Never put a BWS value, rendered `config/Definitions` file, shell-expanded
  API payload, or debug response containing credentials in git, PR text, or
  CI artifacts.
- Keep runtime files ignored and apply templates from a checked-in source
  directory. Do not copy a live SQLite database while Prowlarr is running.
- Treat failed tests by category (provider down, invalid credential,
  Cloudflare/challenge, parser regression, or network/proxy failure) before
  changing engines or rotating secrets.
- The full definition sweep, provider inventory, and any non-Prowlarr stack
  changes remain in pirate#43; this document and the RetroToon canary prove
  the pattern only.

## Greenfield restore

The checked-in registration inventory is split between
`prowlarr/indexers/public.json` and seven short-lived chezmoi templates under
`deploy/chezmoi/prowlarr/config/indexers/`. The templates read their provider
credentials with `bitwardenSecrets`; rendered JSON is mode `0600` and removed
after bootstrap. The inventory includes the four API-key providers from the
primary restore plus the account fields for SpeedApp, RuTracker, and the
RoTorrent API definition, which are also vaulted rather than committed.

After BWS and the normal setup are ready, run:

```bash
./greenfield.sh --restore-prowlarr
```

This copies the tracked Prowlarr definitions, starts only the Prowlarr
container as needed, waits for its API, and creates missing indexers from the
inventory. It is idempotent by indexer name and reports each failed HTTP
registration without printing a credential.
