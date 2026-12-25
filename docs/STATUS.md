# Status

Where the project stands. Update it in the same change as the work. Last updated: 2026-12-25.

## Done and covered by `tests/run.sh` (290 checks at the time of writing)

- Renderer: profiles, placeholders (`${NAME}`, `${secrets.NAME}`, `${sq.NAME}`, `$${`), `%include`, modes, value-rules,
  env-file escaping, verbatim compose files, value precedence, `AUTOVAR_` provided variables, `DATA_ROOT` / `LOGS_ROOT` /
  `LOGS_MOUNT`, reserved-prefix refusal.
- `render.py --get`, `--tfvars` (validated VM settings, image family, optional VM service account, login role to
  the derived deploy account), `--gcp-setup` (single idempotent script, every name derived, commented optional
  VM service account, step headings and friendly error explanations, project-not-found message and commented project-creation commands),
  `--derived` (all derived names as JSON, what the workflows read), `--preflight-checks --repo OWNER/REPO [--vm-stage]`.
- `apply-config.sh`: guard rails, `--ensure-dir` for data and log folders.
- `preflight-run.py` against a local fake Google API (`tests/mock_google.py`), including `--before-vm`.
- Workflow files parse as YAML; the secret-merge jq logic was run on sample data.

## Written but never run (treat as unverified)

- **All Terraform** (`terraform/`): never planned or applied; not validated with `terraform validate`. Specifically
  unproven: `terraform_data` + `replace_triggered_by` + `ignore_changes` on the boot disk image, `allow_stopping_for_update`
  on machine type change, the `check` block on the guest attribute `apps/ready`, the cloud-config, and `resize2fs` growing
  the filesystem after a disk resize.
- **All workflows on GitHub**: the five instance callers (local reusable workflows, secret pass-through, the skip/needs
  conditions), `setup.yml`, `preflight.yml`, `infra.yml`, and the retry loop around IAP SSH. Parts of `deploy.yml` and
  the secrets/IAP login flow did run in the owner's environment earlier, before the pipeline restructuring.
- **Exact IAM roles and permission lists** in the setup script and the preflight (written from memory): infra uses
  `roles/compute.instanceAdmin.v1`, `roles/compute.securityAdmin` and bucket `roles/storage.objectUser`; deploy uses
  `roles/iap.tunnelResourceAccessor` plus the OS Login role on the VM.
  Reported on a real project: the deploy account failed the access check for `compute.projects.get` (the setup never granted it). The
  check was removed rather than the grant added, because nothing shows the deploy needs it. **Open:** if the first real SSH deploy fails on
  it (gcloud reading project metadata for OS Login), add it back to the check and grant it in the setup.
- Docker Compose reading `$`-doubled values from the rendered `.env`, the `docker compose ps --format` call on the
  Compose version in use, and the profile's fail2ban / cloudflared files running for real.
- The vault profile's compose file is **not in the repo yet** (the profile has its supporting files only).
- Newer major versions of `actions/checkout`, `google-github-actions/auth` and `setup-gcloud` were chosen from memory to
  silence the Node 20 warning; `hashicorp/setup-terraform@v3` may still warn.

## Open decisions and to-do

1. Switch the secrets wiring back to `secrets: inherit` where it works (organizations); under personal accounts keep
   `ADDITIONAL_SECRETS_JSON`. (Both paths are already merged.)
2. Bind the infra Workload Identity identity to the GitHub Environment `infra` (`assertion.environment`), with required
   reviewers and a branch rule, so only the VM job can use it. Check whether reviewers are available on the owner's plan.
3. Tunnel support: `tunnel:` and `routes:` in `app.yaml` rendering to a compose override; Cloudflare first, Tailscale
   later (Tailscale is one hostname per node); provide one or two reusable stacks as examples.
4. Decide on PyYAML (pinned with hashes, `safe_load`) for `app.yaml` and a compose service check, versus staying standard-library only.
5. CI for the shared repo itself: run `tests/run.sh`, YAML lint, `terraform fmt/validate`; pin actions by SHA; Renovate for the tag pins in instance repos.
6. Optional per-app `data.dirs` (owner and mode) for the userns-remap ownership limit.
7. Clean up whatever the first real run shows (expect fixes in the workflows and Terraform).
8. The documented option of a separate instance repo for the VM, or one VM shared by several app repos, is designed
   in (each repo has its own `gcp.env`) but untested.

## Suggested next steps

1. On a scratch Google project: run **1. Print Setup Instructions**, run the printed script, commit `gcp.env`, run **2. Check Access**,
   then **Provision Everything**. Record what fails in this file and fix it with tests where possible.
2. Add `terraform validate` and a `terraform plan` against the scratch project before tagging a release.
3. Add the vault profile's compose file (needs the owner's file), then run a full deploy of that app.
4. Tag a first release and switch the instance repos from `main` back to it (they follow `main` for now, so a push to the shared repo reaches every instance).
