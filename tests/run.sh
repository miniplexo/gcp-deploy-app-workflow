#!/usr/bin/env bash
# Self-test of render.py and apply-config.sh against tests/fixture (fake values only).
# Usage: tests/run.sh          (needs bash, python3, git; run from anywhere)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SHARED="$(dirname "$HERE")"
FIX="$HERE/fixture/instance"
RENDER=(python3 -I "$SHARED/scripts/render.py")
APPLY="$SHARED/scripts/apply-config.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export PYTHONDONTWRITEBYTECODE=1 HOME="$T/home"; mkdir -p "$HOME"
# keep git entirely inside the test home, even if the caller set GIT_CONFIG_GLOBAL or similar
export GIT_CONFIG_GLOBAL="$HOME/.gitconfig" GIT_CONFIG_SYSTEM=/dev/null; unset GIT_CONFIG_COUNT
export ALL_SECRETS; ALL_SECRETS="$(cat "$HERE/secrets.json")"
pass=0 failn=0
ok()   { pass=$((pass + 1)); }
bad()  { failn=$((failn + 1)); printf 'FAIL: %s\n' "$*"; }
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then ok; else bad "$name"; fi; }
refuse() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then bad "$name (should have been refused)"; else ok; fi; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
tree() { (cd "$1" 2>/dev/null && find . -mindepth 1 | sort | tr '\n' ' '); }

# ---------------- render.py ----------------
check "list apps"        test "$("${RENDER[@]}" --instance "$FIX" --list-apps | tr '\n' ' ')" = "vaultwarden whoami "
check "get VM_NAME"      test "$("${RENDER[@]}" --instance "$FIX" --app vaultwarden --get VM_NAME)" = "vault-1"
check "get GCP_ZONE"     test "$("${RENDER[@]}" --instance "$FIX" --app vaultwarden --get GCP_ZONE)" = "europe-west1-b"
check "get APPS_ROOT"    test "$("${RENDER[@]}" --instance "$FIX" --app vaultwarden --get APPS_ROOT)" = "/mnt/disks/vault-1-data/apps"
refuse "get other names" "${RENDER[@]}" --instance "$FIX" --app vaultwarden --get SMTP_PASSWORD
check "dry-run all apps" env -u ALL_SECRETS "${RENDER[@]}" --instance "$FIX" --all --dry-run

C="$T/inst"; cp -r "$FIX" "$C"
sed -i 's/^VM_NAME=.*/VM_NAME=__FILL_ME__/' "$C/common.env"
refuse "FILL_ME is refused" "${RENDER[@]}" --instance "$C" --app vaultwarden --get VM_NAME
cp -r "$FIX/common.env" "$C/common.env"
sed -i 's/^VM_NAME=.*/VM_NAME=Bad_Name/' "$C/common.env"
refuse "invalid VM_NAME" "${RENDER[@]}" --instance "$C" --app vaultwarden --get VM_NAME
cp "$FIX/common.env" "$C/common.env"
for bad in "/mnt/../etc" "/var/apps" "../apps" "a/../b" "./apps" "a//b" "a b" ""; do
  sed -i "s#^APPS_ROOT=.*#APPS_ROOT=$bad#" "$C/common.env"
  refuse "APPS_ROOT rejects '$bad'" "${RENDER[@]}" --instance "$C" --app vaultwarden --get APPS_ROOT
  cp "$FIX/common.env" "$C/common.env"
done
sed -i '/^APPS_ROOT=/d' "$C/common.env"
check "APPS_ROOT defaults to apps" test "$("${RENDER[@]}" --instance "$C" --app vaultwarden --get APPS_ROOT)" = "/mnt/disks/vault-1-data/apps"
sed -i 's#^VM_NAME=.*#&\nAPPS_ROOT=stacks/main\nDATA_MOUNT=/mnt/disks/vault-data#' "$C/common.env"
check "APPS_ROOT relative + DATA_MOUNT" test "$("${RENDER[@]}" --instance "$C" --app vaultwarden --get APPS_ROOT)" = "/mnt/disks/vault-data/stacks/main"
cp "$FIX/common.env" "$C/common.env"

SEC='{"SMTP_PASSWORD":"p@ss/w$rd\"q","ACTUAL_OPENID_CLIENT_SECRET":"a","CLOUDFLARED_TUNNEL_CRED":"c","CLOUDFLARE_IP_LIST_MODIFY_TOKEN":"t"}'
refuse "value-rules reject an unsafe SMTP password" env ALL_SECRETS="$SEC" "${RENDER[@]}" --instance "$FIX" --app vaultwarden --out "$T/x"
refuse "missing secret"  env ALL_SECRETS='{}' "${RENDER[@]}" --instance "$FIX" --app vaultwarden --out "$T/x"
refuse "unknown profile" bash -c "printf 'profile: nope\n' > '$C/apps/vaultwarden/app.yaml' && ${RENDER[*]} --instance '$C' --app vaultwarden --out '$T/x'"
printf 'profile: vaultwarden-cloudflare-stack\n' > "$C/apps/vaultwarden/app.yaml"
printf 'x=${UNDEFINED_NAME}\n' > "$C/apps/whoami/files/bad.env"
refuse "undefined name"  "${RENDER[@]}" --instance "$C" --app whoami --out "$T/x"
rm "$C/apps/whoami/files/bad.env"
printf 'x=1\n' > "$C/apps/whoami/files/has space.txt"
refuse "output path with a space" "${RENDER[@]}" --instance "$C" --app whoami --out "$T/x"
rm "$C/apps/whoami/files/has space.txt"
printf 'x\n' > "$C/apps/whoami/files/.owner"
refuse "reserved output name" "${RENDER[@]}" --instance "$C" --app whoami --out "$T/x"
rm "$C/apps/whoami/files/.owner"

