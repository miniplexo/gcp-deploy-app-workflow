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
printf 'GCP_PROJECT=my-proj-123\n' >>"$V/gcp.env"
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
check "tfvars: the login role goes to the derived deploy account" test "$("${RENDER[@]}" --instance "$V" --tfvars 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["deploy_service_account"])')" = "vault-1-deploy@my-proj-123.iam.gserviceaccount.com"
cp -r "$V" "$T/vlong"; sed -i 's/^VM_NAME=.*/VM_NAME=a-very-long-vm-name-xxxx/' "$T/vlong/common.env"
refuse "tfvars: VM_NAME too long for the derived account names" "${RENDER[@]}" --instance "$T/vlong" --tfvars
# values we can derive are not read from gcp.env any more: each old key is refused there, with the allowed keys listed
for old in GCP_WIF_PROVIDER GCP_SERVICE_ACCOUNT GCP_INFRA_WIF_PROVIDER GCP_INFRA_SERVICE_ACCOUNT TF_STATE_PREFIX; do
  cp -r "$V" "$T/vold"; echo "$old=x" >>"$T/vold/gcp.env"
  refuse "gcp.env no longer takes $old" "${RENDER[@]}" --instance "$T/vold" --tfvars; rm -rf "$T/vold"
done
cp -r "$V" "$T/vold"; echo "TF_STATE_PREFIX=x" >>"$T/vold/gcp.env"
check "the refusal lists what gcp.env takes" bash -c "python3 -I scripts/render.py --instance '$T/vold' --tfvars 2>&1 | grep -q 'allowed: GCP_PROJECT, GCP_PROJECT_NUMBER, GCP_ZONE, TF_STATE_BUCKET, VM_SERVICE_ACCOUNT'"
rm -rf "$T/vold"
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
check "setup (default): never creates a project or links billing" test "$(grep -c 'projects create\|billing projects link' "$T/vmsa-off.log")" = 0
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
# --- stops at the first problem, with a message, and writes no gcp.env
cat >"$FAKEOK/gcloud-fail" <<'EOT'
#!/bin/bash
echo "$*" >>"$FAKE_LOG"
case "$*" in
  "projects describe"*) echo 123456789; exit 0;;
  "billing projects describe"*) echo "${FAKE_BILLING-True}"; exit 0;;
  "services enable"*) [ "${FAKE_ERR-}" = OK ] && exit 0; echo "${FAKE_ERR-ERROR: Billing must be enabled for activation of service(s)}" >&2; exit 1;;
  "storage buckets describe"*) exit 1;;
  "storage buckets create"*) echo "${FAKE_BUCKET_ERR-}" >&2; [ -z "${FAKE_BUCKET_ERR-}" ] || exit 1;;
  "iam service-accounts describe"*) exit 1;;
