#!/usr/bin/env bash
#
# Atomity Google Cloud connection for Cloud Shell.
#
# A thin wrapper around the released Atomity Terraform module (gcp/). It
# downloads a pinned release, verifies its checksum, shows you the plan, and
# only changes anything after you confirm. It holds no access definitions of
# its own: Atomity only ever gets the module's read-only roles.
#
#   bash atomity-gcp.sh [apply|plan|remove] [options]
#
# The onboarding wizard generates the full command with your values filled in.

set -euo pipefail
umask 077

# Stamped at release time by build.py. A copy that still has the placeholders
# is a development copy and refuses to download anything.
SCRIPT_VERSION="@@SCRIPT_VERSION@@"
# The Terraform releases this script may run, one "tag sha256" per line. The newest
# is used by default. Every one can be chosen with --module-tag.
PINNED_MODULES="@@PINNED_MODULES@@"

RELEASES_BASE="${ATOMITY_RELEASES_BASE:-https://github.com/atomityhq/cloud-onboarding/releases/download}"
# $HOME is persistent in Cloud Shell, so the Terraform state survives sessions.
WORKDIR="${ATOMITY_WORKDIR:-$HOME/atomity-gcp}"
MIN_TERRAFORM="1.5.7"
TERRAFORM_VERSION="${ATOMITY_TERRAFORM_VERSION:-1.17.3}"
TERRAFORM_BASE_URL="${ATOMITY_TERRAFORM_BASE_URL:-https://releases.hashicorp.com/terraform}"
TERRAFORM_SHA256_AMD64="c020da3e2b9e6ab1484119034bfe4233aa2b1669fc10e2455edded020ccd0510"
TERRAFORM_SHA256_ARM64="f776c79bfd8ab9c2ddef36a2a2c27b8b44f9cd0ab56f7e6ce1e39e5884a985db"

CMD="apply"
PROJECT_ID=""
ATOMITY_SA=""
BUCKET=""
EXPORT_PREFIX=""
FOCUS_DATASET=""
FOCUS_TABLE=""
ORGANIZATION_ID=""
EXISTING_BUCKET=0
BUCKET_LOCATION=""
DATASET_LOCATION=""
BACKFILL_DAYS=""
MODULE_DIR=""
MODULE_TAG=""
USED_TAG=""
MODULE_RECORD=".atomity-module"   # which pinned release created the state, kept for remove
MOD_TAGS=()
MOD_SHAS=()
ASSUME_YES=0
TMP=""
TF_TMP=""
PLAN_FILE=""
STATE_BACKUP=""                    # restored if remove is cancelled or fails before applying
GCP_EVENTS_MODE="keep"
WEBHOOK_ENDPOINT=""
PUSH_SA=""
TOPIC=""
SUBSCRIPTION=""
BINDING_ID=""
OBJECT_PREFIX=""
PUBSUB_PROJECT=""
EVENTS_FILE="gcp-events.auto.tfvars"
BUCKET_ADDRESS="google_storage_bucket.export[0]"