# override: an app file with the same relative path replaces the profile's file
cp -r "$FIX" "$T/ov"; mkdir -p "$T/ov/apps/vaultwarden/files/cloudflared"
printf 'tunnel: custom\n' > "$T/ov/apps/vaultwarden/files/cloudflared/config.yml"
"${RENDER[@]}" --instance "$T/ov" --app vaultwarden --out "$T/ov.bundle" >/dev/null 2>&1
line="$(grep ' cloudflared/config.yml ' "$T/ov.bundle" | cut -d' ' -f3 | base64 -d)"
check "app file overrides profile file" test "$line" = "tunnel: custom"

# ---------------- render + apply ----------------
"${RENDER[@]}" --instance "$FIX" --app vaultwarden --out "$T/vw.bundle" >/dev/null || bad "render vaultwarden"
"${RENDER[@]}" --instance "$FIX" --app whoami --out "$T/who.bundle" >/dev/null || bad "render whoami"
ROOT="$T/apps"; mkdir -p "$ROOT"
apply() { bash "$APPLY" "$1" --apps-root "$ROOT" --app "$2" --owner "${3:-org/a}" "${@:4}"; }
check "apply vaultwarden" apply "$T/vw.bundle" vaultwarden
check "apply generic app" apply "$T/who.bundle" whoami
d="$ROOT/vaultwarden"
check "mode .env is 600"        test "$(stat -c %a "$d/.env")" = 600
check "mode cloudflared is 644" test "$(stat -c %a "$d/cloudflared/vault-tunnel-cred.json")" = 644
check "folders are 755"         test "$(stat -c %a "$d/fail2ban/jail.d")" = 755
check "owner file"              test "$(cat "$d/.owner")" = "owner=org/a"
check "tunnel name default"     grep -qx 'tunnel: vault' "$d/cloudflared/config.yml"
check "secret reached env file" grep -q '^ACTUAL_OPENID_CLIENT_SECRET=actual-secret$' "$d/.env"
check "sq quoting"              grep -qxF "git config --global user.name 'Ann \"O'\\''Neil\" \$HOME'" "$d/gitconfig.sh"
check "gitconfig.sh runs"       bash -c "bash '$d/gitconfig.sh' && test \"\$(git config --global user.name)\" = 'Ann \"O'\\''Neil\" \$HOME'"
check "generic app: shared secret and value" grep -qx 'SMTP_PASSWORD=AbCd.1234-efgh_ij~k+' "$ROOT/whoami/.env"
check "dry-run writes nothing"  bash -c "before=\$(find '$ROOT' | wc -l); bash '$APPLY' '$T/vw.bundle' --apps-root '$ROOT' --app vaultwarden --owner org/a --dry-run >/dev/null && test \$before = \$(find '$ROOT' | wc -l)"

# ownership
refuse "another owner is refused" apply "$T/vw.bundle" vaultwarden org/b
mkdir -p "$ROOT/legacy"; echo hi > "$ROOT/legacy/old.txt"
sed 's/^app vaultwarden$/app legacy/' "$T/vw.bundle" > "$T/legacy.bundle"
refuse "non-empty folder without .owner" apply "$T/legacy.bundle" legacy
check "--adopt takes it over" apply "$T/legacy.bundle" legacy org/a --adopt
check "unrelated old file kept" test -f "$ROOT/legacy/old.txt"
refuse "wrong app in bundle" apply "$T/vw.bundle" whoami
refuse "missing apps root"   bash "$APPLY" "$T/vw.bundle" --apps-root "$T/nodisk" --app vaultwarden --owner org/a
ln -s "$ROOT/vaultwarden" "$ROOT/linked"
sed 's/^app vaultwarden$/app linked/' "$T/vw.bundle" > "$T/linked.bundle"
refuse "symlinked app folder" apply "$T/linked.bundle" linked
mkdir -p "$ROOT/sub/real"; echo x > "$ROOT/sub/real/f"; ln -s /tmp "$ROOT/sub/real2"
printf 'owner=org/a\n' > "$ROOT/sub/.owner"
printf 'config-bundle v2\napp sub\n644 real2/x %s\n' "$(b64 hi)" > "$T/sym.bundle"
refuse "symlink inside the app folder" apply "$T/sym.bundle" sub

# stale files are removed, nothing else
printf 'config-bundle v2\napp stale\n644 keep.txt %s\n644 old/dir/gone.txt %s\n' "$(b64 k)" "$(b64 g)" > "$T/s1.bundle"
printf 'config-bundle v2\napp stale\n644 keep.txt %s\n' "$(b64 k2)" > "$T/s2.bundle"
apply "$T/s1.bundle" stale >/dev/null; echo mine > "$ROOT/stale/unrelated.txt"
apply "$T/s2.bundle" stale >/dev/null
check "stale file and empty folders removed" test ! -e "$ROOT/stale/old"
check "unrelated file kept"                  test -f "$ROOT/stale/unrelated.txt"
check "kept file updated"                    test "$(cat "$ROOT/stale/keep.txt")" = k2