esac
exit 0
EOT
chmod +x "$FAKEOK/gcloud-fail"
FAKEFAIL="$T/fakefail"; mkdir -p "$FAKEFAIL"; cp "$FAKEOK/gcloud-fail" "$FAKEFAIL/gcloud"
run_fail() { # run_fail NAME [VAR=value ...]
  local name="$1"; shift; mkdir -p "$T/$name"; FAKE_LOG="$T/$name.log"; : >"$FAKE_LOG"
  (cd "$T/$name" && env FAKE_LOG="$FAKE_LOG" PATH="$FAKEFAIL:$PATH" "$@" bash "$T/setup.sh" >"$T/$name.out" 2>&1); echo $? >"$T/$name.rc"
}
run_fail stop-enable X=1
check "setup stops when a command fails"                  test "$(cat "$T/stop-enable.rc")" != 0
check "setup says it stopped and at which step"           grep -q 'STOPPED. This step failed: 1. Switching on the Google APIs' "$T/stop-enable.out"
check "setup shows which command"                         grep -q 'gcloud services enable compute.googleapis.com' "$T/stop-enable.out"
check "setup shows Google's own error text"               grep -q '| ERROR: Billing must be enabled for activation of service(s)' "$T/stop-enable.out"
check "setup explains a billing error and the fix"        grep -q 'Billing is not linked to the project' "$T/stop-enable.out"
check "setup runs nothing after the failed command"       test "$(grep -c 'iam service-accounts create' "$T/stop-enable.log")" = 0
check "setup writes no gcp.env after a failure"           test ! -e "$T/stop-enable/gcp.env"
# each kind of error gets its own plain explanation
hintcase() { # hintcase NAME "what Google printed" "expected explanation"
  run_fail "hint-$1" "FAKE_ERR=$2"
  check "setup explains: $1" grep -q "$3" "$T/hint-$1.out"
  check "setup stops (no gcp.env): $1" test ! -e "$T/hint-$1/gcp.env"
}
hintcase permission "ERROR: PERMISSION_DENIED: caller does not have permission" "may not do this in project my-proj-123"
hintcase api-off "ERROR: API [iam.googleapis.com] has not been used in project 1 before or it is disabled" "still switched off"
hintcase org-policy "ERROR: Constraint constraints/iam.workloadIdentityPoolProviders violated" "organization policy blocks this"
hintcase signin "ERROR: Reauthentication required." "sign-in is missing or expired"
hintcase quota "ERROR: Quota exceeded for quota metric" "quota or rate limit"
hintcase unknown "ERROR: something nobody has seen" "No known cause matches"
run_fail hint-bucket "FAKE_ERR=OK" "FAKE_BUCKET_ERR=HTTPError 409: The requested bucket name is not available. The bucket namespace is shared by all users of the system."
check "setup explains a taken bucket name"                grep -q 'bucket name is taken by someone else' "$T/hint-bucket.out"
check "setup says the bucket name follows the project id" grep -q 'derived from the project id (<project>-tfstate)' "$T/hint-bucket.out"
check "setup explains a deleted pool or provider"         grep -q 'workload-identity-pools undelete github' "$T/setup.sh"
run_fail stop-billing FAKE_BILLING=False
check "setup stops when billing is off"                   test "$(cat "$T/stop-billing.rc")" != 0
check "setup explains the billing problem and the fix"    grep -q 'Billing is not enabled for the project "my-proj-123"' "$T/stop-billing.out"
check "setup gives the billing link command"              grep -q 'gcloud billing projects link "my-proj-123" --billing-account=<BILLING_ACCOUNT_ID>' "$T/stop-billing.out"
check "setup does nothing else when billing is off"       test "$(grep -vc '^projects describe\|^billing projects describe' "$T/stop-billing.log")" = 0
run_fail warn-billing FAKE_BILLING=
check "setup only warns when billing cannot be read"      grep -q 'could not read the billing status' "$T/warn-billing.out"
check "setup derives the deploy account"   grep -q 'service-accounts create vault-1-deploy --project "\$PROJECT"' "$T/setup.sh"
check "setup derives the infra account"    grep -q 'service-accounts create vault-1-infra --project "\$PROJECT"' "$T/setup.sh"
check "setup derives the provider from the repository" grep -q 'providers create-oidc acme-my-apps ' "$T/setup.sh"
check "setup binds the account to this repository only" grep -q 'workloadIdentityPools/github/attribute.repository/acme/my-apps' "$T/setup.sh"
check "setup prints the project number" grep -q '^GCP_PROJECT_NUMBER=\$NUMBER$' "$T/setup.sh"
check "setup prints no value the pipeline can derive" test "$(grep -c '^GCP_WIF_PROVIDER\|^GCP_SERVICE_ACCOUNT\|^GCP_INFRA\|^TF_STATE_PREFIX' "$T/setup.sh")" = 0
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
cp -r "$GS" "$T/gsn"; echo 'GCP_PROJECT_NUMBER=999999999999' >>"$T/gsn/gcp.env"
"${RENDER[@]}" --instance "$T/gsn" --gcp-setup --repo acme/my-apps 2>/dev/null | awk '/^```bash$/{n++; next} /^```$/{if(n==1) exit} n==1' >"$T/setupn.sh"
check "setup checks the project number you gave" grep -q 'NUMBER" = 999999999999' "$T/setupn.sh"
mkdir -p "$T/numwrong"; (cd "$T/numwrong" && env FAKE_LOG="$T/numwrong.log" PATH="$FAKEOK:$PATH" bash "$T/setupn.sh" >"$T/numwrong.out" 2>&1); echo $? >"$T/numwrong.rc"
check "setup stops when the number you gave is wrong" test "$(cat "$T/numwrong.rc")" != 0
check "setup says which number is right" grep -q 'has GCP_PROJECT_NUMBER=999999999999, but project my-proj-123 has number 123456789' "$T/numwrong.out"
check "setup creates nothing after a wrong number" test "$(grep -c 'iam service-accounts create' "$T/numwrong.log")" = 0
refuse "setup needs --repo"    "${RENDER[@]}" --instance "$GS" --gcp-setup
refuse "setup bad --repo"      "${RENDER[@]}" --instance "$GS" --gcp-setup --repo 'a b;c'
refuse "setup needs project"   "${RENDER[@]}" --instance "$FIX" --gcp-setup --repo acme/my-apps
# --- TF_STATE_BUCKET: absent (or, tolerated, blank) = derived <project>-tfstate; a value is the override and is never created by the setup
check "setup (default): the printed gcp.env shows the derived bucket commented out" grep -q '^#TF_STATE_BUCKET=my-proj-123-tfstate$' "$T/vmsa-off/gcp.env"
check "setup (default): no live TF_STATE_BUCKET line" test "$(grep -c '^TF_STATE_BUCKET=' "$T/vmsa-off/gcp.env")" = 0
check "setup (default): the script creates the derived bucket" grep -q 'run gcloud storage buckets create gs://my-proj-123-tfstate' "$T/setup.sh"
mkdir -p "$T/bk"; cp -r "$GS" "$T/bk/blank"; echo 'TF_STATE_BUCKET=' >>"$T/bk/blank/gcp.env"
cp -r "$GS" "$T/bk/own"; echo 'TF_STATE_BUCKET=team-state-bucket' >>"$T/bk/own/gcp.env"
cp -r "$GS" "$T/bk/bad"; echo 'TF_STATE_BUCKET=Bad_Bucket' >>"$T/bk/bad/gcp.env"
check "derived: a blank TF_STATE_BUCKET means the derived name" test "$("${RENDER[@]}" --instance "$T/bk/blank" --repo acme/my-apps --gcp-setup 2>/dev/null | grep -c 'buckets create gs://my-proj-123-tfstate')" = 1
refuse "TF_STATE_BUCKET must be a bucket name" "${RENDER[@]}" --instance "$T/bk/bad" --repo acme/my-apps --gcp-setup
"${RENDER[@]}" --instance "$T/bk/own" --repo acme/my-apps --gcp-setup 2>/dev/null >"$T/bk-own.md"
check "setup (own bucket): never creates or changes it" test "$(grep -c 'buckets create\|buckets update' "$T/bk-own.md")" = 0
check "setup (own bucket): still grants the infra account on it" grep -q 'buckets add-iam-policy-binding gs://team-state-bucket' "$T/bk-own.md"
check "setup (own bucket): the printed gcp.env keeps the line" grep -q '^TF_STATE_BUCKET=team-state-bucket$' "$T/bk-own.md"
check "setup (own bucket): no 'name taken' explanation (it is not created here)" test "$(grep -c 'bucket name is not available' "$T/bk-own.md")" = 0
check "setup (own bucket): intro still mentions the option" grep -q 'TF_STATE_BUCKET' "$T/bk-own.md"
for old in GCP_WIF_PROVIDER GCP_SERVICE_ACCOUNT GCP_INFRA_WIF_PROVIDER GCP_INFRA_SERVICE_ACCOUNT TF_STATE_PREFIX; do
  cp -r "$GS" "$T/gs2"; echo "$old=x" >>"$T/gs2/gcp.env"
  refuse "setup: gcp.env no longer takes $old" "${RENDER[@]}" --instance "$T/gs2" --gcp-setup --repo acme/my-apps; rm -rf "$T/gs2"
