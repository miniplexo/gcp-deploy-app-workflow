# Instance repo reference

An instance repo is a private GitHub repository that says **what to deploy and with which values**. It holds no scripts.
The shared repo (this one) provides the workflows, profiles and Terraform. A ready-to-copy template is in
`examples/instance-repo/`. This document is the specification of what an instance repo contains; it describes the
version of the shared repo you pin, so link to it at the ref your workflows use (`main` for now).

## Layout

```
gcp.env                          Google settings (project, project number, zone, optional VM service account)
common.env                       VM definition and values shared by all apps
apps/<app>/app.yaml              optional: profile: <profile name>
apps/<app>/app.env               values of that app only
apps/<app>/files/...             optional: the app's own files, or replacements of profile files
.github/workflows/provision-everything.yml   the default pipeline
.github/workflows/setup.yml                  1. Print Setup Instructions
.github/workflows/check-access.yml           2. Check Access
.github/workflows/provision-vm.yml           3. Provision VM
.github/workflows/deploy-apps.yml            4. Deploy Apps
```

The app name is the folder name under `apps/`: lowercase letters, digits and hyphens, starting with a letter, up to 41
characters. Renaming the folder makes a new app (new `data/` and `logs/` folders; the old ones stay).

## The files

### `gcp.env` (Google settings, the only file that may hold them)
One `KEY=value` per line. Set `GCP_PROJECT` and `GCP_ZONE` to start; the setup script prints the complete file (it adds the project number).
Nothing else is typed: the Workload Identity provider, the deploy, infra and VM accounts, and the state bucket and prefix are **derived** on every
run from these, `VM_NAME` and the repository name, in one function (`derive_names` in `render.py`), so the setup script, the workflows, the access
checks and Terraform always agree. The derived names are `<VM_NAME>-deploy|infra|vm@<project>.iam.gserviceaccount.com`, pool `github`,
provider = the repository name (`owner/repo` becomes `owner-repo`), bucket `<project>-tfstate` (unless you set `TF_STATE_BUCKET`), state prefix `VM_NAME`.

| Key | Meaning |
|---|---|
| `GCP_PROJECT`, `GCP_ZONE` | where the VM lives |
| `GCP_PROJECT_NUMBER` | the numeric project number, printed by the setup script. It cannot be derived: Workload Identity rejects project ids, and the sign-in needs it before any login. Look it up with `gcloud projects describe <project> --format='value(projectNumber)'` |
| `TF_STATE_BUCKET` | optional, left out by default (the setup prints it commented). Left out: the state bucket is `<project>-tfstate`, created by the setup script. A bucket name here is the override: it is used as written, may be in another project, and is never created or changed by the setup (it only grants the infra account access), so create it yourself first. The state prefix stays `VM_NAME` |
| `VM_SERVICE_ACCOUNT` | optional service account the VM runs as; leave unset for a VM with no Google credentials. Run the setup script with `CREATE_VM_SA=true` to create it and have the printed `gcp.env` carry this line (`VM_SA_ROLES` lists the roles it gets, none by default) |

These keys are refused in `common.env`, `app.env` and any other file. Any other key in `gcp.env` (including the old `GCP_WIF_PROVIDER`, `GCP_SERVICE_ACCOUNT`, `GCP_INFRA_*` and `TF_STATE_PREFIX`) is refused: delete the line. `VM_NAME` may have at most 23 characters, because the account names are derived from it.

### `common.env` (values shared by all apps)
| Key | Meaning |
|---|---|
| `VM_NAME` | 3-24 characters; account and disk names are derived from it |
| `APPS_ROOT`, `DATA_ROOT`, `LOGS_ROOT` | folders relative to the data / logs disks; defaults `apps`, `data`, `logs` |
| `DATA_MOUNT`, `LOGS_MOUNT` | absolute mount points; only for a VM you did not create with these tools (defaults `/mnt/disks/<VM_NAME>-data` and `-logs`) |
| `VM_IMAGE` | pinned image or family; the VM is replaced only when this value changes |
| `VM_MACHINE_TYPE`, `VM_BOOT_DISK_GB`, `VM_DATA_DISK_GB`, `VM_LOGS_DISK_GB`, `VM_NETWORK`, `VM_SUBNETWORK` | VM size and network |
| `VM_TIMEZONE`, `VM_INTERACTIVE_USER`, `VM_ADMIN_MEMBERS`, `VM_DELETION_PROTECTION` | host settings and who may log in |
| `dockremapUIDRangeStart`, `dockremapGIDRangeStart` | user-namespace ids; must match the VM |
| anything else | values the apps' files use as `${NAME}` |