# hostile bundles: refused, nothing written
hostile() {  # hostile NAME 'bundle body lines...'
  local name="$1" body="$2"
  printf 'config-bundle v2\napp evil\n%b' "$body" > "$T/h.bundle"
  rm -rf "$ROOT/evil"
  if apply "$T/h.bundle" evil >/dev/null 2>&1; then bad "hostile: $name accepted"; else ok; fi
  [ ! -e "$ROOT/evil" ] || bad "hostile: $name left files behind"
}
H="$(b64 hi)"
hostile "parent traversal"   "644 ../x $H\n"
hostile "nested traversal"   "644 a/../../x $H\n"
hostile "absolute path"      "644 /etc/passwd $H\n"
hostile "dot segment"        "644 a/./b $H\n"
hostile "reserved .owner"    "644 .owner $H\n"
hostile "reserved .files"    "644 .files $H\n"
hostile "reserved temp name" "644 .apply.abc $H\n"
hostile "mode 777"           "777 f $H\n"
hostile "mode 4755"          "4755 f $H\n"
hostile "mode 600x"          "6000 f $H\n"
hostile "duplicate"          "644 f $H\n644 f $H\n"
hostile "file and folder"    "644 f $H\n644 f/g $H\n"
hostile "bad base64"         "644 f !!!\n"
hostile "space in path"      "644 a b $H\n"
hostile "quote in path"      "644 a\\\"b $H\n"
hostile "newline injection"  "644 f $H\n; touch $T/PWNED\n"
hostile "too deep"           "644 a/b/c/d/e/f/g/h/i $H\n"
hostile "long path"          "644 $(printf 'a%.0s' $(seq 1 201)) $H\n"
big="$(head -c 300000 /dev/zero | base64 | tr -d '\n')"
hostile "file too large"     "644 big $big\n"
many=""; for i in $(seq 1 201); do many+="644 f$i $H\n"; done
hostile "too many files"     "$many"
printf 'config-bundle v1\napp evil\n' > "$T/h.bundle";  refuse "wrong version" apply "$T/h.bundle" evil
printf 'config-bundle v2\n' > "$T/h.bundle";            refuse "no app line"   apply "$T/h.bundle" evil
: > "$T/h.bundle";                                       refuse "empty bundle"  apply "$T/h.bundle" evil
refuse "bad app name"  bash "$APPLY" "$T/vw.bundle" --apps-root "$ROOT" --app 'Bad;Name' --owner org/a
refuse "bad owner"     bash "$APPLY" "$T/vw.bundle" --apps-root "$ROOT" --app vaultwarden --owner 'x y'
refuse "bad apps root" bash "$APPLY" "$T/vw.bundle" --apps-root "/a/../b" --app vaultwarden --owner org/a
check "no injected file" test ! -e "$T/PWNED"
check "nothing outside apps root" test "$(tree "$T/home" | tr -d " ")" = "./.gitconfig"

# ---------------- render.py --tfvars ----------------
V="$T/vm"; cp -r "$FIX" "$V"
printf 'GCP_PROJECT=my-proj-123\nGCP_SERVICE_ACCOUNT=deploy@my-proj-123.iam.gserviceaccount.com\n' >>"$V/gcp.env"
cat >>"$V/common.env" <<'EOT'
VM_IMAGE=projects/cos-cloud/global/images/cos-117-18613-164-1
VM_TIMEZONE=Europe/Rome
VM_INTERACTIVE_USER=ann
EOT
# the Google keys are read only from gcp.env
cp -r "$FIX" "$T/g1"; echo 'GCP_ZONE=europe-west1-c' >>"$T/g1/common.env"
refuse "GCP key in common.env"  "${RENDER[@]}" --instance "$T/g1" --app vaultwarden --get VM_NAME
cp -r "$FIX" "$T/g2"; echo 'GCP_PROJECT=my-proj-123' >>"$T/g2/apps/vaultwarden/app.env"
refuse "GCP key in app.env"     "${RENDER[@]}" --instance "$T/g2" --app vaultwarden --get VM_NAME
cp -r "$FIX" "$T/g3"; echo 'VM_NAME=other' >>"$T/g3/gcp.env"
refuse "non-GCP key in gcp.env" "${RENDER[@]}" --instance "$T/g3" --app vaultwarden --get VM_NAME
cp -r "$FIX" "$T/g4"; rm "$T/g4/gcp.env"
refuse "missing gcp.env"        "${RENDER[@]}" --instance "$T/g4" --app vaultwarden --get GCP_ZONE
check "tfvars ok"       "${RENDER[@]}" --instance "$V" --tfvars
check "tfvars apps_root" test "$("${RENDER[@]}" --instance "$V" --tfvars 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["apps_root"])')" = "/mnt/disks/vault-1-data/apps"
check "tfvars: login role goes to GCP_SERVICE_ACCOUNT" test "$("${RENDER[@]}" --instance "$V" --tfvars 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["deploy_service_account"])')" = "deploy@my-proj-123.iam.gserviceaccount.com"
cp -r "$V" "$T/vnosa"; sed -i '/^GCP_SERVICE_ACCOUNT=/d' "$T/vnosa/gcp.env"
refuse "tfvars needs GCP_SERVICE_ACCOUNT" "${RENDER[@]}" --instance "$T/vnosa" --tfvars
check "tfvars content"  test "$("${RENDER[@]}" --instance "$V" --tfvars 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["vm_name"],d["data_disk_gb"],d["deletion_protection"],d["admin_members"])')" = "vault-1 20 True []"
check "tfvars: VM account from gcp.env"  bash -c "cp -r \"$V\" \"$T/vsa\"; echo VM_SERVICE_ACCOUNT=vm-run@p.iam.gserviceaccount.com >>\"$T/vsa/gcp.env\"; python3 -I scripts/render.py --instance \"$T/vsa\" --tfvars | python3 -c \"import json,sys;print(json.load(sys.stdin)[\\\"service_account\\\"])\" | grep -qx vm-run@p.iam.gserviceaccount.com"
refuse "tfvars without VM settings" "${RENDER[@]}" --instance "$FIX" --tfvars
for bad_line in "VM_IMAGE=projects/cos-cloud/global/images/families/cos-stable" "VM_IMAGE=cos-stable" "VM_MACHINE_TYPE=e2 small;x" \
                "VM_DATA_DISK_GB=5" "VM_DATA_DISK_GB=99999" "VM_ADMIN_MEMBERS=bob@x.com" \
                "APPS_ROOT=/var/apps" "DATA_MOUNT=/mnt/disks/other"; do
  cp -r "$V" "$T/vmbad"; sed -i "/^${bad_line%%=*}=/d" "$T/vmbad/common.env"; printf '%s\n' "$bad_line" >>"$T/vmbad/common.env"
  refuse "tfvars rejects: $bad_line" "${RENDER[@]}" --instance "$T/vmbad" --tfvars
  rm -rf "$T/vmbad"