die()  { printf 'Error: %s\n' "$*" >&2; exit 1; }
info() { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

cleanup() {
  if [[ -n "$STATE_BACKUP" && -f "$STATE_BACKUP" ]]; then
    mv -f -- "$STATE_BACKUP" "$WORKDIR/terraform.tfstate"
  fi
  if [[ -n "$PLAN_FILE" ]]; then rm -f -- "$PLAN_FILE"; fi
  if [[ -n "$TMP" && -d "$TMP" ]]; then rm -rf -- "$TMP"; fi
  if [[ -n "$TF_TMP" && -d "$TF_TMP" ]]; then rm -rf -- "$TF_TMP"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

usage() {
  cat <<'USAGE'
Usage: bash atomity-gcp.sh [apply|plan|remove] [options]

Commands
  apply    Show the plan, ask for confirmation, then create everything (default)
  plan     Show the plan and stop. Nothing is created.
  remove   Show what will be removed, ask for confirmation, then remove it.
           The export bucket and its files are kept.

Before you start: enable the FOCUS billing export once in the console
(Billing, Billing export, FOCUS cost export). Google has no API for that.

Connection (needed on the first apply; later runs reuse the saved values)
  --project-id ID                 Project where Google created the FOCUS dataset
  --atomity-service-account EMAIL Atomity's service account from the wizard
  --bucket NAME                   Bucket for the Parquet export
  --focus-dataset NAME            FOCUS dataset (gcp_billing_immutable_...)
  --focus-table NAME              FOCUS table (gcp_billing_export_focus_...)
  --export-prefix PATH            Folder in the bucket (default: atomity-billing-export)
  --organization-id ID            Grant inventory and metrics read access on the
                                  whole organization instead of the project
  --existing-bucket               Use an existing bucket instead of creating it
  --bucket-location LOC           Location of a created bucket (default: EU)
  --dataset-location LOC          BigQuery location of the FOCUS dataset (default: EU)
  --backfill-days N               Days of history to export once (default: 90, 0 skips)

Automatic ingestion (optional; values from Atomity after Register)
  --enable-gcp-events             Set up automatic ingestion
  --disable-gcp-events            Remove automatic ingestion on apply
  --webhook-endpoint URL          Webhook endpoint returned by Atomity
  --push-service-account EMAIL    Push service account returned by Atomity
  --topic NAME                    Topic name returned by Atomity
  --subscription NAME             Subscription name returned by Atomity
  --binding-id ID                 Binding ID returned by Atomity
  --object-prefix PREFIX          Object prefix returned by Atomity (ends in /)
  --pubsub-project ID             Pub/Sub project, if not the connection's project

  Omit both mode flags to keep the saved automatic ingestion settings.

General
  --yes                      Skip the confirmation prompt
  --module-tag TAG           Run this pinned Terraform release instead of the newest one.
                             --version lists the releases this script includes.
  --module-dir DIR           Development only: use a local copy of the module
  --version                  Print the script version and its pinned Terraform releases
  -h, --help                 Show this help
USAGE
}

# A required value must be present and must not be the next option.
need_value() {
  [[ $# -ge 2 && "$2" != --* ]] || die "Option $1 needs a value."
}

# Values end up inside generated tfvars files, so only plain characters are
# accepted. This also rules out quotes and interpolation.
safe() {
  local name=$1 value=$2 pattern=$3
  [[ "$value" =~ $pattern ]] || die "$name contains characters that are not allowed: $value"
}

# True when $1 >= $2. Uses sed rather than head: with pipefail, head closing the
# pipe early can make the producer die with SIGPIPE.
version_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | sed -n '1p')" == "$2" ]]; }

# Reads PINNED_MODULES into MOD_TAGS and MOD_SHAS, newest first by version number.
load_pins() {
  [[ "$PINNED_MODULES" != @@* ]] || return 0
  local tag sha
  while read -r tag sha; do
    [[ -n "$tag" ]] || continue
    if [[ ! "$tag" =~ ^gcp-tf-v[0-9]+\.[0-9]+\.[0-9]+$ || ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
      die "This copy of the script has a damaged list of Terraform releases. Download it again."
    fi
    MOD_TAGS+=("$tag")
    MOD_SHAS+=("$sha")
  done < <(printf '%s\n' "$PINNED_MODULES" | awk 'NF { v=$1; sub(/^.*-v/, "", v); print v, $1, $2 }' | sort -rV | awk '{ print $2, $3 }')
}

print_version() {
  if [[ ${#MOD_TAGS[@]} -gt 0 ]]; then
    info "atomity-gcp.sh ${SCRIPT_VERSION} (default Terraform module ${MOD_TAGS[0]})"
    info "Pinned Terraform modules: ${MOD_TAGS[*]}"
  else
    info "atomity-gcp.sh ${SCRIPT_VERSION} (development copy, no pinned Terraform modules)"
  fi
}

pin_sha() {
  local i
  for i in "${!MOD_TAGS[@]}"; do
    if [[ "${MOD_TAGS[$i]}" == "$1" ]]; then printf '%s' "${MOD_SHAS[$i]}"; return 0; fi
  done
  return 1
}

# The releases to try, in order. --module-tag means exactly that one. Otherwise the newest
# first. For remove, the release that created the state goes first.
module_candidates() {
  local i recorded="" t
  if [[ -n "$MODULE_TAG" ]]; then printf '%s\n' "$MODULE_TAG"; return 0; fi
  if [[ "$CMD" == "remove" && -f "$WORKDIR/$MODULE_RECORD" ]]; then
    recorded=$(sed -n '1p' "$WORKDIR/$MODULE_RECORD")
  fi
  if [[ -n "$recorded" ]] && pin_sha "$recorded" >/dev/null; then printf '%s\n' "$recorded"; fi
  for i in "${!MOD_TAGS[@]}"; do
    t=${MOD_TAGS[$i]}
    if [[ "$t" != "$recorded" ]]; then printf '%s\n' "$t"; fi
  done
}

# Downloads one pinned release into $TMP/module.zip and verifies it.
# Returns 1 if the release no longer exists (404 or 410). Stops the script on a checksum
# mismatch or on any other download error: those must never fall back to another version.
download_module() {
  local tag=$1 want=$2 url="$RELEASES_BASE/$1/$1.zip" code rc=0 actual
  code=$(curl -fsSL -o "$TMP/module.zip" -w '%{http_code}' "$url" 2>"$TMP/curl.err") || rc=$?
  if [[ $rc -ne 0 ]]; then
    # 22: HTTP error, where 404 and 410 mean the release is gone. 37: file not found (tests).
    if [[ $rc -eq 37 || ( $rc -eq 22 && ( "$code" == "404" || "$code" == "410" ) ) ]]; then return 1; fi
    die "Could not download $url: $(tr '\n' ' ' < "$TMP/curl.err")"
  fi
  actual=$(sha256sum "$TMP/module.zip" | awk '{print $1}')
  [[ "$actual" == "$want" ]] \
    || die "Checksum mismatch for $tag. Expected $want but got $actual. The release was changed after this script was built, so nothing was changed and no other version was tried."
  return 0
}

parse_args() {
  if [[ $# -gt 0 && "$1" != -* ]]; then CMD=$1; shift; fi
  case "$CMD" in
    apply|plan|remove) ;;
    help) usage; exit 0 ;;
    *) usage >&2; die "Unknown command: $CMD" ;;
  esac
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --project-id)              need_value "$@"; PROJECT_ID=$2; shift 2 ;;
      --atomity-service-account) need_value "$@"; ATOMITY_SA=$2; shift 2 ;;
      --bucket)                  need_value "$@"; BUCKET=$2; shift 2 ;;
      --export-prefix)           need_value "$@"; EXPORT_PREFIX=$2; shift 2 ;;
      --focus-dataset)           need_value "$@"; FOCUS_DATASET=$2; shift 2 ;;
      --focus-table)             need_value "$@"; FOCUS_TABLE=$2; shift 2 ;;
      --organization-id)         need_value "$@"; ORGANIZATION_ID=$2; shift 2 ;;
      --existing-bucket)         EXISTING_BUCKET=1; shift ;;
      --bucket-location)         need_value "$@"; BUCKET_LOCATION=$2; shift 2 ;;
      --dataset-location)        need_value "$@"; DATASET_LOCATION=$2; shift 2 ;;
      --backfill-days)           need_value "$@"; BACKFILL_DAYS=$2; shift 2 ;;
      --enable-gcp-events|--disable-gcp-events)
        [[ "$GCP_EVENTS_MODE" == "keep" ]] || die "Choose only one automatic ingestion mode."
        if [[ "$1" == --enable-gcp-events ]]; then GCP_EVENTS_MODE="enable"; else GCP_EVENTS_MODE="disable"; fi
        shift ;;
      --webhook-endpoint)        need_value "$@"; WEBHOOK_ENDPOINT=$2; shift 2 ;;
      --push-service-account)    need_value "$@"; PUSH_SA=$2; shift 2 ;;
      --topic)                   need_value "$@"; TOPIC=$2; shift 2 ;;
      --subscription)            need_value "$@"; SUBSCRIPTION=$2; shift 2 ;;
      --binding-id)              need_value "$@"; BINDING_ID=$2; shift 2 ;;
      --object-prefix)           need_value "$@"; OBJECT_PREFIX=$2; shift 2 ;;
      --pubsub-project)          need_value "$@"; PUBSUB_PROJECT=$2; shift 2 ;;
      --module-tag)              need_value "$@"; MODULE_TAG=$2; shift 2 ;;
      --module-dir)              need_value "$@"; MODULE_DIR=$2; shift 2 ;;
      --yes|-y)                  ASSUME_YES=1; shift ;;
      --version)                 print_version; exit 0 ;;
      -h|--help)                 usage; exit 0 ;;
      *) usage >&2; die "Unknown option: $1" ;;
    esac
  done
}

