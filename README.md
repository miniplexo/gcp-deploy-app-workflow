# Shared deploy repo

Generic scripts, profiles and workflows that deploy apps from one or more **instance repos** to a VM.
This repo knows nothing about any particular instance: instances supply values and secrets only.

```
scripts/render.py          renders one app into a text bundle; also --get, --tfvars and --gcp-setup (Python 3, standard library only)
scripts/preflight-run.py   runs the access checks of one account (used by preflight.yml)
scripts/apply-config.sh    validates a bundle and writes it into the app's folder on the VM (bash + base64 + mktemp)
profiles/<name>/           shared sources for a kind of app: files/, defaults.env, modes, value-rules
.github/workflows/         reusable workflows: deploy.yml (one app), validate.yml (all apps, no secrets),
                           infra.yml (create the VM), setup.yml (print the Google Cloud setup commands),
                           preflight.yml (check that the Google access works and say what is missing)
terraform/                 the VM layer used by infra.yml (root + modules/vm, GCS state backend)
examples/instance-repo/    the template of an instance repo (five caller workflows, gcp.env, common.env, an example app)
tests/run.sh               self-test with a fake instance (tests/fixture); run it before releasing a new version
docs/                      INSTANCE-REPO.md (what an instance repo contains), DESIGN.md (decisions and why), STATUS.md (done, unverified, open)
AGENTS.md                  instructions for coding agents and new maintainers (CLAUDE.md imports it)
```

New here? Read `docs/INSTANCE-REPO.md` to set up an instance repo. Working on this repo? Read `AGENTS.md`, `docs/DESIGN.md` and `docs/STATUS.md`.

## Workflows of an instance repo

The instance repo has five small workflow files. Each step is a workflow you can run alone; **Provision Everything** runs them in order.

| Workflow | What it does | Runs on |
|---|---|---|
| **Provision Everything** | the default: runs 2, 3 and 4 in order; if access is not ready it fails and runs 1 to print the commands | push to `main`, manual (inputs: `app`, `adopt`) |
| **1. Print Setup Instructions** | prints the Google commands and the complete `gcp.env`; needs no Google access; if `gcp.env` or `common.env` has a problem it fails and the run summary shows the cause (the other workflows do the same for problems in `gcp.env`, `common.env` and the apps) | manual |
| **2. Check Access** | read-only: asks Google which permissions each account has, lists what is missing with the fix commands | manual |
| **3. Provision VM** | Terraform: creates the VM if it is missing, applies changed VM settings (disk size, machine type, image), otherwise does nothing; the plan is printed first | manual |
| **4. Deploy Apps** | every app one after the other, or the one you name; no access check or VM step, so it is the quick redeploy | manual |

On a fresh project the first **Provision Everything** run is meant to fail at the access check: run the script it printed in
Cloud Shell, commit the `gcp.env` it prints, run again. The run is green only when the deploys succeeded.
To manage the VM yourself, delete the `vm` job from `provision-everything.yml`, pass `vm_stage: false` to `access` and, in the instance's `setup.yml`, `with_infra: false` to the shared setup workflow (the pipeline's `setup` job itself has no such input).
Every file names the shared repo's ref, currently `main` (a tag, e.g. `v1`, later), so changing it touches all five.

## What the deploy does

1. The `deploy` stage calls `deploy.yml` once per app, one after the other.
2. The runner checks out the instance repo and this repo (at that ref), reads `VM_NAME`, `GCP_ZONE`, the resolved
   `APPS_ROOT` and the Google names (`render.py --get` and `--derived`, validated; the provider and the deploy account are derived, not read) and renders the app into a bundle. Only this step sees the secrets.
3. It signs in to Google Cloud with Workload Identity Federation and opens one IAP SSH session. `apply-config.sh`
   and the bundle travel on **stdin**, never on a command line, and are removed from the VM and the runner afterwards.
4. On the VM (under a lock, one deployment per VM at a time) `apply-config.sh` writes `APPS_ROOT/<app>/`, then
   `docker compose -p <app> up -d --remove-orphans` runs and the job fails unless every container is `running`.

