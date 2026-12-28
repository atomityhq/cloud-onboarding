#!/usr/bin/env bash
#
# Behaviour tests for atomity-gcp.sh, using a mock `gcloud` and `terraform`.
#
# Runs everything the script does except talk to Google Cloud: argument
# validation, environment checks, the download and checksum, the generated
# tfvars, the plan / confirm / apply flow, automatic ingestion settings, and
# remove (which keeps the export bucket). It cannot show that the Terraform
# module itself works against Google Cloud. That needs a real project.
#
#   bash test.sh                       # module folder defaults to ..
#   MODULE_DIR=/path/to/gcp bash test.sh
#
# Needs: bash, python3, shellcheck (optional, skipped if missing).

# shellcheck disable=SC2016  # assertions are single-quoted on purpose: they are eval-ed later
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
MODULE_DIR=${MODULE_DIR:-$HERE/..}
ROOT=$(mktemp -d)
SRV_PID=""
trap 'rm -rf "$ROOT"; if [[ -n "$SRV_PID" ]]; then kill "$SRV_PID" 2>/dev/null; fi' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '      %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

[[ -f "$MODULE_DIR/main.tf" ]] || { echo "No module found in $MODULE_DIR"; exit 2; }

# ---------------------------------------------------------------- environment
mkdir -p "$ROOT/bin" "$ROOT/home" "$ROOT/rel"
export PATH="$ROOT/bin:$PATH"
export HOME="$ROOT/home" MOCK_LOG="$ROOT/log" CLOUD_SHELL=true
export ATOMITY_RELEASES_BASE="file://$ROOT/rel" ATOMITY_WORKDIR="$ROOT/work"
: > "$MOCK_LOG"

cat > "$ROOT/bin/gcloud" <<'MOCK'
#!/usr/bin/env bash
echo "gcloud $*" >> "$MOCK_LOG.gcloud"
case "$*" in
  "config get-value account") [[ "${MOCK_NOLOGIN:-0}" == 1 ]] && exit 0; echo "admin@acme.example" ;;
  "auth application-default print-access-token") [[ "${MOCK_NOADC:-0}" == 1 ]] && exit 1; echo token ;;
  "projects describe "*) [[ "${MOCK_NOPROJECT:-0}" == 1 ]] && exit 1; echo "${3}" ;;
esac
exit 0
MOCK

# Prints a long `version` on purpose: a short one hides SIGPIPE bugs under pipefail.
# The state is a list of resource addresses, one per line.
cat > "$ROOT/bin/terraform" <<'MOCK'
#!/usr/bin/env bash
echo "terraform $* (PROJECT=${GOOGLE_PROJECT:-unset})" >> "$MOCK_LOG"
case "$1" in
  version)
    echo "Terraform v${MOCK_TF_VERSION:-1.9.5}"; echo "on linux_amd64"
    for i in $(seq 1 3000); do echo "+ provider registry.terraform.io/hashicorp/google v6.$i.0"; done ;;
  init)
    if [[ "${MOCK_INIT_FAIL_ONCE:-0}" == 1 && ! -f .init_failed ]]; then touch .init_failed; exit 1; fi ;;
  plan)
    echo "Plan: 15 to add, 0 to change, 0 to destroy."
    mode=create
    for a in "$@"; do [[ "$a" == -destroy ]] && mode=destroy; done
    for a in "$@"; do [[ "$a" == -out=* ]] && echo "$mode" > "${a#-out=}"; done ;;
  apply)
    if [[ "${MOCK_APPLY_FAIL:-0}" == 1 ]]; then echo "Error: boom" >&2; exit 1; fi
    if [[ "$(cat tfplan)" == destroy ]]; then rm -f terraform.tfstate; echo "Destroy complete."
    else printf '%s\n' 'google_storage_bucket.export[0]' 'google_service_account.exporter[0]' > terraform.tfstate; echo "Apply complete."; fi ;;
  state)
    case "$2" in
      list) cat terraform.tfstate ;;
      rm) addr="${*: -1}"; grep -vxF "$addr" terraform.tfstate > terraform.tfstate.new; mv terraform.tfstate.new terraform.tfstate ;;
    esac ;;
  output) echo 'connection_details = { gcs_bucket = "mock" }' ;;