PROJECT_RE='^[a-z][a-z0-9-]{4,28}[a-z0-9]$'
SA_RE='^[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z][a-z0-9-]{4,28}[a-z0-9]\.iam\.gserviceaccount\.com$'
BUCKET_RE='^[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]$'

connection_given() {
  [[ -n "$PROJECT_ID$ATOMITY_SA$BUCKET$FOCUS_DATASET$FOCUS_TABLE$EXPORT_PREFIX$ORGANIZATION_ID$BUCKET_LOCATION$DATASET_LOCATION$BACKFILL_DAYS" || "$EXISTING_BUCKET" -eq 1 ]]
}

validate_connection() {
  [[ -n "$PROJECT_ID" ]]    || die "--project-id is required."
  [[ -n "$ATOMITY_SA" ]]    || die "--atomity-service-account is required."
  [[ -n "$BUCKET" ]]        || die "--bucket is required."
  [[ -n "$FOCUS_DATASET" ]] || die "--focus-dataset is required."
  [[ -n "$FOCUS_TABLE" ]]   || die "--focus-table is required."
  safe "--project-id" "$PROJECT_ID" "$PROJECT_RE"
  safe "--atomity-service-account" "$ATOMITY_SA" "$SA_RE"
  safe "--bucket" "$BUCKET" "$BUCKET_RE"
  safe "--focus-dataset" "$FOCUS_DATASET" '^[A-Za-z0-9_]+$'
  safe "--focus-table" "$FOCUS_TABLE" '^[A-Za-z0-9_]+$'
  safe "--export-prefix" "$EXPORT_PREFIX" '^([A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*)?$'
  safe "--organization-id" "$ORGANIZATION_ID" '^([0-9]{6,20})?$'
  safe "--bucket-location" "$BUCKET_LOCATION" '^[A-Za-z0-9-]*$'
  safe "--dataset-location" "$DATASET_LOCATION" '^[A-Za-z0-9-]*$'
  safe "--backfill-days" "$BACKFILL_DAYS" '^[0-9]{0,4}$'
}