done
cp -r "$V" "$T/vmbad"; sed -i '/^VM_IMAGE=/d' "$T/vmbad/common.env"
cp -r "$V" "$T/vfam"; sed -i 's#^VM_IMAGE=.*#VM_IMAGE=projects/cos-cloud/global/images/family/cos-stable#' "$T/vfam/common.env"
check "tfvars accepts an image family" "${RENDER[@]}" --instance "$T/vfam" --tfvars
check "tfvars passes the family through" test "$("${RENDER[@]}" --instance "$T/vfam" --tfvars 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["image"])')" = "projects/cos-cloud/global/images/family/cos-stable"
rm -rf "$T/vfam"
refuse "tfvars requires VM_IMAGE" "${RENDER[@]}" --instance "$T/vmbad" --tfvars; rm -rf "$T/vmbad"

# ---------------- compose files are copied verbatim ----------------
CV="$T/cv"; cp -r "$FIX" "$CV"; mkdir -p "$CV/apps/cmp/files/sub"
printf 'x=1\n' >"$CV/apps/cmp/app.env"
printf 'services:\n  a:\n    image: x\n    environment:\n      - T=${NOT_DEFINED_HERE}\n      - S=$${LIT}\n%%%% not a comment\n%%include nothing\n    # ${secrets.NOPE}\n' >"$CV/apps/cmp/files/docker-compose.yml"
printf 'a: ${ALSO_UNDEFINED}\n' >"$CV/apps/cmp/files/sub/compose.yaml"
check "verbatim render ok" "${RENDER[@]}" --instance "$CV" --app cmp --out "$T/cv.bundle"
check "verbatim content" test "$(awk 'NR>2 && $2=="docker-compose.yml"{print $3}' "$T/cv.bundle" | base64 -d | cksum)" = "$(cksum <"$CV/apps/cmp/files/docker-compose.yml")"
check "verbatim nested" test "$(awk 'NR>2 && $2=="sub/compose.yaml"{print $3}' "$T/cv.bundle" | base64 -d)" = 'a: ${ALSO_UNDEFINED}'
check "verbatim mode 644" grep -q '^644 docker-compose.yml ' "$T/cv.bundle"

# ---------------- render.py --gcp-setup ----------------
GS="$T/gs"; cp -r "$FIX" "$GS"; echo 'GCP_PROJECT=my-proj-123' >>"$GS/gcp.env"
SETUP=("${RENDER[@]}" --instance "$GS" --gcp-setup --repo acme/my-apps)
check "setup renders"          "${SETUP[@]}"
"${SETUP[@]}" 2>/dev/null | awk '/^```bash$/{n++; next} /^```$/{if(n==1) exit} n==1' >"$T/setup.sh"
"${SETUP[@]}" 2>/dev/null >"$T/setup1.md"
check "setup: one script block only" test "$(grep -c '^```bash$' "$T/setup1.md")" = 1
check "setup: writes and prints the whole gcp.env" grep -q '^cat > gcp.env <<EOF$' "$T/setup1.md"
check "setup script is valid bash" bash -n "$T/setup.sh"
check "setup: project creation commands are printed, commented" test "$(grep -c '^# gcloud projects create "\$PROJECT"' "$T/setup.sh")" = 1
check "setup: no live project creation" test "$(grep -c '^ *gcloud projects create\|^ *gcloud billing projects link' "$T/setup.sh")" = 0
FAKE="$T/fakebin"; mkdir -p "$FAKE"
cat >"$FAKE/gcloud" <<'EOT'
#!/bin/bash
echo "$*" >>"$FAKE_LOG"
case "$*" in "projects describe"*) exit 1;; esac
exit 0
EOT
chmod +x "$FAKE/gcloud"
FAKE_LOG="$T/gcloud.log"; : >"$FAKE_LOG"; export FAKE_LOG
PATH="$FAKE:$PATH" bash "$T/setup.sh" >"$T/setup-out.txt" 2>&1; rc=$?
check "setup script stops when the project cannot be read" test "$rc" = 1
check "setup script says what to do" grep -q 'Either it does not exist, or the Google account you are signed in with cannot see it' "$T/setup-out.txt"
check "setup script names the project in the message" grep -q 'Cannot read the project "my-proj-123"' "$T/setup-out.txt"
check "setup script changes nothing before the project is confirmed" test "$(grep -vc '^projects describe' "$T/gcloud.log")" = 0
# --- the optional VM service account is one flag; run the script against a fake gcloud that succeeds
FAKEOK="$T/fakeok"; mkdir -p "$FAKEOK"
cat >"$FAKEOK/gcloud" <<'EOT'
#!/bin/bash
echo "$*" >>"$FAKE_LOG"
case "$*" in
  "projects describe"*) echo 123456789; exit 0;;
  "billing projects describe"*) echo True; exit 0;;
  "iam service-accounts describe"*) exit 1;;