esac
MOCK
chmod +x "$ROOT/bin/gcloud" "$ROOT/bin/terraform"

# Three fake Terraform releases made from the real module. Each carries a marker file, so a test
# can tell which one was installed. 9.10.0 is newest by version but sorts before 9.9.x as text.
mkrel() {
  mkdir -p "$ROOT/rel/$1"
  python3 - "$MODULE_DIR" "$ROOT/rel/$1/$1.zip" "$1" <<'PY'
import sys, zipfile, glob, os
src, dst, tag = sys.argv[1:4]
with zipfile.ZipFile(dst, "w") as z:
    for f in sorted(glob.glob(os.path.join(src, "*.tf"))):
        z.write(f, os.path.basename(f))
    z.writestr("marker.tf", f"# {tag}\n")
PY
}
TAG_LO=gcp-tf-v9.9.8; TAG_MID=gcp-tf-v9.9.9; TAG_HI=gcp-tf-v9.10.0
for t in $TAG_LO $TAG_MID $TAG_HI; do mkrel "$t"; done
zipof() { echo "$ROOT/rel/$1/$1.zip"; }
# pinned out of order on purpose: the script must still treat 9.10.0 as the newest
python3 "$HERE/build.py" --version 1.2.3 --tf-tags "$TAG_MID,$TAG_HI,$TAG_LO" \
  --zip "$TAG_LO=$(zipof $TAG_LO)" --zip "$TAG_MID=$(zipof $TAG_MID)" --zip "$TAG_HI=$(zipof $TAG_HI)" \
  --out "$ROOT/dist" >/dev/null || { echo "build.py failed"; exit 2; }
S="$ROOT/dist/atomity-gcp.sh"
SRC="$HERE/atomity-gcp.sh"
ZIP=$(zipof $TAG_HI)
marker() { tr -d '\n' < "$ROOT/work/marker.tf" 2>/dev/null; }

P=acme-finops-prod
SA=atomity-reader@atomity-prod-123.iam.gserviceaccount.com
BASE=(--project-id "$P" --atomity-service-account "$SA" --bucket acme-billing-export
      --focus-dataset gcp_billing_immutable_x_eu --focus-table gcp_billing_export_focus_x)
# shellcheck disable=SC2034  # read inside the eval strings passed to check()
TFV="$ROOT/work/terraform.tfvars"
# shellcheck disable=SC2034
EVF="$ROOT/work/gcp-events.auto.tfvars"
reset() { rm -rf "$ROOT/work"; : > "$MOCK_LOG"; : > "$MOCK_LOG.gcloud"; }
calls() { sed -E 's/ \(PROJECT.*//' "$MOCK_LOG" | tr '\n' ';'; }
out=""; rc=0
# shellcheck disable=SC2034  # rc is read inside the eval strings passed to check()
run() { out=$("$@" 2>&1); rc=$?; }
has() { grep -qF -- "$1" <<<"$out"; }
logged() { grep -qE -- "$1" "$MOCK_LOG"; }

# Run a command under a pseudo-terminal and type $1 at the confirmation prompt.
pty() {
  python3 - "$@" <<'PY'
import os, pty, sys, select
answer, cmd = sys.argv[1], sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
buf = b""; sent = False
while True:
    r, _, _ = select.select([fd], [], [], 10)
    if not r: break
    try: d = os.read(fd, 4096)
    except OSError: break
    if not d: break
    buf += d
    if b"Type 'yes'" in buf and not sent:
        os.write(fd, (answer + "\n").encode()); sent = True
os.waitpid(pid, 0)
sys.stdout.write(buf.decode(errors="replace"))
PY
}

# ---------------------------------------------------------------- static checks
echo "## static"
check "bash syntax" 'bash -n "$SRC"'
if command -v shellcheck >/dev/null 2>&1; then
  check "shellcheck clean" 'shellcheck -s bash "$SRC"'
else
  echo "SKIP  shellcheck not installed"
fi
check "source has the two placeholders" \
  'grep -q "@@SCRIPT_VERSION@@" "$SRC" && grep -q "@@PINNED_MODULES@@" "$SRC"'
check "built script has none left" \
  '! grep -qE "@@(SCRIPT_VERSION|PINNED_MODULES)@@" "$S"'