validate_events() {
  local given="$WEBHOOK_ENDPOINT$PUSH_SA$TOPIC$SUBSCRIPTION$BINDING_ID$OBJECT_PREFIX$PUBSUB_PROJECT"
  if [[ "$GCP_EVENTS_MODE" != "enable" ]]; then
    [[ -z "$given" ]] || die "Automatic ingestion values require --enable-gcp-events."
    return 0
  fi
  local guid='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  [[ -n "$WEBHOOK_ENDPOINT" ]] || die "--webhook-endpoint is required with --enable-gcp-events."
  [[ -n "$PUSH_SA" ]]          || die "--push-service-account is required with --enable-gcp-events."
  [[ -n "$TOPIC" ]]            || die "--topic is required with --enable-gcp-events."
  [[ -n "$SUBSCRIPTION" ]]     || die "--subscription is required with --enable-gcp-events."
  [[ -n "$BINDING_ID" ]]       || die "--binding-id is required with --enable-gcp-events."
  [[ "$BINDING_ID" =~ $guid ]] || die "--binding-id must be the binding ID returned by Atomity."
  [[ "$WEBHOOK_ENDPOINT" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/api/v1/webhooks/gcp/[0-9a-f-]{36}$ ]] \
    || die "--webhook-endpoint must be the HTTPS endpoint returned by Atomity."
  [[ "$WEBHOOK_ENDPOINT" == */"$BINDING_ID" ]] || die "--webhook-endpoint does not belong to --binding-id."
  safe "--push-service-account" "$PUSH_SA" '^atomity-push-[0-9a-f]{8}@[a-z][a-z0-9-]{4,28}[a-z0-9]\.iam\.gserviceaccount\.com$'
  safe "--topic" "$TOPIC" '^atomity-billing-[0-9a-f]{8}$'
  safe "--subscription" "$SUBSCRIPTION" '^atomity-billing-[0-9a-f]{8}-push$'
  safe "--object-prefix" "$OBJECT_PREFIX" '^([A-Za-z0-9._-]+/)*$'
  safe "--pubsub-project" "$PUBSUB_PROJECT" '^([a-z][a-z0-9-]{4,28}[a-z0-9])?$'
}