esac
exit 0
EOT
chmod +x "$FAKEOK/gcloud"
run_setup() { # run_setup NAME SCRIPT [VAR=value ...]: runs the script in its own folder, log in $T/NAME.log, result in $T/NAME/gcp.env
  local name="$1" script="$2"; shift 2
  mkdir -p "$T/$name"; FAKE_LOG="$T/$name.log"; : >"$FAKE_LOG"
  (cd "$T/$name" && env FAKE_LOG="$FAKE_LOG" PATH="$FAKEOK:$PATH" "$@" bash "$script" >"$T/$name.out" 2>&1)
}
check "setup explains the optional VM account" grep -q 'OPTIONAL: a service account for the VM' "$T/setup.sh"
run_setup vmsa-off "$T/setup.sh" X=1
check "setup (default): script succeeds"                         test -s "$T/vmsa-off/gcp.env"
check "setup (default): no VM service account is created"       test "$(grep -c 'service-accounts create vault-1-vm' "$T/vmsa-off.log")" = 0
check "setup (default): gcp.env has the commented VM account"    grep -q '^#VM_SERVICE_ACCOUNT=vault-1-vm@my-proj-123.iam.gserviceaccount.com$' "$T/vmsa-off/gcp.env"
check "setup (default): no live VM account line"                 test "$(grep -c '^VM_SERVICE_ACCOUNT=' "$T/vmsa-off/gcp.env")" = 0
run_setup vmsa-on "$T/setup.sh" CREATE_VM_SA=true
check "setup (CREATE_VM_SA=true): the account is created"        grep -q 'service-accounts create vault-1-vm --project my-proj-123' "$T/vmsa-on.log"
check "setup (CREATE_VM_SA=true): both accounts may use it"      test "$(grep -c 'add-iam-policy-binding vault-1-vm@my-proj-123.iam.gserviceaccount.com.*roles/iam.serviceAccountUser' "$T/vmsa-on.log")" = 2
check "setup (CREATE_VM_SA=true): it gets no role by default"    test "$(grep -c 'projects add-iam-policy-binding my-proj-123 --member serviceAccount:vault-1-vm@' "$T/vmsa-on.log")" = 0
check "setup (CREATE_VM_SA=true): gcp.env has the live line"     grep -q '^VM_SERVICE_ACCOUNT=vault-1-vm@my-proj-123.iam.gserviceaccount.com$' "$T/vmsa-on/gcp.env"
run_setup vmsa-roles "$T/setup.sh" CREATE_VM_SA=true "VM_SA_ROLES=roles/logging.logWriter roles/artifactregistry.reader"
check "setup (VM_SA_ROLES): each role is granted"                test "$(grep -c 'projects add-iam-policy-binding my-proj-123 --member serviceAccount:vault-1-vm@my-proj-123.iam.gserviceaccount.com --role roles/\(logging.logWriter\|artifactregistry.reader\) ' "$T/vmsa-roles.log")" = 2
cp -r "$GS" "$T/gsv"; echo 'VM_SERVICE_ACCOUNT=vm-run@my-proj-123.iam.gserviceaccount.com' >>"$T/gsv/gcp.env"
"${RENDER[@]}" --instance "$T/gsv" --gcp-setup --repo acme/my-apps 2>/dev/null | awk '/^```bash$/{n++; next} /^```$/{if(n==1) exit} n==1' >"$T/setupv.sh"
run_setup vmsa-named "$T/setupv.sh" X=1
check "setup (named in gcp.env): created without any flag"       grep -q 'service-accounts create vm-run --project my-proj-123' "$T/vmsa-named.log"
check "setup (named in gcp.env): gcp.env has the live line"      grep -q '^VM_SERVICE_ACCOUNT=vm-run@my-proj-123.iam.gserviceaccount.com$' "$T/vmsa-named/gcp.env"
run_setup vmsa-named-off "$T/setupv.sh" CREATE_VM_SA=false
check "setup (named, CREATE_VM_SA=false): not created"           test "$(grep -c 'service-accounts create vm-run' "$T/vmsa-named-off.log")" = 0
check "setup (named in gcp.env): both accounts may use it"       test "$(grep -c 'add-iam-policy-binding vm-run@my-proj-123.iam.gserviceaccount.com.*roles/iam.serviceAccountUser' "$T/vmsa-named.log")" = 2
check "setup derives names"    grep -q '^GCP_SERVICE_ACCOUNT=vault-1-deploy@my-proj-123.iam.gserviceaccount.com$' "$T/setup.sh"
check "setup derives provider" grep -q '^GCP_WIF_PROVIDER=projects/\$NUMBER/locations/global/workloadIdentityPools/github/providers/acme-my-apps$' "$T/setup.sh"
check "setup restricts to repo" grep -q "assertion.repository == \"acme/my-apps\"" "$T/setup.sh"
check "setup bucket and region" grep -q 'buckets create gs://my-proj-123-tfstate .*--location europe-west1 ' "$T/setup.sh"
check "setup --no-infra"       test "$("${SETUP[@]}" --no-infra 2>/dev/null | grep -c 'TF_STATE_BUCKET\|compute.admin\|-infra')" = 0
check "setup: least-privilege roles" test "$(grep -c 'roles/compute.instanceAdmin.v1\|roles/compute.securityAdmin' "$T/setup.sh")" = 2
check "setup: no account or IAM admin" test "$(grep -c 'serviceAccountAdmin\|projectIamAdmin\|roles/compute.admin' "$T/setup.sh")" = 0
cp -r "$GS" "$T/gsv"; echo 'VM_SERVICE_ACCOUNT=vm-run@my-proj-123.iam.gserviceaccount.com' >>"$T/gsv/gcp.env"
"${RENDER[@]}" --instance "$T/gsv" --gcp-setup --repo acme/my-apps 2>/dev/null >"$T/setupv.md"
cp -r "$GS" "$T/gsw"; echo 'VM_SERVICE_ACCOUNT=vm-run@my-proj-123.iam.gserviceaccount.com' >>"$T/gsw/common.env"
refuse "VM_SERVICE_ACCOUNT in common.env is refused (belongs in gcp.env)" "${RENDER[@]}" --instance "$T/gsw" --gcp-setup --repo acme/my-apps
cp -r "$GS" "$T/gsx"; echo 'VM_SERVICE_ACCOUNT=' >>"$T/gsx/gcp.env"
check "an empty VM_SERVICE_ACCOUNT in gcp.env means none" "${RENDER[@]}" --instance "$T/gsx" --gcp-setup --repo acme/my-apps
check "tfvars service_account default empty" test "$("${RENDER[@]}" --instance "$V" --tfvars 2>/dev/null | python3 -c 'import json,sys;print(repr(json.load(sys.stdin)["service_account"]))')" = "''"
printf 'GCP_SERVICE_ACCOUNT=ci-deploy@my-proj-123.iam.gserviceaccount.com\nTF_STATE_BUCKET=my-own-bucket\nGCP_WIF_PROVIDER=projects/42/locations/global/workloadIdentityPools/mypool/providers/myprov\n' >>"$GS/gcp.env"
"${SETUP[@]}" 2>/dev/null >"$T/setup2.md"
check "setup keeps your values" grep -q '^GCP_SERVICE_ACCOUNT=ci-deploy@my-proj-123.iam.gserviceaccount.com$' "$T/setup2.md"
check "setup keeps your bucket" grep -q '^TF_STATE_BUCKET=my-own-bucket$' "$T/setup2.md"
check "setup does not create your bucket" test "$(grep -c 'buckets create\|buckets update' "$T/setup2.md")" = 0
check "setup still grants your bucket" grep -q 'buckets add-iam-policy-binding gs://my-own-bucket' "$T/setup2.md"
check "setup keeps your provider (number)" grep -q '^GCP_WIF_PROVIDER=projects/42/locations/global/workloadIdentityPools/mypool/providers/myprov$' "$T/setup2.md"
check "setup checks the project number" grep -q 'NUMBER" = 42' "$T/setup2.md"
refuse "setup needs --repo"    "${RENDER[@]}" --instance "$GS" --gcp-setup
refuse "setup bad --repo"      "${RENDER[@]}" --instance "$GS" --gcp-setup --repo 'a b;c'
refuse "setup needs project"   "${RENDER[@]}" --instance "$FIX" --gcp-setup --repo acme/my-apps
cp -r "$FIX" "$T/gs2"; printf 'GCP_PROJECT=my-proj-123\nGCP_SERVICE_ACCOUNT=ci@other-proj.iam.gserviceaccount.com\n' >>"$T/gs2/gcp.env"
refuse "setup account of another project" "${RENDER[@]}" --instance "$T/gs2" --gcp-setup --repo acme/my-apps
cp -r "$FIX" "$T/gs3"; printf 'GCP_PROJECT=my-proj-123\n' >>"$T/gs3/gcp.env"; sed -i 's/^VM_NAME=.*/VM_NAME=a-very-long-vm-name-xxxx/' "$T/gs3/common.env"
refuse "setup name too long"   "${RENDER[@]}" --instance "$T/gs3" --gcp-setup --repo acme/my-apps

