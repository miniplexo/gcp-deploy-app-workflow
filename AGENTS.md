# AGENTS.md

Instructions for any coding agent (or new maintainer) working in this repository. Read this first, then
`docs/DESIGN.md` (why things are the way they are), `docs/STATUS.md` (what is done, unverified and open) and
`docs/INSTANCE-REPO.md` (what an instance repo looks like). `README.md` is the user-facing overview.

## What this is

A reusable, open-source way to deploy simple Docker Compose apps to one Google Cloud VM (Container-Optimized OS) from a
GitHub repository. This **shared repo** holds scripts, profiles, reusable workflows and Terraform. One or more
**instance repos** (private) hold only values and secrets and call this repo's workflows at a ref: `main` for now (owner's decision, Dec 2026), a release tag such as `v1` later.
The goal is that many people can deploy apps like these easily, including first-time users.

## Layout

```
scripts/render.py          renders an app into a bundle; also --get, --tfvars, --gcp-setup, --preflight-checks (Python 3, stdlib only)
scripts/preflight-run.py   runs one identity's access checks against Google (testIamPermissions)
scripts/step-errors.sh     workflow helper: puts a failed step's cause into the run summary
scripts/apply-config.sh    validates a bundle and writes it into the app's folder on the VM
profiles/<name>/           shared sources for a kind of app: files/, defaults.env, modes, value-rules
terraform/                 the VM layer (root + modules/vm), GCS state backend
.github/workflows/         reusable workflows: deploy, infra, preflight, setup, validate
examples/instance-repo/    the template of an instance repo (five caller workflows, gcp.env, common.env, an example app)
tests/run.sh               the self-test; tests/mock_google.py is a local fake Google API; tests/fixture/ a fake instance
docs/                      DESIGN.md, STATUS.md, INSTANCE-REPO.md
```

## Commands

- `bash tests/run.sh` must print `failed: 0` before any change is considered done. Add or extend tests with every change
  (failure cases too: a guard that is never tested is not a guard).