write_tfvars() {
  local f="$WORKDIR/terraform.tfvars"
  {
    echo "# Written by atomity-gcp.sh ${SCRIPT_VERSION}. Deleted by the remove command."
    echo "project_id              = \"$PROJECT_ID\""
    echo "atomity_service_account = \"$ATOMITY_SA\""
    echo "bucket_name             = \"$BUCKET\""
    echo "focus_dataset           = \"$FOCUS_DATASET\""
    echo "focus_table             = \"$FOCUS_TABLE\""
    if [[ -n "$EXPORT_PREFIX" ]];    then echo "export_prefix           = \"$EXPORT_PREFIX\""; fi
    if [[ -n "$ORGANIZATION_ID" ]];  then echo "organization_id         = \"$ORGANIZATION_ID\""; fi
    if [[ "$EXISTING_BUCKET" -eq 1 ]]; then echo "create_bucket           = false"; fi
    if [[ -n "$BUCKET_LOCATION" ]];  then echo "bucket_location         = \"$BUCKET_LOCATION\""; fi
    if [[ -n "$DATASET_LOCATION" ]]; then echo "focus_dataset_location  = \"$DATASET_LOCATION\""; fi
    if [[ -n "$BACKFILL_DAYS" ]];    then echo "backfill_days           = $((10#$BACKFILL_DAYS))"; fi
  } > "$f"
  chmod 600 "$f"
}

write_events() {
  local f="$WORKDIR/$EVENTS_FILE"
  case "$GCP_EVENTS_MODE" in
    keep) return 0 ;;
    disable) rm -f -- "$f"; return 0 ;;
  esac
  {
    echo "# Automatic ingestion. Written by atomity-gcp.sh ${SCRIPT_VERSION}."
    echo "gcp_events_webhook_url          = \"$WEBHOOK_ENDPOINT\""
    echo "gcp_events_push_service_account = \"$PUSH_SA\""
    echo "gcp_events_topic                = \"$TOPIC\""
    echo "gcp_events_subscription         = \"$SUBSCRIPTION\""
    echo "gcp_events_binding_id           = \"$BINDING_ID\""
    if [[ -n "$OBJECT_PREFIX" ]];  then echo "gcp_events_object_prefix        = \"$OBJECT_PREFIX\""; fi
    if [[ -n "$PUBSUB_PROJECT" ]]; then echo "gcp_events_project_id           = \"$PUBSUB_PROJECT\""; fi
  } > "$f"
  chmod 600 "$f"
}

tfvar() { sed -nE "s/^$1[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" "$WORKDIR/terraform.tfvars" | sed -n '1p'; }

install_terraform() {
  [[ "$(uname -s)" == "Linux" ]] \
    || die "Terraform is not installed. Install Terraform $MIN_TERRAFORM or newer and rerun."
  local arch expected url zip got dir="$HOME/.local/bin"
  case "$(uname -m)" in
    x86_64)        arch="amd64"; expected="$TERRAFORM_SHA256_AMD64" ;;
    aarch64|arm64) arch="arm64"; expected="$TERRAFORM_SHA256_ARM64" ;;
    *) die "Unsupported architecture $(uname -m). Install Terraform $MIN_TERRAFORM or newer and rerun." ;;
  esac
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] \
    || die "Terraform $TERRAFORM_VERSION checksum is not configured in this script."

  info "Terraform was not found (or Cloud Shell provided a stub). Installing Terraform $TERRAFORM_VERSION to $dir..."
  TF_TMP=$(mktemp -d)
  zip="$TF_TMP/terraform.zip"
  url="$TERRAFORM_BASE_URL/$TERRAFORM_VERSION/terraform_${TERRAFORM_VERSION}_linux_${arch}.zip"
  curl -fsSLo "$zip" "$url" || die "Could not download Terraform from $url."
  got=$(sha256sum "$zip" | awk '{print $1}')
  [[ "$got" == "$expected" ]] \
    || die "Checksum mismatch for Terraform $TERRAFORM_VERSION. Expected $expected, got $got."

  mkdir -p "$dir"
  unzip -qo "$zip" -d "$dir" terraform
  chmod 755 "$dir/terraform"
  rm -rf -- "$TF_TMP"
  TF_TMP=""
  export PATH="$dir:$PATH"
  hash -r
}