check "built script checksum file verifies" '(cd "$ROOT/dist" && sha256sum -c atomity-gcp.sh.sha256 >/dev/null 2>&1)'
run python3 "$HERE/build.py" --tf-tags v1 --version 1.0.0 --out "$ROOT/x"
check "build.py rejects a bad tag" '[[ $rc -ne 0 ]] && has "gcp-tf-vX.Y.Z"'
run python3 "$HERE/build.py" --tf-tags azure-tf-v1.0.0 --version 1.0.0 --out "$ROOT/x"
check "build.py rejects another cloud's tag" '[[ $rc -ne 0 ]] && has "gcp-tf-vX.Y.Z"'
run python3 "$HERE/build.py" --tf-tags gcp-tf-v1.0.0 --version 1.0 --out "$ROOT/x"
check "build.py rejects a bad --version" '[[ $rc -ne 0 ]] && has "X.Y.Z"'

pin_zips=(); while read -r t; do t=${t%$'\r'}; pin_zips+=(--zip "$t=$ZIP"); done < <(grep -vE '^[[:space:]]*(#|$)' "$HERE/TERRAFORM_TAGS")
run python3 "$HERE/build.py" --version 1.0.0 "${pin_zips[@]}" --out "$ROOT/x"
check "build.py reads the pins from TERRAFORM_TAGS" 'has "Terraform pin  : $(tr -d "\r" < "$HERE/TERRAFORM_TAGS" | grep -vE "^[[:space:]]*(#|$)" | sed -n 1p)"'

check "stamped pins are newest first by version number" 'grep -q "^PINNED_MODULES=\"$TAG_HI " "$S"'
run python3 "$HERE/build.py" --version 1.0.0 --tf-tags "$TAG_HI,$TAG_HI" --out "$ROOT/x"
check "build.py rejects duplicate tags" '[[ $rc -ne 0 ]] && has "Duplicate"'
run python3 "$HERE/build.py" --version 1.0.0 --tf-tags "$TAG_HI" --zip "gcp-tf-v0.0.1=$ZIP" --out "$ROOT/x"
check "build.py rejects a --zip for a tag that is not pinned" '[[ $rc -ne 0 ]] && has "must be TAG=PATH"'
mkdir -p "$ROOT/bt" && cp "$HERE/build.py" "$HERE/atomity-gcp.sh" "$ROOT/bt/"
run python3 "$ROOT/bt/build.py" --version 1.0.0 --out "$ROOT/x"
check "build.py without TERRAFORM_TAGS or --tf-tags says what to do" '[[ $rc -ne 0 ]] && has "TERRAFORM_TAGS"'
printf '# only a comment\n\n' > "$ROOT/bt/TERRAFORM_TAGS"
run python3 "$ROOT/bt/build.py" --version 1.0.0 --out "$ROOT/x"
check "build.py with an empty pin file refuses" '[[ $rc -ne 0 ]] && has "No Terraform releases to pin"'

# ---------------------------------------------------------------- arguments
echo "## arguments and validation"
reset
run bash "$S" --version
check "--version names the default release" 'has "atomity-gcp.sh 1.2.3 (default Terraform module gcp-tf-v9.10.0)"'
check "--version lists every pin, newest first by version number" 'has "Pinned Terraform modules: gcp-tf-v9.10.0 gcp-tf-v9.9.9 gcp-tf-v9.9.8"'
run bash "$S" frobnicate;                       check "unknown command" 'has "Unknown command: frobnicate"'
run bash "$S" plan --bogus;                     check "unknown option" 'has "Unknown option: --bogus"'
run bash "$S" plan --bucket acme-billing-export
check "project required on the first run" 'has "--project-id is required"'
run bash "$S" plan "${BASE[@]/$P/ACME}"
check "project ID must be an ID" 'has "--project-id contains characters that are not allowed"'
run bash "$S" plan "${BASE[@]/$SA/someone@gmail.com}"
check "Atomity service account must be a service account" 'has "--atomity-service-account contains"'
run bash "$S" plan "${BASE[@]}" --export-prefix 'x"; rm -rf /; "'
check "quotes rejected (tfvars injection)" 'has "characters that are not allowed"'
run bash "$S" plan "${BASE[@]}" --export-prefix 'a${b}c'
check "interpolation rejected" 'has "characters that are not allowed"'
run bash "$S" plan "${BASE[@]}" --export-prefix /leading
check "prefix with a leading slash rejected" 'has "--export-prefix contains"'
run bash "$S" plan "${BASE[@]}" --organization-id acme
check "organization ID must be numeric" 'has "--organization-id contains"'
run bash "$S" plan "${BASE[@]}" --backfill-days -5
check "backfill days must be a number" 'has "Option --backfill-days needs a value" || has "--backfill-days contains"'
run bash "$S" plan --project-id "$P" --bucket --focus-dataset d
check "missing value is not swallowed by the next flag" 'has "Option --bucket needs a value"'
check "no terraform call for any rejected input" '[[ ! -s "$MOCK_LOG" ]]' "$(cat "$MOCK_LOG")"