## Conventions (instead of tables)

| | Rule |
|---|---|
| Output path | A file's path under `profiles/<p>/files/` (or the app's own `files/`) is its path under `APPS_ROOT/<app>/`. |
| Fragments | A name starting with `_` is never written; it can be pulled in with `%include _name A=value`. |
| Overrides | A file at the same relative path in the app's own `files/` replaces the profile's file. |
| Values | `defaults.env` (profile) < `common.env` (instance) < `apps/<app>/app.env`. One `KEY=value` per line. The Google keys (`GCP_PROJECT`, `GCP_PROJECT_NUMBER`, `GCP_ZONE`, `VM_SERVICE_ACCOUNT`) exist only in `gcp.env` and are refused anywhere else. |
| Placeholders | `${NAME}`, `${secrets.NAME}` (GitHub secret, case-insensitive), `${sq.NAME}` (one single-quoted shell word), `$${` (literal `${`). |
| Required values | Every `${NAME}` must resolve, otherwise the render fails. `__FILL_ME__` fails if used. `KEY=` is blank on purpose. |
| Modes | `.env*` files 600, everything else 644, unless a profile's `modes` file says otherwise (600, 640 or 644 only). |
| Value rules | A profile's `value-rules` lists `<glob> <regex>`: every value substituted into a matching file must match. Use it where a value lands in a shell command, a parsed config or a sourced script. |
| Env files | In files named `.env*`, `$` in substituted values is doubled (Docker Compose escaping); values with newlines, edge spaces, a leading quote or ` #` are rejected. |
| Compose files | `compose.y*ml` and `docker-compose.y*ml` are copied **verbatim**: no placeholders, `%include` or `%%` are processed. Docker Compose interpolates `${VAR}` itself from the rendered `.env` beside it, so every value the compose file needs must be a key in `.env`. Use `${VAR:?message}` for required values so a missing one fails loudly. The renderer cannot check these files. |
| Comments | Full-line `#` comments are copied as they are; `%% text` lines are source-only comments. |

`render.py --instance DIR --all --dry-run` checks every app without secrets (missing secrets show as `<secret:NAME>`).

## What an instance repo provides

```
gcp.env                       GCP_PROJECT, GCP_PROJECT_NUMBER, GCP_ZONE (+ optional VM_SERVICE_ACCOUNT); only here
common.env                    VM_NAME, APPS_ROOT (optional) and values shared by its apps
apps/<app>/app.yaml           optional: "profile: <name>"
apps/<app>/app.env            values of that app
apps/<app>/files/...          optional: extra files, or replacements of profile files
.github/workflows/*.yml          the callers: provision-everything, setup, check-access, provision-vm, deploy-apps (see examples/instance-repo/)
```
The Google settings (`GCP_PROJECT`, `GCP_PROJECT_NUMBER`, `GCP_ZONE`, optionally `TF_STATE_BUCKET` and `VM_SERVICE_ACCOUNT`) are not secrets and live in `gcp.env`, the only file that may hold them. Everything else (the Workload Identity provider, the deploy, infra and VM accounts, the state bucket and prefix) is **derived** by the pipeline from those, `VM_NAME` and the repository name, so there is nothing to type and nothing to get wrong. See *Setting up a Google project* below.
Secrets: whatever the apps reference as `${secrets.NAME}`, stored as GitHub secrets of the instance repo.
**Two ways secrets reach the shared workflow, always merged:** the secrets passed with `secrets: inherit` (works inside one
organization or enterprise) and the optional `ADDITIONAL_SECRETS_JSON` input, a JSON object of `{"NAME": "value"}`.
A name present in both takes the JSON value. GitHub allows either `secrets: inherit` or an explicit `secrets:` block in
one caller job, not both, so the caller picks one: organizations use `secrets: inherit`; with both repositories under a
personal account `secrets: inherit` passes nothing, so send `ADDITIONAL_SECRETS_JSON: ${{ toJSON(secrets) }}` (repository-level
secrets only). The run summary lists the received secret names (never values), split into inherited and additional.