done
cp -r "$FIX" "$T/gs3"; printf 'GCP_PROJECT=my-proj-123\n' >>"$T/gs3/gcp.env"; sed -i 's/^VM_NAME=.*/VM_NAME=a-very-long-vm-name-xxxx/' "$T/gs3/common.env"
refuse "setup name too long"   "${RENDER[@]}" --instance "$T/gs3" --gcp-setup --repo acme/my-apps

# ---------------- preflight: render.py --preflight-checks and preflight-run.py ----------------
PF="$T/pf"; cp -r "$FIX" "$PF"
cat >>"$PF/gcp.env" <<'EOT'
GCP_PROJECT=my-proj-123
GCP_PROJECT_NUMBER=123456789012
EOT
PFC=("${RENDER[@]}" --repo acme/my-apps --preflight-checks)
check "preflight (deploy only)" "${PFC[@]}" --instance "$PF"
check "preflight deploy-only has no infra checks" test "$("${PFC[@]}" --instance "$PF" 2>/dev/null | python3 -c 'import json,sys;print(sorted({c["identity"] for c in json.load(sys.stdin)["checks"]}))')" = "['deploy']"
check "preflight signs in with the derived provider and account" test "$("${PFC[@]}" --instance "$PF" 2>/dev/null | python3 -c 'import json,sys;s=json.load(sys.stdin)["settings"];print(s["deploy_wif"],s["deploy_sa"])')" = "projects/123456789012/locations/global/workloadIdentityPools/github/providers/acme-my-apps vault-1-deploy@my-proj-123.iam.gserviceaccount.com"
refuse "preflight needs the settings" "${PFC[@]}" --instance "$FIX"
refuse "preflight needs --repo" "${RENDER[@]}" --instance "$PF" --preflight-checks
cp -r "$PF" "$T/pf3"; sed -i '/^GCP_PROJECT_NUMBER=/d' "$T/pf3/gcp.env"
refuse "preflight needs the project number" "${PFC[@]}" --instance "$T/pf3"
check "the missing-number message says where to get it" bash -c "python3 -I scripts/render.py --instance '$T/pf3' --repo acme/my-apps --preflight-checks 2>&1 | grep -q \"GCP_PROJECT_NUMBER is missing in gcp.env. The setup script prints it\""
"${PFC[@]}" --instance "$PF" --vm-stage >"$T/pf2.json" 2>/dev/null
check "preflight with a VM stage checks the infra account too" test "$(python3 -c 'import json;print(sorted({c["identity"] for c in json.load(open("'"$T"'/pf2.json"))["checks"]}))')" = "['deploy', 'infra']"
check "preflight: the state bucket is derived" grep -q 'storage/v1/b/my-proj-123-tfstate/' "$T/pf2.json"
# --derived: what the workflows read
DER=("${RENDER[@]}" --repo acme/my-apps --derived)
check "derived: all names" test "$("${DER[@]}" --instance "$PF" 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["wif"],d["deploy_sa"],d["infra_sa"],d["bucket"],d["prefix"])')" = "projects/123456789012/locations/global/workloadIdentityPools/github/providers/acme-my-apps vault-1-deploy@my-proj-123.iam.gserviceaccount.com vault-1-infra@my-proj-123.iam.gserviceaccount.com my-proj-123-tfstate vault-1"
cp -r "$PF" "$T/pfo"; echo 'TF_STATE_BUCKET=team-state-bucket' >>"$T/pfo/gcp.env"
check "derived: an own bucket is used as written" test "$("${DER[@]}" --instance "$T/pfo" 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["bucket"],d["bucket_own"])')" = "team-state-bucket True"
check "derived: the default bucket is not marked as yours" test "$("${DER[@]}" --instance "$PF" 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["bucket"],d["bucket_own"])')" = "my-proj-123-tfstate False"
"${PFC[@]}" --instance "$T/pfo" --vm-stage >"$T/pfo.json" 2>/dev/null
check "preflight checks the bucket you named" grep -q 'storage/v1/b/team-state-bucket/' "$T/pfo.json"
check "preflight: a missing own bucket is not 'created by the setup'" grep -q 'it is yours (TF_STATE_BUCKET)' "$T/pfo.json"
refuse "derived needs the project number" "${DER[@]}" --instance "$T/pf3"
refuse "derived needs --repo" "${RENDER[@]}" --instance "$PF" --derived
refuse "derived rejects a bad --repo" "${RENDER[@]}" --instance "$PF" --derived --repo 'a b;c'
cp -r "$PF" "$T/pf4"; sed -i 's/^VM_NAME=.*/VM_NAME=a-very-long-vm-name-xxxx/' "$T/pf4/common.env"
refuse "derived: VM_NAME too long for the account names" "${DER[@]}" --instance "$T/pf4"
cp -r "$PF" "$T/pf5"; sed -i 's/^GCP_PROJECT_NUMBER=.*/GCP_PROJECT_NUMBER=my-proj-123/' "$T/pf5/gcp.env"
refuse "derived: the number must be digits (a project id is not accepted)" "${DER[@]}" --instance "$T/pf5"
# the runner, against a local stand-in for the Google APIs
cat >"$T/grants-ok.json" <<'EOT'
{"grants": {"/v1/projects/my-proj-123:testIamPermissions": ["iap.tunnelInstances.accessViaIAP","compute.projects.get","compute.instances.create","compute.disks.create","compute.firewalls.create"],
            "/instances/vault-1/testIamPermissions": ["compute.instances.get","compute.instances.osAdminLogin"],
            "/storage/v1/b/my-proj-123-tfstate/": ["storage.objects.get","storage.objects.list","storage.objects.create","storage.objects.delete"]}}
