# Instance repo

Values and secrets for the apps of one deployment. The scripts, profiles and workflows live in the shared deploy repo;
this repo only says what to deploy and with which values.

**Reference documentation** (layout, every file and setting, value precedence, secrets, first run):
https://github.com/<owner>/<shared-repo>/blob/v1/docs/INSTANCE-REPO.md
Keep the tag in this link equal to the tag pinned in `.github/workflows/*.yml`, so the documentation matches the version you run.

## What this repo deploys

<!-- Fill in: the VM, the apps, the Google project, who runs it. -->

## Notes for the people running it

<!-- Runbook steps, who owns which secret, quirks of this setup. -->

## First run

1. Fill every `__FILL_ME__` in `gcp.env` (project, zone) and `common.env`, and replace `my-org/deploy` and `v1` in all five workflow files.
2. Run **Provision Everything**. On a fresh project it fails at the access check and prints the Google setup script in the run summary.
3. Run that script in Cloud Shell, replace `gcp.env` with the one it prints, commit, and run **Provision Everything** again.