# ---------------- preflight: render.py --preflight-checks and preflight-run.py ----------------
PF="$T/pf"; cp -r "$FIX" "$PF"
cat >>"$PF/gcp.env" <<'EOT'
GCP_PROJECT=my-proj-123
GCP_WIF_PROVIDER=projects/42/locations/global/workloadIdentityPools/github/providers/acme-my-apps
GCP_SERVICE_ACCOUNT=vault-1-deploy@my-proj-123.iam.gserviceaccount.com
EOT
check "preflight (deploy only)" "${RENDER[@]}" --instance "$PF" --preflight-checks
check "preflight deploy-only has no infra checks" test "$("${RENDER[@]}" --instance "$PF" --preflight-checks 2>/dev/null | python3 -c 'import json,sys;print(sorted({c["identity"] for c in json.load(sys.stdin)["checks"]}))')" = "['deploy']"
refuse "preflight needs the settings" "${RENDER[@]}" --instance "$FIX" --preflight-checks
cp -r "$PF" "$T/pf2"
cat >>"$T/pf2/gcp.env" <<'EOT'
GCP_INFRA_WIF_PROVIDER=projects/42/locations/global/workloadIdentityPools/github/providers/acme-my-apps
GCP_INFRA_SERVICE_ACCOUNT=vault-1-infra@my-proj-123.iam.gserviceaccount.com
TF_STATE_BUCKET=my-bucket
TF_STATE_PREFIX=vault-1
EOT
"${RENDER[@]}" --instance "$T/pf2" --preflight-checks >"$T/pf2.json" 2>/dev/null
check "preflight with infra" test "$(python3 -c 'import json;print(sorted({c["identity"] for c in json.load(open("'"$T"'/pf2.json"))["checks"]}))')" = "['deploy', 'infra']"
cp -r "$T/pf2" "$T/pf3"; sed -i '/^TF_STATE_PREFIX=/d' "$T/pf3/gcp.env"
refuse "preflight: partial infra settings" "${RENDER[@]}" --instance "$T/pf3" --preflight-checks
# the runner, against a local stand-in for the Google APIs
cat >"$T/grants-ok.json" <<'EOT'
{"grants": {"/v1/projects/my-proj-123:testIamPermissions": ["iap.tunnelInstances.accessViaIAP","compute.projects.get","compute.instances.create","compute.disks.create","compute.firewalls.create"],
            "/instances/vault-1/testIamPermissions": ["compute.instances.get","compute.instances.osAdminLogin"],
            "/storage/v1/b/my-bucket/": ["storage.objects.get","storage.objects.list","storage.objects.create","storage.objects.delete"]}}