EOT
cat >"$T/grants-bad.json" <<'EOT'
{"grants": {"/v1/projects/my-proj-123:testIamPermissions": ["compute.projects.get","compute.instances.create"],
            "/instances/vault-1/testIamPermissions": 404,
            "/storage/v1/b/my-proj-123-tfstate/": 403}}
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
check "access checks ask for compute.projects.get (a real deploy needs it)" grep -q 'compute.projects.get' "$T/pf2.json"
check "the setup grants the deploy account roles/compute.viewer" grep -q 'run gcloud projects add-iam-policy-binding "\$PROJECT" --member serviceAccount:vault-1-deploy@my-proj-123.iam.gserviceaccount.com --role roles/compute.viewer' "$T/setup.sh"
check "every permission the deploy checks ask for is granted by the setup" bash -c "python3 -I '$SHARED/scripts/render.py' --instance '$PF' --repo acme/my-apps --preflight-checks | python3 -c 'import json,sys;[print(f) for c in json.load(sys.stdin)[\"checks\"] if c[\"id\"]==\"deploy-project\" for f in c[\"permissions\"].values()]' | grep -o 'roles/[A-Za-z.0-9]*' | sort -u | while read r; do grep -q -- \"--role \$r\" '$T/setup.sh' || exit 1; done"
RUN bad deploy --before-vm >"$T/pf-bv.md" 2>&1 || true
check  "runner --before-vm: VM check is skipped, not failed" grep -q 'checked by the deploy itself, after the VM stage' "$T/pf-bv.md"
check  "runner --before-vm: VM missing message is absent" test "$(grep -c 'does not exist in my-proj-123' "$T/pf-bv.md")" = 0
RUN bad infra >"$T/pf-bad-infra.md" 2>&1
check "runner: a granted permission is not reported" test "$(grep -c 'compute.instances.create`' "$T/pf-bad-infra.md")" = 0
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
check "no workflow reads a value the pipeline derives" test "$(grep -rc 'GCP_WIF_PROVIDER\|GCP_SERVICE_ACCOUNT\|GCP_INFRA\|TF_STATE_' "$SHARED/.github" "$SHARED/examples/instance-repo/.github" | awk -F: '{n+=$2} END{print n+0}')" = 0
# the setup workflow's own shell: a broken gcp.env puts its cause in the run summary and fails; a good one prints the script
SETUPSH="$T/setup-step.sh"
python3 -c "import yaml,sys;d=yaml.safe_load(open(sys.argv[1]));print([s for s in d['jobs']['setup']['steps'] if s.get('name','').startswith('Write the commands')][0]['run'])" "$SHARED/.github/workflows/setup.yml" >"$SETUPSH"
run_setup_step() { # run_setup_step NAME INSTANCE_DIR
  local d="$T/ss-$1"; mkdir -p "$d/rt"; ln -sfn "$2" "$d/instance"; ln -sfn "$SHARED" "$d/shared"; : >"$d/summary.md"
  (cd "$d" && env GITHUB_ACTIONS=true REPO=acme/my-apps WITH_INFRA=true RUNNER_TEMP="$d/rt" GITHUB_STEP_SUMMARY="$d/summary.md" bash "$SETUPSH" >"$d/out.txt" 2>&1); echo $? >"$d/rc"
}
cp -r "$FIX" "$T/ssbad"; printf 'GCP_PROJECT=__FILL_ME__\n' >>"$T/ssbad/gcp.env"
run_setup_step bad "$T/ssbad"
check "setup step fails on a broken gcp.env"                test "$(cat "$T/ss-bad/rc")" != 0
check "setup step: the summary says it could not print"     grep -q 'The setup instructions could not be printed' "$T/ss-bad/summary.md"
check "setup step: the summary shows the cause"             grep -q 'GCP_PROJECT is still __FILL_ME__' "$T/ss-bad/summary.md"
check "setup step: the summary has no annotation prefix"    test "$(grep -c '::error::\|^error: ' "$T/ss-bad/summary.md")" = 0
check "setup step: the log still shows the cause"           grep -q 'GCP_PROJECT is still __FILL_ME__' "$T/ss-bad/out.txt"
cp -r "$FIX" "$T/ssok"; printf 'GCP_PROJECT=my-proj-123\n' >>"$T/ssok/gcp.env"
run_setup_step ok "$T/ssok"
check "setup step succeeds on a good gcp.env"               test "$(cat "$T/ss-ok/rc")" = 0
check "setup step prints the script into the summary"       grep -q 'Google Cloud setup for `acme/my-apps`' "$T/ss-ok/summary.md"
check "setup step: no failure text on success"              test "$(grep -c 'could not be printed' "$T/ss-ok/summary.md")" = 0
# --- failure causes reach the run summary: the helper, then the real shell of every workflow step that calls render.py
SE="$SHARED/scripts/step-errors.sh"
printf '::error::GCP_PROJECT is still __FILL_ME__\nerror: second problem\n' >"$T/se.err"
: >"$T/se.sum"; GITHUB_STEP_SUMMARY="$T/se.sum" bash "$SE" 1 "Title X" "$T/se.err" >"$T/se.out" 2>&1
check "step-errors: a failure puts the title and the causes into the summary" test "$(grep -c 'Title X\|GCP_PROJECT is still __FILL_ME__\|second problem' "$T/se.sum")" = 3
check "step-errors: the summary has no annotation prefix"                   test "$(grep -c '::error::\|^error: ' "$T/se.sum")" = 0
check "step-errors: the log still shows the causes"                         grep -q 'second problem' "$T/se.out"
: >"$T/se.sum"; GITHUB_STEP_SUMMARY="$T/se.sum" bash "$SE" 0 "Title X" "$T/se.err" >"$T/se.out" 2>&1
check "step-errors: success writes nothing to the summary"                   test ! -s "$T/se.sum"
check "step-errors: success still shows warnings in the log"                 grep -q 'second problem' "$T/se.out"
: >"$T/se.sum"; : >"$T/se.empty"; GITHUB_STEP_SUMMARY="$T/se.sum" bash "$SE" 1 "Title X" "$T/se.empty" >/dev/null 2>&1
check "step-errors: a failure with no captured message says to see the log"  grep -q 'No message was captured' "$T/se.sum"
check "step-errors: never changes the step's exit status"                    bash "$SE" 1 "T" "$T/se.empty"
step_shell() { # step_shell WORKFLOW "step name prefix" > script: the run: text of one step
  python3 -c "import yaml,sys;d=yaml.safe_load(open(sys.argv[1]));print([s for j in d['jobs'].values() for s in j['steps'] if s.get('name','').startswith(sys.argv[2])][0]['run'])" "$SHARED/.github/workflows/$1.yml" "$2" | sed 's/\${{ inputs.vm_stage }}/false/'
}
run_step() { # run_step NAME WORKFLOW "step name prefix" INSTANCE [VAR=value ...]: rc in $T/st-NAME/rc, summary.md, out.txt, output.txt
  local n="$1" wf="$2" sn="$3" inst="$4"; shift 4; local d="$T/st-$n"; mkdir -p "$d/rt"; ln -sfn "$inst" "$d/instance"; ln -sfn "$SHARED" "$d/shared"; : >"$d/summary.md"; : >"$d/output.txt"
  step_shell "$wf" "$sn" >"$d/step.sh"
  (cd "$d" && env GITHUB_ACTIONS=true GITHUB_REPOSITORY=acme/my-apps REPO=acme/my-apps WITH_INFRA=true RUNNER_TEMP="$d/rt" GITHUB_STEP_SUMMARY="$d/summary.md" GITHUB_OUTPUT="$d/output.txt" "$@" bash "$d/step.sh" >"$d/out.txt" 2>&1); echo $? >"$d/rc"
}
cp -r "$FIX" "$T/stbad"; printf 'GCP_PROJECT=my-proj-123\n' >>"$T/stbad/gcp.env"   # no GCP_PROJECT_NUMBER
cp -r "$FIX" "$T/stok";  printf 'GCP_PROJECT=my-proj-123\nGCP_PROJECT_NUMBER=123456789012\n' >>"$T/stok/gcp.env"
run_step pf-bad preflight "Read gcp.env" "$T/stbad"
check "access check: a config problem fails the step"              test "$(cat "$T/st-pf-bad/rc")" != 0
check "access check: the summary says what to fix"                 grep -q 'The access check could not start' "$T/st-pf-bad/summary.md"
check "access check: the summary has the cause"                    grep -q 'GCP_PROJECT_NUMBER is missing in gcp.env' "$T/st-pf-bad/summary.md"
run_step pf-ok preflight "Read gcp.env" "$T/stok"
check "access check: a good config passes"                         test "$(cat "$T/st-pf-ok/rc")" = 0
check "access check: a good config writes no failure heading"      test "$(grep -c 'could not start' "$T/st-pf-ok/summary.md")" = 0
run_step vm-bad deploy "Read the VM settings" "$T/stbad" APP=vaultwarden
check "deploy: a settings problem reaches the summary"             grep -q 'GCP_PROJECT_NUMBER is missing in gcp.env' "$T/st-vm-bad/summary.md"
run_step vm-ok deploy "Read the VM settings" "$T/stok" APP=vaultwarden
check "deploy: good settings pass"                                 test "$(cat "$T/st-vm-ok/rc")" = 0
check "deploy: the derived provider is an output"                  grep -q '^wif=projects/123456789012/locations/global/workloadIdentityPools/github/providers/acme-my-apps$' "$T/st-vm-ok/output.txt"
run_step rd-bad deploy "Render the bundle" "$T/stok" APP=vaultwarden INHERITED='{}' ADDITIONAL=''
check "deploy: a render problem (missing secrets) fails the step"  test "$(cat "$T/st-rd-bad/rc")" != 0
check "deploy: the render problem reaches the summary"             grep -q 'This app could not be rendered' "$T/st-rd-bad/summary.md"
run_step in-bad infra "Validate VM settings" "$FIX"
check "infra: a VM settings problem reaches the summary"           grep -q 'The VM settings need a fix' "$T/st-in-bad/summary.md"
cp -r "$FIX" "$T/stbadapp"; mkdir -p "$T/stbadapp/apps/broken"; printf 'profile: no-such-profile\n' >"$T/stbadapp/apps/broken/app.yaml"
run_step val-bad validate "Render every app" "$T/stbadapp"
check "validate: a broken app reaches the summary"                 grep -q 'An app or setting in this repository needs a fix' "$T/st-val-bad/summary.md"
run_step val-ok validate "Render every app" "$FIX"
check "validate: a good repository passes"                         test "$(cat "$T/st-val-ok/rc")" = 0
check "every workflow step that calls render.py reports its failure to the summary" python3 -c "
import yaml,glob,sys
bad=[(f,s.get('name')) for f in glob.glob('$SHARED/.github/workflows/*.yml') for j in yaml.safe_load(open(f))['jobs'].values() for s in j['steps'] if 'render.py' in s.get('run','') and 'step-errors.sh' not in s['run']]
print(bad); sys.exit(1 if bad else 0)"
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

# every caller workflow names the SAME shared ref in `uses:` and in `shared_ref`, and all files use one ref
refs="$(for f in "$SHARED"/examples/instance-repo/.github/workflows/*.yml; do
  grep -o '^    uses: my-org/deploy/.*@[^ ]*' "$f" | sed 's/.*@//' ; grep -o '^      shared_ref: .*' "$f" | sed 's/.*: //'; done | sort -u)"
check "caller workflows use one shared ref everywhere (now: main)" test "$refs" = main
echo "passed: $pass   failed: $failn"
[ "$failn" = 0 ]