# ---------------------------------------------------------------- environment
echo "## environment checks"
reset
MOCK_NOLOGIN=1 run bash "$S" plan "${BASE[@]}"
check "not signed in" 'has "Not signed in to Google Cloud"'
MOCK_NOPROJECT=1 run bash "$S" plan "${BASE[@]}"
check "project not visible" 'has "Project $P was not found"'
CLOUD_SHELL=false MOCK_NOADC=1 run bash "$S" plan "${BASE[@]}"
check "outside Cloud Shell without ADC: says how to sign in" 'has "gcloud auth application-default login"'
CLOUD_SHELL=false run bash "$S" plan "${BASE[@]}"
check "outside Cloud Shell with ADC: runs, with a note" 'has "made for Google Cloud Shell" && has "Plan: 15 to add"'
MOCK_TF_VERSION=1.4.0 run bash "$S" plan "${BASE[@]}"
check "Terraform below 1.5.7 rejected" 'has "Terraform 1.5.7 or newer is required. Found 1.4.0"'
MOCK_TF_VERSION=1.5.7 run bash "$S" plan "${BASE[@]}"
check "Terraform 1.5.7 accepted" 'has "Plan: 15 to add"'
fails=0
for _ in $(seq 1 20); do reset; bash "$S" plan "${BASE[@]}" >/dev/null 2>&1 || fails=$((fails + 1)); done
check "20 repeated runs, long 'terraform version' output (SIGPIPE guard)" '[[ $fails -eq 0 ]]' "$fails failures"

# ---------------------------------------------------------------- plan and apply
echo "## plan, apply, confirmation"
reset
run bash "$S" plan "${BASE[@]}" --export-prefix atomity/focus --organization-id 123456789012 --backfill-days 0180
check "plan stops after the plan" 'has "This was only a plan. Nothing was created"'
check "plan runs version, init, plan only" '[[ "$(calls)" == "terraform version;terraform init -input=false -no-color;terraform plan -input=false -out=tfplan;" ]]' "$(calls)"
check "tfvars content" \
  'grep -q "project_id              = \"$P\"" "$TFV" && grep -q "atomity_service_account = \"$SA\"" "$TFV" && grep -q "export_prefix           = \"atomity/focus\"" "$TFV" && grep -q "organization_id         = \"123456789012\"" "$TFV" && grep -q "backfill_days           = 180$" "$TFV"'
check "defaults are left to the module" '! grep -qE "create_bucket|bucket_location|focus_dataset_location" "$TFV"'
check "no automatic ingestion settings unless asked" '[[ ! -f "$EVF" ]]'
check "tfvars is 0600, workdir 0700" '[[ "$(stat -c %a "$TFV")" == 600 && "$(stat -c %a "$ROOT/work")" == 700 ]]'
check "terraform runs with the project set" 'logged "PROJECT=$P"'
reset; bash "$S" plan "${BASE[@]}" --existing-bucket --bucket-location europe-west1 --dataset-location europe-west1 >/dev/null 2>&1
check "existing bucket and locations written" \
  'grep -q "create_bucket           = false" "$TFV" && grep -q "bucket_location         = \"europe-west1\"" "$TFV" && grep -q "focus_dataset_location  = \"europe-west1\"" "$TFV"'

reset
run bash "$S" apply "${BASE[@]}" --yes
check "apply --yes runs plan then apply of that plan" \
  '[[ "$(calls)" == "terraform version;terraform init -input=false -no-color;terraform plan -input=false -out=tfplan;terraform apply -input=false tfplan;terraform output connection_details;" ]]' "$(calls)"