EOT
cat >"$T/grants-bad.json" <<'EOT'
{"grants": {"/v1/projects/my-proj-123:testIamPermissions": ["compute.projects.get","compute.instances.create"],
            "/instances/vault-1/testIamPermissions": 404,
            "/storage/v1/b/my-bucket/": 403}}
EOT
for scenario in ok bad; do
  python3 "$HERE/mock_google.py" "$T/port-$scenario" "$T/grants-$scenario.json" & echo $! >>"$T/mockpids"
done
for _ in $(seq 1 50); do [ -s "$T/port-ok" ] && [ -s "$T/port-bad" ] && break; sleep 0.1; done
RUN() { local sc="$1" id="$2"; shift 2; PREFLIGHT_API_BASE="http://127.0.0.1:$(cat "$T/port-$sc")" GCP_TOKEN=test-token python3 -I "$SHARED/scripts/preflight-run.py" --checks "$T/pf2.json" --identity "$id" "$@"; }
check  "runner: all granted (deploy)" RUN ok deploy
check  "runner: all granted (infra)"  RUN ok infra
refuse "runner: missing access fails" RUN bad deploy
RUN bad deploy >"$T/pf-bad-deploy.md" 2>&1
check "runner names the missing permission" grep -q 'missing `iap.tunnelInstances.accessViaIAP`' "$T/pf-bad-deploy.md"
check "runner prints the fix with real values" grep -q 'roles/iap.tunnelResourceAccessor --condition=None' "$T/pf-bad-deploy.md"
check "runner: missing VM is explained" grep -q 'VM vault-1 does not exist in my-proj-123/europe-west1-b' "$T/pf-bad-deploy.md"
check "runner: granted permission is not reported" test "$(grep -c 'compute.projects.get`' "$T/pf-bad-deploy.md")" = 0
RUN bad deploy --before-vm >"$T/pf-bv.md" 2>&1 || true
check  "runner --before-vm: VM check is skipped, not failed" grep -q 'checked by the deploy itself, after the VM stage' "$T/pf-bv.md"
check  "runner --before-vm: VM missing message is absent" test "$(grep -c 'does not exist in my-proj-123' "$T/pf-bv.md")" = 0
RUN bad infra >"$T/pf-bad-infra.md" 2>&1
check "runner: API error is shown" grep -q 'HTTP 403 mock error 403' "$T/pf-bad-infra.md"
refuse "runner: empty token" env -u GCP_TOKEN PREFLIGHT_API_BASE="http://127.0.0.1:1" python3 -I "$SHARED/scripts/preflight-run.py" --checks "$T/pf2.json" --identity deploy
check "runner never prints the token" test "$(cat "$T"/pf-bad-*.md | grep -c 'test-token')" = 0
kill $(cat "$T/mockpids") 2>/dev/null; wait 2>/dev/null

# ---------------- workflow files ----------------
if command -v npx >/dev/null 2>&1 && npx --yes prettier@3.10.3 --version >/dev/null 2>&1; then
  check "workflow YAML is formatted (Prettier 3.10.3, see .prettierrc)" bash -c "cd '$SHARED' && npx --yes prettier@3.10.3 --check '.github/workflows/*.yml' 'examples/instance-repo/.github/workflows/*.yml'"
else
  echo "skipped: Prettier format check (npx or network not available)"
fi
check "no workflow uses the broken '&& empty-string ||' expression idiom" test "$(grep -rEc "&& ('|\")('|\") \|\|" "$SHARED/.github" "$SHARED/examples" | awk -F: '{n+=$2} END{print n+0}')" = 0
check "setup.yml turns with_infra into the --no-infra flag in the shell" grep -q 'flag="--no-infra"' "$SHARED/.github/workflows/setup.yml"