## What the VM must provide

- `APPS_ROOT` exists and is on the mounted data disk (for example `/mnt/disks/<vm>-data/apps`). In `common.env`, `APPS_ROOT` is a folder *relative to the data disk* (default `apps`); the tools resolve it under `DATA_MOUNT` (default `/mnt/disks/<VM_NAME>-data`; set it only for a VM you did not create with this repo). `apply-config.sh` never
  creates it, so a missing mount cannot silently fill the boot disk.
- Docker, and passwordless `sudo` for the deploy identity (OS Login). The deploy script uses `docker compose` when the
  plugin exists and otherwise runs the `docker:cli` image, which is how Container-Optimized OS does it.
- Services in the compose files have `restart: unless-stopped`; persistent state is bind-mounted from the `data/` and `logs/` folders (see *Data and log folders*), never from `APPS_ROOT`, which is replaced on every deploy.
- Something that starts the app folders after a boot or a VM replacement. The Terraform cloud-config installs
  `/etc/apps-up.sh`, which runs on every boot and starts every app folder that has a compose file (skipping `.disabled`).
  For a VM you manage yourself, do the equivalent.

## Data and log folders (AUTOVAR_ variables)

```
<data disk>/apps/<app>/     config written by the deploy; replaced on every deploy
<data disk>/data/<app>/     persistent state; created empty if missing, never written or cleaned by the deploy
<logs disk>/logs/<app>/     logs; same rules as data
```

Every rendered app gets these variables appended to its `.env` (a managed block; Compose reads it):

| Variable | Value |
|---|---|
| `AUTOVAR_APP_NAME` | the app's name |
| `AUTOVAR_DATA_ROOT` / `AUTOVAR_DATA_DIR` | `<data disk>/data` / `<data disk>/data/<app>` |
| `AUTOVAR_LOGS_ROOT` / `AUTOVAR_LOGS_DIR` | `<logs disk>/logs` / `<logs disk>/logs/<app>` |

```yaml
services:
  app:
    volumes:
      - ${AUTOVAR_DATA_DIR}/db:/data          # as many sub-folders as you need
      - ${AUTOVAR_LOGS_DIR}:/var/log/app
  forwarder:                                  # cross-app access is allowed on purpose
    volumes:
      - ${AUTOVAR_LOGS_ROOT}:/logs:ro         # e.g. one log forwarder for all apps
```

- Names starting with `AUTOVAR_` are reserved: setting one in `gcp.env`, `common.env`, `app.env`, profile defaults or an app's `.env` is refused.
- `DATA_ROOT` (default `data`), `LOGS_ROOT` (default `logs`) and `APPS_ROOT` are relative to their disks; `LOGS_MOUNT` defaults to `/mnt/disks/<VM_NAME>-logs`. `APPS_ROOT` and `DATA_ROOT` must not overlap.
- `apply-config.sh --ensure-dir` creates `data/<app>` and `logs/<app>` (mode 755) when missing. The disk must already be mounted and no symlinks are followed.
- Compose files are copied verbatim, so the tools do not restrict which folders a service mounts.
- Limitation: with userns-remap on COS, containers may not be able to write to a root-owned folder. Create sub-folders with the right owner yourself (a per-app `data.dirs` setting is not built yet).

## Guard rails in apply-config.sh

Everything is validated before anything is written; a bad bundle changes nothing.

- Paths: relative, `[A-Za-z0-9._-]` segments, no `.` or `..`, at most 8 levels and 200 characters, no duplicates,
  no path that is both a file and a folder; `.owner`, `.files`, `.disabled` and `.apply.*` are reserved.
- Modes 600/640/644 only; at most 200 files, 256 KiB per file, 2 MiB in total.
- No symbolic link may be `APPS_ROOT`, the app folder or any folder below it.
- `.owner` records the repository that deployed the folder; another repository is refused. A non-empty folder
  without `.owner` is refused unless `--adopt` is given (use the `adopt` input once when migrating a folder such as
  `/var/vault`).