check "apply prints next steps" 'has "enter these values and choose Validate connection"'
check "state kept in the workdir" '[[ -f "$ROOT/work/terraform.tfstate" ]]'
check "saved plan removed after apply" '[[ ! -e "$ROOT/work/tfplan" ]]'

reset
out=$(pty yes bash "$S" apply "${BASE[@]}"); check "typing yes applies" 'has "Apply complete"'
reset
out=$(pty no bash "$S" apply "${BASE[@]}")
check "typing no cancels and never applies" 'has "Cancelled. Nothing was changed." && ! logged "terraform apply"'
reset
out=$(pty y bash "$S" apply "${BASE[@]}"); check "only the whole word yes is accepted" 'has "Cancelled"'
reset
run setsid bash "$S" apply "${BASE[@]}" </dev/null
check "no terminal and no --yes: refuses, applies nothing" 'has "Rerun with --yes" && ! logged "terraform apply"'
reset
MOCK_APPLY_FAIL=1 run bash "$S" apply "${BASE[@]}" --yes
check "failed apply: non-zero exit, no success message" '[[ $rc -ne 0 ]] && ! has "Back in Atomity"'

# ---------------------------------------------------------------- automatic ingestion
echo "## automatic ingestion"
B=0b6b2d1e-1111-4222-8333-944455556666
EV=(--enable-gcp-events --webhook-endpoint "https://app.atomity.example/api/v1/webhooks/gcp/$B"
    --push-service-account "atomity-push-1a2b3c4d@$P.iam.gserviceaccount.com"
    --topic atomity-billing-1a2b3c4d --subscription atomity-billing-1a2b3c4d-push
    --binding-id "$B" --object-prefix atomity-billing-export/)
reset; run bash "$S" plan "${BASE[@]}" --webhook-endpoint "https://x.example/api/v1/webhooks/gcp/$B"
check "event values without --enable-gcp-events rejected" 'has "require --enable-gcp-events" && [[ ! -s "$MOCK_LOG" ]]'
reset; run bash "$S" plan "${BASE[@]}" --enable-gcp-events
check "enable without values: actionable, before terraform" 'has "--webhook-endpoint is required" && [[ ! -s "$MOCK_LOG" ]]'
reset; run bash "$S" plan "${BASE[@]}" "${EV[@]}" --webhook-endpoint "https://app.atomity.example/api/v1/webhooks/gcp/11111111-1111-4111-8111-111111111111"
check "endpoint of another binding rejected" 'has "does not belong to --binding-id"'
reset; run bash "$S" plan "${BASE[@]}" "${EV[@]/atomity-billing-1a2b3c4d-push/other}"
check "foreign subscription name rejected" 'has "--subscription contains"'
reset; run bash "$S" plan "${BASE[@]}" --enable-gcp-events --disable-gcp-events
check "only one mode" 'has "only one automatic ingestion mode"'

reset; run bash "$S" apply "${BASE[@]}" "${EV[@]}" --yes
check "connection and automatic ingestion in one run" 'has "Apply complete" && has "Pub/Sub delivery confirmed"'
check "event settings written, private" \
  'grep -q "gcp_events_binding_id           = \"$B\"" "$EVF" && grep -q "gcp_events_object_prefix        = \"atomity-billing-export/\"" "$EVF" && [[ "$(stat -c %a "$EVF")" == 600 ]]'
check "Pub/Sub project left to the module unless given" '! grep -q gcp_events_project_id "$EVF"'

: > "$MOCK_LOG"
run bash "$S" apply --yes
check "later run without flags reuses saved settings and keeps events" \
  'has "Using the connection settings saved" && has "Apply complete" && [[ -f "$EVF" ]] && logged "PROJECT=$P"'
run bash "$S" apply "${EV[@]}" --pubsub-project acme-pubsub-prod --yes
check "second run with only event flags (the two-step flow)" \
  'has "Apply complete" && grep -q "gcp_events_project_id           = \"acme-pubsub-prod\"" "$EVF" && grep -q "project_id              = \"$P\"" "$TFV" && grep -q "atomity_service_account = \"$SA\"" "$TFV" && grep -q "bucket_name             = \"acme-billing-export\"" "$TFV" && grep -q "focus_dataset           = \"gcp_billing_immutable_x_eu\"" "$TFV" && grep -q "focus_table             = \"gcp_billing_export_focus_x\"" "$TFV"'