# ---------------- AUTOVAR_ variables, data and logs folders ----------------
AV="$T/av.bundle"; "${RENDER[@]}" --instance "$FIX" --app vaultwarden --out "$AV" >/dev/null 2>&1
env_of() { awk -v f="$2" 'NR>2 && $2==f{print $3}' "$1" | base64 -d; }
check "AUTOVAR_APP_NAME is provided"  grep -q '^AUTOVAR_APP_NAME=vaultwarden$' <(env_of "$AV" .env)
check "AUTOVAR_DATA_ROOT default"     grep -q '^AUTOVAR_DATA_ROOT=/mnt/disks/vault-1-data/data$' <(env_of "$AV" .env)
check "AUTOVAR_DATA_DIR per app"      grep -q '^AUTOVAR_DATA_DIR=/mnt/disks/vault-1-data/data/vaultwarden$' <(env_of "$AV" .env)
check "AUTOVAR_LOGS_ROOT default"     grep -q '^AUTOVAR_LOGS_ROOT=/mnt/disks/vault-1-logs/logs$' <(env_of "$AV" .env)
check "AUTOVAR_LOGS_DIR per app"      grep -q '^AUTOVAR_LOGS_DIR=/mnt/disks/vault-1-logs/logs/vaultwarden$' <(env_of "$AV" .env)
check "profile .env content is kept"  grep -q '^ContainerUID=' <(env_of "$AV" .env)
"${RENDER[@]}" --instance "$FIX" --app whoami --out "$T/av2.bundle" >/dev/null 2>&1
check "an app without .env gets one"  grep -q '^AUTOVAR_DATA_DIR=/mnt/disks/vault-1-data/data/whoami$' <(env_of "$T/av2.bundle" .env)
check "the generated .env is 600"     grep -q '^600 \.env ' "$T/av2.bundle"
for where in common.env apps/vaultwarden/app.env gcp.env; do
  cp -r "$FIX" "$T/avb"; echo 'AUTOVAR_DATA_DIR=/tmp' >>"$T/avb/$where"
  refuse "AUTOVAR_ key in $where is refused" "${RENDER[@]}" --instance "$T/avb" --app vaultwarden --out "$T/avb.bundle"
  rm -rf "$T/avb"
done
cp -r "$FIX" "$T/avc"; mkdir -p "$T/avc/apps/whoami/files"; printf 'AUTOVAR_APP_NAME=x\n' >"$T/avc/apps/whoami/files/.env"
refuse "AUTOVAR_ line in an .env file is refused" "${RENDER[@]}" --instance "$T/avc" --app whoami --out "$T/avc.bundle"
cp -r "$FIX" "$T/avd"; sed -i 's/^VM_NAME=.*/&\nDATA_ROOT=state\nLOGS_ROOT=out\nLOGS_MOUNT=\/mnt\/disks\/other/' "$T/avd/common.env"
"${RENDER[@]}" --instance "$T/avd" --app whoami --out "$T/avd.bundle" >/dev/null 2>&1
check "DATA_ROOT, LOGS_ROOT and LOGS_MOUNT overrides" grep -q '^AUTOVAR_LOGS_DIR=/mnt/disks/other/out/whoami$' <(env_of "$T/avd.bundle" .env)
check "DATA_ROOT override"            grep -q '^AUTOVAR_DATA_ROOT=/mnt/disks/vault-1-data/state$' <(env_of "$T/avd.bundle" .env)
for bad in "apps" "apps/x" "/abs" "../x"; do
  cp -r "$FIX" "$T/ave"; sed -i "s#^VM_NAME=.*#&\nDATA_ROOT=$bad#" "$T/ave/common.env"
  refuse "DATA_ROOT '$bad' is refused" "${RENDER[@]}" --instance "$T/ave" --app whoami --out "$T/ave.bundle"
  rm -rf "$T/ave"
done
check "get DATA_ROOT"  test "$("${RENDER[@]}" --instance "$FIX" --get DATA_ROOT)" = "/mnt/disks/vault-1-data/data"
check "get LOGS_ROOT"  test "$("${RENDER[@]}" --instance "$FIX" --get LOGS_ROOT)" = "/mnt/disks/vault-1-logs/logs"
# apply-config.sh --ensure-dir
DISK="$T/disk"; mkdir -p "$DISK"
check  "ensure-dir creates folder and parent" bash "$APPLY" "$T/vw.bundle" --apps-root "$ROOT" --app vaultwarden --owner org/a --ensure-dir "$DISK/data/vaultwarden"
check  "ensure-dir result"       test -d "$DISK/data/vaultwarden"
check  "ensure-dir mode 755"     test "$(stat -c %a "$DISK/data/vaultwarden")" = 755
echo keep >"$DISK/data/vaultwarden/state.db"
check  "ensure-dir leaves content alone" bash -c "bash '$APPLY' '$T/vw.bundle' --apps-root '$ROOT' --app vaultwarden --owner org/a --ensure-dir '$DISK/data/vaultwarden' && test \"\$(cat '$DISK/data/vaultwarden/state.db')\" = keep"
refuse "ensure-dir: disk not mounted" bash "$APPLY" "$T/vw.bundle" --apps-root "$ROOT" --app vaultwarden --owner org/a --ensure-dir "$T/nodisk2/data/x"
refuse "ensure-dir: relative"  bash "$APPLY" "$T/vw.bundle" --apps-root "$ROOT" --app vaultwarden --owner org/a --ensure-dir "data/x"
refuse "ensure-dir: dotdot"    bash "$APPLY" "$T/vw.bundle" --apps-root "$ROOT" --app vaultwarden --owner org/a --ensure-dir "$DISK/data/../x"
mkdir -p "$T/real"; ln -s "$T/real" "$DISK/linked"
refuse "ensure-dir: symlinked parent" bash "$APPLY" "$T/vw.bundle" --apps-root "$ROOT" --app vaultwarden --owner org/a --ensure-dir "$DISK/linked/x"

echo "passed: $pass   failed: $failn"
[ "$failn" = 0 ]