preflight() {
  step "Checking your environment"
  if [[ "${CLOUD_SHELL:-}" != "true" ]]; then
    info "Note: this script is made for Google Cloud Shell. It also works elsewhere if gcloud and Terraform are installed and signed in."
  fi
  local tool
  for tool in gcloud curl unzip sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' was not found. Google Cloud Shell includes it."
  done
  if [[ -x "$HOME/.local/bin/terraform" ]]; then
      export PATH="$HOME/.local/bin:$PATH"
      hash -r
  fi
  local tfv
  tfv=$(terraform version 2>/dev/null | sed -nE '1s/^Terraform v([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' || true)
  if [[ -z "$tfv" ]]; then
     install_terraform
      tfv=$(terraform version 2>/dev/null | sed -nE '1s/^Terraform v([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' || true)
  fi
    [[ -n "$tfv" ]] || die "Could not determine Terraform version after installation."
  version_ge "$tfv" "$MIN_TERRAFORM" || die "Terraform $MIN_TERRAFORM or newer is required. Found $tfv."

  local account
  account=$(gcloud config get-value account 2>/dev/null) || account=""
  [[ -n "$account" ]] || die "Not signed in to Google Cloud. In Cloud Shell you are signed in automatically; elsewhere run 'gcloud auth login'."
  # Terraform uses Application Default Credentials. Cloud Shell provides them.
  if [[ "${CLOUD_SHELL:-}" != "true" ]] && ! gcloud auth application-default print-access-token >/dev/null 2>&1; then
    die "Terraform needs Application Default Credentials. Run 'gcloud auth application-default login', or use Cloud Shell."
  fi
  gcloud projects describe "$PROJECT_ID" --format='value(projectId)' >/dev/null 2>&1 \
    || die "Project $PROJECT_ID was not found, or $account cannot see it. Check the project ID, or switch account."
  info "Signed in as $account. Project $PROJECT_ID. Terraform $tfv."
  export GOOGLE_PROJECT="$PROJECT_ID"
}