run bash "$S" apply --disable-gcp-events --yes
check "--disable-gcp-events removes the settings" 'has "Apply complete" && [[ ! -f "$EVF" ]]'

mkdir -p "$ROOT/oldmod" && cp "$MODULE_DIR"/*.tf "$ROOT/oldmod/" && sed -i '/^variable "gcp_events_binding_id"/,/^}/d' "$ROOT/oldmod/variables.tf"
reset; run bash "$SRC" plan "${BASE[@]}" "${EV[@]}" --module-dir "$ROOT/oldmod"
check "a release without automatic ingestion refuses it instead of ignoring it" 'has "does not support automatic ingestion" && ! logged "terraform plan"'

reset; run bash "$S" apply "${EV[@]}" --yes
check "event flags alone on a fresh machine still need the connection" 'has "--project-id is required"'

# ---------------------------------------------------------------- integrity
echo "## download and integrity"
reset; cp "$ZIP" "$ZIP.orig"; printf 'tampered' >> "$ZIP"
run bash "$S" apply "${BASE[@]}" --yes
check "tampered archive rejected" 'has "Checksum mismatch for $TAG_HI"'
check "tampered newest release: no fallback to an older one" '! has "Trying the next" && ! has "Downloading $TAG_MID"'
check "nothing but the version check ran" '[[ "$(calls)" == "terraform version;" ]]' "$(calls)"
check "no module files installed" '[[ -z "$(ls "$ROOT"/work/*.tf 2>/dev/null)" ]]'
mv "$ZIP.orig" "$ZIP"
reset; ATOMITY_RELEASES_BASE=file:///nonexistent run bash "$S" apply "${BASE[@]}" --yes
check "every pinned release missing: clear error" 'has "None of the pinned Terraform releases could be downloaded"'
reset; run bash "$SRC" apply "${BASE[@]}" --yes
check "unstamped development copy refuses to download" 'has "This is a development copy of the script"'
reset; run bash "$SRC" plan "${BASE[@]}" --module-dir "$MODULE_DIR"
check "--module-dir works for a development copy" 'has "Development mode" && has "Plan: 15 to add"'
run bash "$SRC" plan "${BASE[@]}" --module-dir /tmp
check "--module-dir without main.tf rejected" 'has "No main.tf in /tmp"'

# ---------------------------------------------------------------- several pins
echo "## several pinned releases"
gone() { mv "$ROOT/rel/$1" "$ROOT/gone_$1"; }
back() { mv "$ROOT/gone_$1" "$ROOT/rel/$1"; }
PLAN=(plan "${BASE[@]}")

reset; run bash "$S" "${PLAN[@]}"
check "default runs the newest pin by version (9.10.0, not 9.9.9)" '[[ "$(marker)" == "# $TAG_HI" ]] && has "Downloading $TAG_HI"' "marker=$(marker)"
reset; run bash "$S" "${PLAN[@]}" --module-tag "$TAG_LO"
check "--module-tag runs an older pinned release" '[[ "$(marker)" == "# $TAG_LO" ]] && ! has "Downloading $TAG_HI"' "marker=$(marker)"
reset; run bash "$S" "${PLAN[@]}" --module-tag gcp-tf-v0.0.1
check "--module-tag outside the pinned list is refused, with the list" '[[ $rc -ne 0 ]] && has "not one of this script" && has "$TAG_HI $TAG_MID $TAG_LO"'
run bash "$SRC" plan "${BASE[@]}" --module-dir "$MODULE_DIR" --module-tag "$TAG_LO"
check "--module-dir and --module-tag cannot be combined" 'has "either --module-dir or --module-tag"'
sed -E "s/^($TAG_MID) [0-9a-f]{64}/\1 notahash/" "$S" > "$ROOT/damaged.sh"
run bash "$ROOT/damaged.sh" "${PLAN[@]}"
check "a hand-damaged pin list is refused" 'has "damaged list of Terraform releases"'

gone "$TAG_HI"; reset; run bash "$S" "${PLAN[@]}"
check "newest removed: falls back to the next pin with a warning" \
  '[[ "$(marker)" == "# $TAG_MID" ]] && has "$TAG_HI is no longer available"' "marker=$(marker)"
reset; run bash "$S" "${PLAN[@]}" --module-tag "$TAG_HI"
check "an explicit --module-tag that is gone does not fall back" '[[ $rc -ne 0 ]] && has "$TAG_HI could not be found" && ! has "Downloading $TAG_MID"'
back "$TAG_HI"

# Real HTTP status codes, so the decision is tested on curl's own status-code path.
cat > "$ROOT/serve.py" <<'PY'
import http.server, json, os, sys
root, codes_path, port_path = sys.argv[1:4]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        parts = self.path.strip("/").split("/")
        code = json.load(open(codes_path)).get(parts[0])
        if code and code != 200:
            self.send_response(code); self.end_headers(); return
        f = os.path.join(root, *parts)
        if os.path.isfile(f):
            data = open(f, "rb").read()
            self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
        else:
            self.send_response(404); self.end_headers()
    def log_message(self, *a): pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(port_path, "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
echo '{}' > "$ROOT/codes.json"
python3 "$ROOT/serve.py" "$ROOT/rel" "$ROOT/codes.json" "$ROOT/port" >"$ROOT/http-server.log" 2>&1 &
SRV_PID=$!
HTTP=""; http_ready=0
for _ in $(seq 1 50); do
  if ! kill -0 "$SRV_PID" 2>/dev/null; then echo "FAIL: local HTTP test server exited" >&2; cat "$ROOT/http-server.log" >&2; exit 1; fi
  if [[ -s "$ROOT/port" ]]; then
    HTTP="http://127.0.0.1:$(cat "$ROOT/port")"
    if curl --noproxy '*' --silent --output /dev/null --connect-timeout 1 --max-time 1 "$HTTP/"; then http_ready=1; break; fi
  fi
  sleep 0.1
done
[[ "$http_ready" == 1 ]] || { echo "FAIL: local HTTP test server was not reachable at $HTTP" >&2; exit 1; }
export NO_PROXY="127.0.0.1,localhost${NO_PROXY:+,$NO_PROXY}"
export no_proxy="127.0.0.1,localhost${no_proxy:+,$no_proxy}"
setcode() { printf '{"%s": %s}' "$1" "$2" > "$ROOT/codes.json"; }
for code in 404 410; do
  setcode "$TAG_HI" $code; reset; ATOMITY_RELEASES_BASE=$HTTP run bash "$S" "${PLAN[@]}"
  check "HTTP $code on the newest: falls back to the next pin" '[[ "$(marker)" == "# $TAG_MID" ]]' "marker=$(marker) $out"
done
for code in 403 500; do
  setcode "$TAG_HI" $code; reset; ATOMITY_RELEASES_BASE=$HTTP run bash "$S" "${PLAN[@]}"
  check "HTTP $code on the newest: stops, does not fall back" '[[ $rc -ne 0 ]] && has "Could not download" && ! has "Downloading $TAG_MID"' "$out"
done
echo '{}' > "$ROOT/codes.json"

echo "## remove uses the release that created the connection"
reset; bash "$S" apply "${BASE[@]}" --module-tag "$TAG_LO" --yes >/dev/null 2>&1
check "apply records the release it used" '[[ "$(cat "$ROOT/work/.atomity-module")" == "$TAG_LO" ]]'
run bash "$S" remove --yes
check "remove picks that release, not the newest" 'has "Downloading $TAG_LO" && ! has "Downloading $TAG_HI" && has "are removed."'
reset; run bash "$S" "${PLAN[@]}"
check "plan never records a release (nothing was created)" '[[ ! -f "$ROOT/work/.atomity-module" ]]'

# ---------------------------------------------------------------- re-run, safety
echo "## re-run and safety"
reset; bash "$S" apply "${BASE[@]}" --yes >/dev/null 2>&1
echo stale > "$ROOT/work/removed_in_newer_release.tf"
bash "$S" apply "${BASE[@]}" --yes >/dev/null 2>&1
check "re-run keeps the state" '[[ -f "$ROOT/work/terraform.tfstate" ]]'
check "re-run removes .tf files an older release had" '[[ ! -f "$ROOT/work/removed_in_newer_release.tf" && -f "$ROOT/work/main.tf" ]]'
reset; MOCK_INIT_FAIL_ONCE=1 bash "$S" plan "${BASE[@]}" >/dev/null 2>&1
check "failed init is retried with -upgrade" 'logged "init -input=false -upgrade"'
run env ATOMITY_WORKDIR="$HOME" bash "$S" plan "${BASE[@]}"
check "refuses \$HOME as the working directory" 'has "Refusing to use"'
run env ATOMITY_WORKDIR=/ bash "$S" plan "${BASE[@]}"
check "refuses / as the working directory" 'has "Refusing to use"'

# ---------------------------------------------------------------- remove
echo "## remove"
reset
run bash "$S" remove
check "no state: manual steps, exit 1" '[[ $rc -eq 1 ]] && has "Atomity FOCUS export" && has "atomity-export-"'
check "no state: nothing run" '! logged "destroy|apply"'

reset; bash "$S" apply "${BASE[@]}" --yes >/dev/null 2>&1
# shellcheck disable=SC2034  # read inside the eval string passed to check()
before=$(cat "$ROOT/work/terraform.tfstate")
echo keep > "$HOME/sentinel.tf"; : > "$MOCK_LOG"
out=$(pty no bash "$S" remove)
check "remove, answer no: cancelled, state restored unchanged" \
  'has "Cancelled. Nothing was changed." && [[ "$(cat "$ROOT/work/terraform.tfstate")" == "$before" ]] && ! logged "terraform apply"'
check "remove takes the bucket out of the plan" 'logged "state rm -no-color google_storage_bucket.export\[0\]" && logged "plan -destroy"'
: > "$MOCK_LOG"
out=$(pty yes bash "$S" remove)
check "remove, answer yes: removes" 'has "are removed."'
check "remove says the bucket was kept" 'has "export bucket and its files were not touched"'
check "workdir deleted after success" '[[ ! -e "$ROOT/work" ]]'
check "files outside the workdir untouched" '[[ -f "$HOME/sentinel.tf" ]]'

reset; bash "$S" apply "${BASE[@]}" --yes >/dev/null 2>&1
MOCK_APPLY_FAIL=1 run bash "$S" remove --yes
check "failed destroy keeps workdir and state for a retry" '[[ $rc -ne 0 && -f "$ROOT/work/terraform.tfstate" ]]'
run bash "$S" remove --yes
check "retry succeeds and then deletes the workdir" 'has "are removed." && [[ ! -e "$ROOT/work" ]]'

# ---------------------------------------------------------------- one paste
echo "## the wizard's one-paste command"
SHA=$(cut -d' ' -f1 "$ROOT/dist/atomity-gcp.sh.sha256")
mkdir -p "$ROOT/rel/gcp-shell-v1.2.3"; cp "$ROOT/dist/atomity-gcp.sh" "$ROOT/rel/gcp-shell-v1.2.3/"
paste_cmd() {
  cat <<CMD
rm -rf "$ROOT/shellhome" && mkdir -p "$ROOT/shellhome" && cd "$ROOT/shellhome"
curl -fsSLO file://$ROOT/rel/gcp-shell-v1.2.3/atomity-gcp.sh
echo "$1  atomity-gcp.sh" | sha256sum -c - && bash atomity-gcp.sh apply \\
  --project-id $P --atomity-service-account $SA --bucket acme-billing-export \\
  --focus-dataset gcp_billing_immutable_x_eu --focus-table gcp_billing_export_focus_x
CMD
}
reset; paste_cmd "$SHA" > "$ROOT/paste_ok.sh"
out=$(pty yes bash "$ROOT/paste_ok.sh")
check "correct checksum: script verified, runs, applies" 'has "atomity-gcp.sh: OK" && has "Checksum verified." && has "Apply complete"'
reset; paste_cmd "$(printf '0%.0s' $(seq 1 64))" > "$ROOT/paste_bad.sh"
run bash "$ROOT/paste_bad.sh"
check "wrong checksum: script never runs" 'has "FAILED" && [[ ! -s "$MOCK_LOG" ]]'

# ---------------------------------------------------------------- summary
echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