- `python3 -I scripts/render.py --instance tests/fixture/instance --all --dry-run` renders every fixture app without secrets.
- Workflow files must parse: `python3 -c "import yaml,glob;[yaml.safe_load(open(f)) for f in glob.glob('.github/workflows/*.yml')+glob.glob('examples/instance-repo/.github/workflows/*.yml')]"`.
- YAML style: workflow files are formatted with Prettier (the owner's editor uses the defaults; `.prettierrc` is in the repo). Write block-style
  mappings, not one-line `{ a: b }` ones. Check with `npx prettier@3.10.3 --check '.github/workflows/*.yml' 'examples/instance-repo/.github/workflows/*.yml'`
  (`tests/run.sh` does this when `npx` works), fix with `--write`. Prettier does not touch the shell inside `run: |` blocks.
- Terraform is normally not installed where agents run and registries may be blocked, so the HCL cannot be validated
  locally. Say so; do not claim it works.

## Invariants (do not break without the owner's explicit decision)

- **Least privilege.** Terraform creates only the VM side (VM, two disks, IAP firewall rule, login role on the VM). It never
  creates service accounts or changes project IAM. The VM has no service account unless the user names one
  (`VM_SERVICE_ACCOUNT`). Deploy and infra use separate Google identities.
- **Secrets are never printed.** Show secret names only. Tokens are masked and never echoed. `render.py` runs with `--mask`.
- **Google settings live only in `gcp.env`** and are refused anywhere else, and only what cannot be worked out is in it:
  `GCP_PROJECT`, `GCP_PROJECT_NUMBER`, `GCP_ZONE`, optional `VM_SERVICE_ACCOUNT`, optional `TF_STATE_BUCKET` (absent = derived
  `<project>-tfstate`; a value is the override, never created by the setup). **Derive, never read, anything else derivable**
  (provider, deploy/infra/VM accounts, state prefix): only `derive_names()` in `render.py` computes them, and the
  setup script, workflows, access checks and Terraform all use it. Do not add other overrides or new "typed" names; the owner decided
  this in Dec 2026 (a typed value can be wrong, a computed one cannot) and made `TF_STATE_BUCKET` the one exception. Workload Identity needs the project NUMBER (it rejects ids).
- **Compose files are copied verbatim** (no placeholders processed). Docker Compose reads `${VAR}` from the rendered `.env`.
- **Names starting with `AUTOVAR_` are reserved** for values the tool writes into each app's `.env`; refuse them anywhere else.
- **`apps/<app>/` is replaced on every deploy; `data/<app>/` and `logs/<app>/` are never written or cleaned by the deploy.**
  Cross-app folder references are allowed on purpose.
- **Failure causes go into the run summary, not only the log.** Every workflow step that calls `render.py` collects its stderr in
  a file and reports through `scripts/step-errors.sh` from an EXIT trap (copy the pattern from `validate.yml`); a test fails if a step lacks it.
- **Errors name the thing, the cause and the next action.** The generated setup script runs every change through `run`, which on
  failure prints the step, the exact command, Google's own error text and a plain explanation (`hint`). New commands in it must
  use `run`, and each new explanation needs a test (`hintcase` in `tests/run.sh`).
- **Pin third-party code** by tag or commit; no `curl | bash`. The shared repo is a supply chain: instances follow `main` only temporarily
  (the owner chose this for now); switching them back to a tag is on the to-do list in `docs/STATUS.md`.
- **`render.py` is Python standard library only** unless the owner decides otherwise (PyYAML is an open question).

## How the owner likes to work

- They think by discussing. "Shall we...?" and "why do we need...?" want a recommendation with its cost, not a build.
  When they say discuss only, do not touch files. Build only after a clear decision, then apply it everywhere.
- Give one recommendation and at most one question. Lead with the answer. Explain the mechanism in plain words with real
  values; they ask "why" until they understand.
- Do not add unrequested features, warnings or checks silently: say what it is and why in a line and let them accept it.
  If something extra is already in, state it plainly in the summary.
- Separate what you verified from what you did not. Correct your own mistakes openly and early.
- Deliver complete, updated files or archives, not snippets. Keep names and settled decisions consistent (workflow names,
  the profile name `vaultwarden-cloudflare-stack`, the secret name `CLOUDFLARE_IP_LIST_MODIFY_TOKEN`, ...).
- Design for a first-time user: copy-paste commands with real values, one script instead of many steps, a clear order,
  errors that say exactly what to do next.

## Gotchas learned the hard way

- In `run:` steps `echo "x=$(cmd)"` hides a failing `cmd` under `set -e`; assign to a variable first.
- `secrets: inherit` between two repositories only works inside one organization or enterprise. Under a personal account
  the caller sends `ADDITIONAL_SECRETS_JSON: ${{ toJSON(secrets) }}` (repository-level secrets only); the shared workflow merges both.
- Reusable-workflow runs appear in the **caller** repo's Actions tab, not in the shared repo's.
- A job that `needs` a skipped job is skipped unless it uses `if: ${{ !cancelled() && ... }}` with explicit result checks.
- Google returns "permission denied" (403) for a resource that does not exist and for one you may not see. Do not treat 403 as "missing".
- `gcloud compute images describe-from-family cos-...` needs `--project cos-cloud`.
- In `tests/run.sh`, `check "name" cmd >file` redirects `check`'s own output too, so a failure vanishes from the log.
- In shell, `jq -r` prints `null` for a missing field and exits 0: use `jq -er` (or check for empty) so a missing field fails the step.
- `gcloud ... describe >/dev/null 2>&1 || gcloud ... create` hides why a step failed unless the create goes through `run`.
- Workload Identity provider paths need the project NUMBER; Google rejects project ids there (so `GCP_PROJECT_NUMBER` is typed once).
- An `uses: ...@<ref>` in a caller workflow and its `shared_ref:` must be the same ref (a test checks this).
- GitHub allows either `secrets: inherit` or an explicit `secrets:` block in one caller job, not both.

## Code style

Comments explain intent and important assumptions, not what the command does.

## Documentation duties

When behaviour or an interface changes, update `README.md`, `docs/INSTANCE-REPO.md` and the example instance in the same
change, add the decision to `docs/DESIGN.md` if it is one, and move items in `docs/STATUS.md`. Keep instance-specific
facts (project ids, VM names, buckets, domains) out of this repo: it is meant to be public.
