#!/usr/bin/env python3
"""Run the access checks of one identity (see render.py --preflight-checks) and print a Markdown report.

Usage: preflight-run.py --checks FILE --identity deploy|infra [--token-env NAME]

Each check asks Google which of a list of permissions the signed-in account has (testIamPermissions), so nothing is
created or changed. The access token is read from an environment variable and never printed. Exit status is 1 if any
check fails. For tests, PREFLIGHT_API_BASE replaces the Google API host.
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.request

HOSTS = {
    "crm": "https://cloudresourcemanager.googleapis.com",
    "compute": "https://compute.googleapis.com",
    "storage": "https://storage.googleapis.com",
    "iam": "https://iam.googleapis.com",
}
API_NAMES = {"crm": "cloudresourcemanager.googleapis.com", "compute": "compute.googleapis.com",
             "storage": "storage.googleapis.com", "iam": "iam.googleapis.com"}


def call(check, token):
    base = os.environ.get("PREFLIGHT_API_BASE") or HOSTS[check["api"]]
    data = json.dumps(check["body"]).encode() if check["method"] == "POST" else None
    req = urllib.request.Request(base + check["path"], data=data, method=check["method"])
    req.add_header("Authorization", "Bearer " + token)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as exc:
        try:
            body = json.loads(exc.read() or b"{}")
        except ValueError:
            body = {}
        return exc.code, body
    except (urllib.error.URLError, OSError) as exc:
        return 0, {"error": {"message": f"cannot reach the API ({exc.__class__.__name__})"}}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--checks", required=True)
    ap.add_argument("--identity", required=True, choices=["deploy", "infra"])
    ap.add_argument("--token-env", default="GCP_TOKEN")
    ap.add_argument("--before-vm", action="store_true",
                    help="a VM stage follows: skip the checks that need the VM to exist already")
    args = ap.parse_args()
    token = os.environ.get(args.token_env, "")
    if not token:
        print(f"error: ${args.token_env} is empty (sign-in failed?)", file=sys.stderr)
        return 2
    with open(args.checks, encoding="utf-8") as fh:
        checks = [c for c in json.load(fh)["checks"] if c["identity"] == args.identity]
    if args.before_vm:
        skipped = [c for c in checks if c.get("after_vm")]
        checks = [c for c in checks if not c.get("after_vm")]
        for c in skipped:
            print(f"- ⏭️ {c['title']}: checked by the deploy itself, after the VM stage has created the VM")
    failed = 0
    fixes = []
    print(f"### Access of the {args.identity} account")
    for c in checks:
        status, body = call(c, token)
        err = (body.get("error") or {}) if isinstance(body, dict) else {}
        message = str(err.get("message", ""))[:300]
        if status == 200:
            granted = set(body.get("permissions", []))
            missing = [p for p in c["permissions"] if p not in granted]
            if not missing:
                print(f"- ✅ {c['title']}")
                continue
            failed += 1
            print(f"- ❌ {c['title']}: missing {', '.join('`' + p + '`' for p in missing)}")
            for p in missing:
                if c["permissions"][p] not in fixes:
                    fixes.append(c["permissions"][p])
        elif status == 404 and c.get("on_404"):
            failed += 1
            print(f"- ❌ {c['title']}: {c['on_404']}")
        else:
            failed += 1
            hint = ""
            if status == 403 and ("not been used" in message or "disabled" in message):
                hint = f" The API is probably not enabled: `gcloud services enable {API_NAMES[c['api']]}`"
            print(f"- ❌ {c['title']}: HTTP {status} {message}{hint}")
    if fixes:
        print("\nCommands that grant what is missing (run them as a project owner, then re-run the preflight):\n")
        print("```bash")
        print("\n".join(fixes))
        print("```")
    print("")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