### Value syntax (all `.env` files)
```
KEY=value                 plain value
KEY=                      intentionally blank
KEY=__FILL_ME__           not filled in yet: the build FAILS if anything uses it
KEY=${secrets.NAME}       from the GitHub secret NAME (case-insensitive)
KEY=https://${A}/${B}     may reference other keys (any order, no cycles)
```
One `KEY=VALUE` per line, no quotes, no trailing comments. Precedence, lowest to highest:
profile `defaults.env` < `gcp.env` < `common.env` < `apps/<app>/app.env`.

### `apps/<app>/`
- `app.yaml`: `profile: <name>` selects `profiles/<name>/` of the shared repo. Without it the app has only its own files.
- `files/`: files at the same relative path as a profile file replace it. A compose file, if the app has no profile, goes here
  (`compose.yaml`). Compose files are copied verbatim; every value they need must be a key in the app's `.env`.
- Output path: a file's path under `files/` is its path under `APPS_ROOT/<app>/` on the VM.

## Provided variables

Every app's `.env` gets `AUTOVAR_APP_NAME`, `AUTOVAR_DATA_ROOT`, `AUTOVAR_DATA_DIR`, `AUTOVAR_LOGS_ROOT`, `AUTOVAR_LOGS_DIR`.
Use them in the compose file for volumes, for example `${AUTOVAR_DATA_DIR}/db:/data`. `data/<app>/` and `logs/<app>/` are
created empty if missing and never written or cleaned by the deploy. Setting any `AUTOVAR_` name yourself is refused.

## Secrets

Secrets are the GitHub secrets of the instance repository (or its Environment), referenced as `${secrets.NAME}`.
They reach the shared workflows in one of two ways, merged by the shared workflow:
- organization or enterprise: `secrets: inherit` in the caller job;
- personal account: `secrets: inherit` passes nothing to another repository, so the callers send
  `ADDITIONAL_SECRETS_JSON: ${{ toJSON(secrets) }}` (repository-level secrets only).

GitHub allows either `secrets: inherit` or an explicit `secrets:` block in one caller job, not both. The deploy summary
lists the received secret names (never values). All apps of one instance repo can reference all of its secrets; keep
sensitive apps in their own repository.

## Workflows

| Workflow | What it does | Trigger |
|---|---|---|
| **Provision Everything** | runs 2, then 3, then 4; if the access check fails it runs 1 and stops | push to `main`, manual (`app`, `adopt`) |
| **1. Print Setup Instructions** | prints the Google setup script and the complete `gcp.env`; needs no Google access | manual |
| **2. Check Access** | read-only check of each Google account's permissions, with fix commands | manual (`vm_stage`) |
| **3. Provision VM** | Terraform creates or updates the VM; the plan is printed first | manual |
| **4. Deploy Apps** | deploys all apps or the one named (`app`), `adopt` takes over an existing folder with no `.owner` file | manual |

Each caller file names the shared repo ref twice: in `uses: <owner>/<shared>/.github/workflows/<name>.yml@<ref>` and
`shared_ref: <ref>`. For now the ref is `main`: every change pushed to the shared repo reaches your next run. Use the same ref in
all five files. When you want stability, switch to a release tag or commit and bump it through a reviewed pull request. To manage the VM yourself,
delete the `vm` job from `provision-everything.yml`, pass `vm_stage: false` to `access`, and in your `setup.yml` add `with_infra: false` to the call of the shared setup workflow (the pipeline's `setup` job has no such input).

## First run, step by step

1. Create the instance repo from `examples/instance-repo/`; replace `my-org/deploy` in all five workflow files (and the ref, once you move from `main` to a tag).
2. Put `GCP_PROJECT` and `GCP_ZONE` in `gcp.env` (the setup adds `GCP_PROJECT_NUMBER`); fill `VM_NAME` and the `VM_*` values in `common.env`; add the apps and their secrets.
3. Run **Provision Everything**. On a fresh project it fails at the access check; the run summary shows one script.
4. In Google Cloud Shell save the script as `setup-gcp.sh` and run `bash setup-gcp.sh` (safe to run again). It writes and prints the complete
   `gcp.env`; replace the file in the repository and commit. If the project does not exist, the script has commented commands to create it.
5. Run **Provision Everything** again: access check, VM, then the apps. The run is green only when the deployments succeeded.

For checks of a single step, run **2. Check Access** (add `vm_stage` before the VM exists) or **1. Print Setup Instructions** at any time.

## Minimal example

`apps/whoami/files/compose.yaml`
```yaml
services:
  whoami:
    image: traefik/whoami:v1.10
    restart: unless-stopped
    volumes:
      - ${AUTOVAR_LOGS_DIR}:/logs
```
An app with no profile and no `app.yaml` needs only this file; the deploy writes the `.env` with the `AUTOVAR_` values.

An app with a profile: `apps/vaultwarden/app.yaml` containing `profile: vaultwarden-cloudflare-stack`, and `apps/vaultwarden/app.env`
with `DOMAIN=...` and any other values the profile's files use; secrets come from `${secrets.NAME}` in `common.env` or `app.env`.