fetch_module() {
  step "Getting the Atomity Terraform module"
  TMP=$(mktemp -d)
  local src
  if [[ -n "$MODULE_DIR" ]]; then
    info "Development mode: using the local module in $MODULE_DIR. Checksum verification is skipped."
    [[ -f "$MODULE_DIR/main.tf" ]] || die "No main.tf in $MODULE_DIR."
    src=$MODULE_DIR
  else
    if [[ ${#MOD_TAGS[@]} -eq 0 ]]; then
      die "This is a development copy of the script. Download the released script from the onboarding wizard."
    fi
    local cand sha first="" tried="" main recorded=""
    if [[ "$CMD" == "remove" && -z "$MODULE_TAG" && -f "$WORKDIR/$MODULE_RECORD" ]]; then
      recorded=$(sed -n '1p' "$WORKDIR/$MODULE_RECORD")
      if [[ -n "$recorded" ]] && ! pin_sha "$recorded" >/dev/null; then
        info "This connection was created with $recorded, which this script no longer includes. Using the newest included release instead."
      fi
    fi
    while read -r cand; do
      [[ -n "$cand" ]] || continue
      sha=$(pin_sha "$cand") || die "$cand is not one of this script's pinned Terraform releases. Available: ${MOD_TAGS[*]}"
      if [[ -z "$first" ]]; then first=$cand; fi
      info "Downloading $cand"
      if download_module "$cand" "$sha"; then USED_TAG=$cand; break; fi
      tried="$tried $cand"
      if [[ -n "$MODULE_TAG" ]]; then die "$cand could not be found. It may have been removed."; fi
      info "Warning: $cand is no longer available. Trying the next pinned release."
    done < <(module_candidates)
    [[ -n "$USED_TAG" ]] || die "None of the pinned Terraform releases could be downloaded:$tried"
    if [[ "$USED_TAG" != "$first" ]]; then info "Warning: using $USED_TAG because $first is unavailable."; fi
    info "Checksum verified."
    mkdir "$TMP/x"
    unzip -q "$TMP/module.zip" -d "$TMP/x"
    main=$(find "$TMP/x" -maxdepth 2 -name main.tf | sed -n '1p')
    [[ -n "$main" ]] || die "The release archive does not contain a module."
    src=$(dirname "$main")
  fi
  # Replace the module's own files. State, tfvars and .terraform stay.
  find "$WORKDIR" -maxdepth 1 -name '*.tf' -type f -delete
  cp "$src"/*.tf "$WORKDIR"/
  if [[ -f "$src/.terraform.lock.hcl" ]]; then cp "$src/.terraform.lock.hcl" "$WORKDIR"/; fi
}

tf_init() {
  step "Preparing Terraform"
  (cd "$WORKDIR" && { terraform init -input=false -no-color >/dev/null 2>&1 \
    || terraform init -input=false -upgrade -no-color; })
}

private_files() {
  find "$WORKDIR" -maxdepth 1 -type f \
    \( -name '*.tfstate' -o -name '*.tfstate.*' -o -name '*.tfvars' -o -name tfplan \) \
    -exec chmod 600 {} +
}

confirm() {
  [[ "$ASSUME_YES" -eq 1 ]] && return 0
  # -r /dev/tty is not enough: the node exists even with no terminal attached.
  # Try to open it for real.
  if ! ( : </dev/tty ) 2>/dev/null; then
    die "No terminal to ask for confirmation. Rerun with --yes to proceed without asking."
  fi
  local answer=""
  read -r -p "$1 Type 'yes' to continue: " answer </dev/tty || true
  [[ "$answer" == "yes" ]]
}

do_apply() {
  validate_events
  local save_tfvars=0
  if connection_given; then
    validate_connection
    save_tfvars=1
  elif [[ -f "$WORKDIR/terraform.tfvars" ]]; then
    PROJECT_ID=$(tfvar project_id)
    [[ -n "$PROJECT_ID" ]] || die "Could not read project_id from $WORKDIR/terraform.tfvars."
    info "Using the connection settings saved in $WORKDIR/terraform.tfvars."
  else
    validate_connection
  fi
  mkdir -p "$WORKDIR"; chmod 700 "$WORKDIR"
  preflight
  if [[ "$save_tfvars" -eq 1 ]]; then write_tfvars; fi
  fetch_module
  write_events
  if [[ -f "$WORKDIR/$EVENTS_FILE" ]] && ! grep -q '^variable "gcp_events_binding_id"' "$WORKDIR/variables.tf"; then
    die "This Terraform release does not support automatic ingestion. Use a newer release."
  fi
  private_files
  tf_init
  step "Plan: what will be created"
  PLAN_FILE="$WORKDIR/tfplan"
  rm -f -- "$PLAN_FILE"
  (cd "$WORKDIR" && terraform plan -input=false -out=tfplan)
  if [[ "$CMD" == "plan" ]]; then
    info; info "This was only a plan. Nothing was created. Run the same command with 'apply' to continue."
    return 0
  fi
  info
  if ! confirm "Create these resources in project $PROJECT_ID?"; then
    info "Cancelled. Nothing was changed."
    return 0
  fi
  step "Applying"
  (cd "$WORKDIR" && terraform apply -input=false tfplan)
  if [[ -n "$USED_TAG" ]]; then printf '%s\n' "$USED_TAG" > "$WORKDIR/$MODULE_RECORD"; fi
  step "Done"
  (cd "$WORKDIR" && terraform output connection_details)
  info
  if [[ -f "$WORKDIR/$EVENTS_FILE" ]]; then
    info "Automatic ingestion is set up. This run wrote a small delivery-check file under the export prefix,"
    info "so Atomity should show 'Pub/Sub delivery confirmed' within a few minutes."
    info "Back in Atomity, choose Validate connection."
  else
    info "Back in Atomity, enter these values and choose Validate connection."
    info "To turn on automatic ingestion, register it in Atomity and run the command it shows."
  fi
  info "The first daily export runs within 24 hours. The history export runs now and can take a few minutes."
  info "To remove Atomity's access later, run this script again with 'remove'."
}

no_state_help() {
  printf '%s\n' \
    "Error: No Terraform state found in $WORKDIR." \
    "This script can only remove what it created itself, and that record is gone." \
    "To remove Atomity's access by hand:" \
    "  1. IAM: remove the roles of Atomity's service account from the project (or organization)" \
    "     and from the export bucket. Atomity's access stops immediately." \
    "  2. BigQuery, Scheduled queries: delete 'Atomity FOCUS export to <bucket>'." \
    "  3. IAM, Service accounts: delete atomity-export-* (and atomity-push-*, if present)." \
    "  4. Pub/Sub: delete the atomity-billing-* topics and subscriptions, if present." >&2
  exit 1
}

do_remove() {
  if [[ ! -f "$WORKDIR/terraform.tfstate" || ! -f "$WORKDIR/terraform.tfvars" ]]; then no_state_help; fi
  PROJECT_ID=$(tfvar project_id)
  [[ -n "$PROJECT_ID" ]] || die "Could not read project_id from $WORKDIR/terraform.tfvars."
  preflight
  fetch_module
  private_files
  tf_init
  # Keep the export bucket and its files: take the bucket out of Terraform's
  # records for this run. The saved copy is put back if you cancel.
  if (cd "$WORKDIR" && terraform state list) | grep -qxF "$BUCKET_ADDRESS"; then
    STATE_BACKUP="$WORKDIR/.tfstate.before-remove"
    cp -p -- "$WORKDIR/terraform.tfstate" "$STATE_BACKUP"
    (cd "$WORKDIR" && terraform state rm -no-color "$BUCKET_ADDRESS" >/dev/null)
  fi
  step "Plan: what will be removed"
  PLAN_FILE="$WORKDIR/tfplan"
  rm -f -- "$PLAN_FILE"
  (cd "$WORKDIR" && terraform plan -destroy -input=false -out=tfplan)
  info
  if ! confirm "Remove Atomity's access from project $PROJECT_ID?"; then
    info "Cancelled. Nothing was changed."
    return 0
  fi
  # From here on the bucket stays out of the records, also if the removal fails.
  if [[ -n "$STATE_BACKUP" ]]; then rm -f -- "$STATE_BACKUP"; STATE_BACKUP=""; fi
  step "Removing"
  (cd "$WORKDIR" && terraform apply -input=false tfplan)
  step "Done"
  info "Atomity's roles, the daily export, its service account and any automatic ingestion resources are removed."
  info "Your export bucket and its files were not touched. Delete them yourself if you want them gone."
  info "The FOCUS billing export stays enabled until you turn it off in Billing export."
  if [[ -n "$WORKDIR" && "$WORKDIR" != "/" && "$WORKDIR" != "$HOME" ]]; then
    rm -rf -- "$WORKDIR"
  fi
}

main() {
  load_pins
  parse_args "$@"
  if [[ -n "$MODULE_DIR" && -n "$MODULE_TAG" ]]; then die "Use either --module-dir or --module-tag, not both."; fi
  # The working directory is wiped of *.tf files on every run and deleted by
  # remove, so it must never be the home directory or the root.
  if [[ -z "$WORKDIR" || "$WORKDIR" == "/" || "$WORKDIR" == "$HOME" || "$WORKDIR" == "$HOME/" ]]; then
    die "Refusing to use '$WORKDIR' as the working directory."
  fi
  case "$CMD" in
    apply|plan) do_apply ;;
    remove)     do_remove ;;
  esac
}

main "$@"