- Files written by the previous run (listed in `.files`) that are no longer part of the bundle are removed, nothing else.
- Folders are created with mode 755: containers run as other users and must be able to traverse them.

## Security notes

- Render and deploy now run in one job from one commit, so the code and the config share a trust domain. Protect the
  instance repo's `main` (reviews, no force-push) and the `production` Environment (branch rule, reviewers). Prefer
  secrets in the Environment where your setup allows it (see the known limitation above: across personal-account
  repositories they have to be repository-level).
- The shared repo is the supply chain for every instance. The example instance follows `main` for now, so a push to `main`
  reaches every instance on its next run, with its cloud credentials. Before relying on it, pin a tag or commit in each instance, protect the tags,
  and bump pins through reviewed pull requests. Run `tests/run.sh` before tagging.
- The setup restricts the Workload Identity provider to the instance repository. Tighten it further to this workflow at
  an approved ref. For example (check the claim names in GitHub's OIDC documentation):
  `assertion.repository == 'my-org/inst-a' && assertion.job_workflow_ref.startsWith('my-org/deploy/.github/workflows/deploy.yml@refs/tags/v1')`.
  Use one service account per instance, allowed to SSH (IAP + OS Login) only to its own VM.
- All apps of one instance repo can reference all of its secrets. Keep sensitive apps in their own repo.
- Files for non-root containers (cloudflared, fail2ban) are 644, so their secrets are readable by every user on the VM.
  fail2ban logs the full command line when an action fails, including the SMTP password in `smtp-direct.conf`.

## Adding things

- **A new app that needs no shared files:** add `apps/<name>/` to an instance repo with its files and `app.env`.
  No change here.
- **A new kind of app:** add `profiles/<name>/` (files, optionally `defaults.env`, `modes`, `value-rules`) and tag a
  release. No script change.
- **New behaviour in the scripts:** change them, extend `tests/run.sh`, tag a release.

## Not tested yet

The Terraform and `infra.yml`, the commands printed by `setup`, `preflight.yml` and its permission lists, the exact IAM roles, `docker compose ... ps
--format` on your Compose version, and a running fail2ban or Compose reading the generated files. `tests/run.sh`
covers `render.py` (including `--tfvars` and `--gcp-setup` output) and `apply-config.sh`, not the workflows or Google.
Not built yet: tunnel/route support and a YAML parser in `render.py`.

## Provisioning the VM (Terraform)

The instance repo declares the VM; this repo provides the Terraform and the workflow.

* **Declare**: in `common.env` set `VM_NAME` and the `VM_*` keys (project and zone come from `gcp.env`;
  see the instance template). `render.py --tfvars` validates them (pinned image only, sizes, names,
  `APPS_ROOT` is relative to the data disk and `DATA_MOUNT` cannot be set, no secrets) and hands them to Terraform as JSON.
  The instance repo never supplies HCL.
* **State**: Google Cloud Storage only (add other providers here by adding a backend and an input). The instance
  state lives in `gs://<project>-tfstate` (or the bucket you put in `TF_STATE_BUCKET`, which the setup never creates) under the prefix `VM_NAME`, and the infra account is `<VM_NAME>-infra@<project>.iam.gserviceaccount.com`
  (all derived); it signs in through Workload Identity Federation, no key file exists.
  Terraform uses the infra identity for the state as well.
  Use a separate `infra` Environment with required reviewers; this identity is more powerful than the deploy one.
* **Run**: the `vm` stage applies on every run. The plan summary lists every delete/replace; a plan that would delete a disk
  fails. Disks also have `prevent_destroy`. A bigger `VM_DATA_DISK_GB` grows the disk and the boot script grows the filesystem;
  a smaller one is refused by Terraform. A new `VM_MACHINE_TYPE` restarts the VM.
* **Image**: `VM_IMAGE` is a pinned image or a family (`projects/cos-cloud/global/images/family/cos-stable`). The VM is replaced
  only when this value changes; a newer image appearing inside a family does not replace it.
* **Broken VM**: delete it (`gcloud compute instances delete`); the next run creates it again. The disks stay.
* **Replacement**: an image or cloud-config change replaces the VM but not `<VM_NAME>-data` / `-logs`. On boot,
  `/etc/apps-up.sh` starts every `APPS_ROOT/*/` folder with a compose file (`compose.yaml`, `compose.yml`, `docker-compose.yaml` or `.yml`) again (every boot, idempotent), so apps return
  without a deploy. Redeploy afterwards only if you want to re-render config.
* **Health without SSH**: the VM sets the guest attribute `apps/ready`; a Terraform `check` block reads it.
* **Ownership**: one instance repo defines the VM (the one that runs `infra`); others sharing it only reference
  `VM_NAME`/`GCP_ZONE`.

**Not validated**: Terraform is not available where this was written, so the HCL, the `check` block, the cloud-config
template and the workflow have never run. Run `terraform validate` and a `plan` against a scratch project first.
The `render.py --tfvars` part is covered by `tests/run.sh`.

## Setting up a Google project (first time)

A workflow cannot create its own Google access, so there is one manual step. The `setup` workflow makes it copy-paste,
and the `preflight` workflow checks the result.

1. Create a Google Cloud project and link billing (not automated).
2. In the instance repo create `gcp.env` with `GCP_PROJECT` and `GCP_ZONE`, and set `VM_NAME` in `common.env` (at most 23 characters:
   the account names `<VM_NAME>-deploy` and `-infra` are derived from it). The setup adds `GCP_PROJECT_NUMBER`; nothing else is needed.
3. Run the workflow. The **access** stage fails (nothing is set up yet) and the **setup** job prints one script with your real values in the run summary. It needs no Google access.
4. In Google Cloud Shell (with that project selected) save the whole script as a file and run it: `cloudshell edit setup-gcp.sh`,
   paste, save, then `bash setup-gcp.sh`. It enables the APIs, creates the service accounts, the Workload Identity pool and
   provider (restricted to this repository), the state bucket and the role bindings, and can be run again safely. It prints a heading per step and stops at the first failing command. It then shows the step, the exact command, Google's own error text and a plain explanation of what that kind of error usually means (billing, permission, API not yet on, organization policy, expired sign-in, name taken, quota), and it writes `gcp.env` only when everything succeeded. It also
   has an optional service account for the VM behind one flag: run it with `CREATE_VM_SA=true` (and `VM_SA_ROLES="roles/..."` for the roles it needs, none by default). It ends by writing and printing the
   complete `gcp.env`: replace the file in the repository with it and commit.
5. Run the workflow again. The **access** stage signs in as each account and asks Google which permissions it has
   (`testIamPermissions`, nothing is created or changed), then lists what is missing with the exact commands to fix it.
   If an account cannot even sign in, the checks for it stop there and the summary says why. Run it again after any fix.
   The check that the deploy account can log in to the VM is skipped here, because the **vm** stage creates the VM next.
6. The **vm** and **deploy** stages follow in the same run.

Preflight checks: the deploy account (IAP tunnel, reading the project, logging in to the VM, using the VM's service account
if you set one) and, when a VM stage follows (`vm_stage`), the infra account (creating the VM, disks and firewall rule, the
state bucket, using the VM's service account). The permission lists come from memory of what Terraform and `gcloud compute ssh`
use and have not been run against a real project: if a real run needs another permission, add it to `render.py`
(`preflight_checks`).

The infra workflow creates only the VM side: the VM, its two disks, the IAP firewall rule and the login role on the VM. It
never creates service accounts or changes project IAM. The VM runs without a service account unless you set
`VM_SERVICE_ACCOUNT` (a `gcp.env` setting) to one you created yourself (run the setup script with `CREATE_VM_SA=true` to create it). The infra account
therefore needs only `compute.instanceAdmin.v1` and `compute.securityAdmin` on the project plus access to the state bucket
(not verified against a real plan yet: if Terraform names a missing permission, grant it). Protect the infra Environment with reviewers anyway.
Both accounts are bound to the whole repository (any workflow, branch or Environment of it); restricting by Environment is a possible hardening.
The generated commands have not been run against a real project yet: read them before running.
