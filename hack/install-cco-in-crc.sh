#!/bin/bash
# Run the Cloud Credential Operator (CCO) in AWS STS mode on an OpenShift Local (CRC) cluster,
# so that CredentialsRequests with an STS role ARN get provisioned.
#
# Why the workarounds: CRC has the CloudCredential capability disabled (and CVO overrides that
# keep the CCO deployment unmanaged), an empty service account issuer that AWS cannot reach,
# and platform None, which makes CCO start a no-op actuator. CCO only reads the platform at
# startup, so step 6 reports AWS while the CCO pod restarts and then switches back to None.
#
# Usage:
#   ./hack/install-cco-in-crc.sh setup        # steps 1-7; safe to rerun, e.g. after the CCO pod restarted (crc stop/start)
#   ./hack/install-cco-in-crc.sh smoke-test   # step 7 only
#   ./hack/install-cco-in-crc.sh cleanup      # delete the S3 bucket and the IAM OIDC provider created by ccoctl
#
# Settings (not configurable):
#   AWS region   us-east-2 (same as the e2e tests)
#   OIDC bucket  openshift-crc-sts-<first 8 chars of cluster ID>-oidc (and the matching IAM OIDC provider)
#   Work dir     a temporary directory (ccoctl binary and its output), deleted on exit
#
# WARNING: unsupported workarounds, only for throwaway CRC instances. Enabling the CloudCredential
# capability cannot be undone; use `crc delete && crc start` to get a clean cluster.
set -euo pipefail

export AWS_PAGER=""
export AWS_REGION=us-east-2
CRC_SERVER=https://api.crc.testing:6443
CLUSTER_ID=$(oc get clusterversion version -o jsonpath='{.spec.clusterID}') || { echo "Failed to get OpenShift cluster ID"; exit 1; }
AWS_NAME_PREFIX="openshift-crc-sts-${CLUSTER_ID:0:8}"
# ccoctl names the S3 bucket "<name>-oidc" and the IAM OIDC provider after the bucket URL.
OIDC_NAME="${AWS_NAME_PREFIX}"
OIDC_BUCKET="${OIDC_NAME}-oidc"
OIDC_URL="https://${OIDC_BUCKET}.s3.${AWS_REGION}.amazonaws.com"
# Set by make_workdir.
WORKDIR=""
CCOCTL=""
CCO_NS=openshift-cloud-credential-operator

log() { echo -e "\n==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '/^set -euo/q; 2,$s/^# \{0,1\}//p' "$0"; exit 1; }

# Nothing in the work dir is needed after the script exits: ccoctl is copied out of the CCO pod
# again on every run, and the key and ccoctl output are regenerated.
make_workdir() {
  WORKDIR=$(mktemp -d -t cco-setup.XXXXXX)
  CCOCTL="$WORKDIR/ccoctl"
  trap remove_workdir EXIT
}
remove_workdir() { rm -rf "$WORKDIR"; }

check_prereqs() {
  local cmd server
  for cmd in oc aws jq curl base64; do
    command -v "$cmd" >/dev/null || die "$cmd not found in PATH"
  done
  server=$(oc whoami --show-server) && oc whoami >/dev/null || die "oc is not logged in"
  [ "$server" = "$CRC_SERVER" ] || die "oc points at $server, not a CRC cluster (expected $CRC_SERVER)"
  [ "$(oc auth can-i '*' '*' --all-namespaces)" = "yes" ] || die "oc user is not cluster-admin"
  aws sts get-caller-identity >/dev/null || die "aws CLI is not logged in"
  [ "${#OIDC_BUCKET}" -le 63 ] || die "S3 bucket name $OIDC_BUCKET is longer than 63 characters"
}

confirm() {
  local account
  account=$(aws sts get-caller-identity --query Account --output text)
  cat <<EOF
Cluster:     $CRC_SERVER
AWS account: $account
AWS region:  $AWS_REGION

Changes on the cluster:
  - enable the CloudCredential capability (permanent) and remove CRC's CVO overrides for CCO
  - set the service account issuer to ${OIDC_URL}
    (kube-apiserver rollout)
  - set cloudcredential/cluster credentialsMode to Manual
  - temporarily report the platform as AWS to restart CCO (MCP master paused meanwhile)

AWS resources created in account $account (by ccoctl):
  - S3 bucket ${OIDC_BUCKET}, publicly readable through a bucket policy
  - IAM OIDC provider ${OIDC_BUCKET} (audiences: openshift, sts.amazonaws.com)

Remove the AWS resources with: $0 cleanup

EOF
  read -r -p "Continue? [y/N] " answer
  [[ "$answer" =~ ^[yY]$ ]] || die "aborted"
}

# The CCO log line telling which actuator the running pod uses.
cco_actuator() {
  oc logs -n "$CCO_NS" deploy/cloud-credential-operator -c cloud-credential-operator 2>/dev/null \
    | grep -oE 'initializing (AWS|no-op) actuator' | tail -1
}

step1_enable_cco() {
  log "Step 1: enable the CloudCredential capability"
  # Add the capability, and drop CRC's CVO overrides that mark the CCO Deployment and
  # ClusterOperator as unmanaged (otherwise CVO never creates them). Idempotent.
  oc patch clusterversion version --type merge -p "$(oc get clusterversion version -o json | jq -c '{spec: {
    capabilities: {additionalEnabledCapabilities: (.spec.capabilities.additionalEnabledCapabilities // []
      | if index("CloudCredential") then . else . + ["CloudCredential"] end)},
    overrides: [.spec.overrides[]? | select(.name != "cloud-credential-operator" and .name != "cloud-credential")]
  }}')"
  oc wait --for=create clusteroperator/cloud-credential --timeout=15m
  oc wait --for=condition=Available clusteroperator/cloud-credential --timeout=10m
  oc wait --for=create cloudcredential/cluster --timeout=5m
}

step2_get_ccoctl() {
  log "Step 2: get ccoctl"
  # ccoctl ships in the operator image, so copy it out of the running CCO pod.
  local pod
  pod=$(oc get pod -n "$CCO_NS" -l app=cloud-credential-operator -o jsonpath='{.items[0].metadata.name}')
  [ -n "$pod" ] || die "no cloud-credential-operator pod found in $CCO_NS"
  oc cp -n "$CCO_NS" -c cloud-credential-operator "$pod:/usr/bin/ccoctl.rhel9" "$CCOCTL"
  chmod +x "$CCOCTL"
  "$CCOCTL" --help >/dev/null
}

step3_create_identity_provider() {
  log "Step 3: publish the service account signing key as an OIDC provider"
  local cm pubkey="$WORKDIR/serviceaccount-signer.public"
  cm=$(oc get configmap bound-sa-token-signing-certs -n openshift-kube-apiserver -o json)
  [ "$(jq '.data | length' <<<"$cm")" -eq 1 ] \
    || die "more than one signing key found; keys.json must contain all of them, merge it by hand"
  jq -r '.data[]' <<<"$cm" > "$pubkey"

  # Always run ccoctl, it is idempotent: it reuses the bucket and IAM provider if they exist
  # (and are ours), and re-uploads keys.json so it matches this cluster's current signing key.
  echo "creating (or reusing) S3 bucket (public read) and IAM OIDC provider ${OIDC_BUCKET},"
  echo "uploading .well-known/openid-configuration and keys.json"
  "$CCOCTL" aws create-identity-provider --name "$OIDC_NAME" --region "$AWS_REGION" \
    --public-key-file "$pubkey" --output-dir "$WORKDIR/ccoctl-out"

  curl -fsS "$OIDC_URL/.well-known/openid-configuration" >/dev/null \
    || die "$OIDC_URL/.well-known/openid-configuration is not publicly readable (S3 Block Public Access?)"
}

step4_set_issuer() {
  log "Step 4: set the service account issuer"
  if [ "$(oc get authentication.config.openshift.io cluster -o jsonpath='{.spec.serviceAccountIssuer}')" = "$OIDC_URL" ]; then
    echo "already set"
  else
    oc patch authentication.config.openshift.io cluster --type merge -p "{\"spec\":{\"serviceAccountIssuer\":\"$OIDC_URL\"}}"
    echo "waiting for the kube-apiserver rollout to start..."
    oc wait --for=condition=Progressing=True clusteroperator/kube-apiserver --timeout=3m || true
  fi
  echo "waiting for the kube-apiserver rollout to finish (can take 10+ minutes on CRC)..."
  oc wait --for=condition=Progressing=False clusteroperator/kube-apiserver --timeout=30m
  oc wait --for=condition=Available clusteroperator/kube-apiserver --timeout=5m

  # The kube-apiserver's discovery document names the issuer it puts into new tokens.
  local iss
  iss=$(oc get --raw /.well-known/openid-configuration | jq -r .issuer)
  [ "$iss" = "$OIDC_URL" ] || die "kube-apiserver issues tokens for '$iss', expected '$OIDC_URL'"
  echo "new tokens use issuer $iss"
}

step5_set_manual_mode() {
  log "Step 5: set CCO to manual mode"
  oc patch cloudcredential cluster --type merge -p '{"spec":{"credentialsMode":"Manual"}}'
}

step6_start_cco_with_aws_actuator() {
  log "Step 6: start CCO with the AWS actuator"
  if [ "$(cco_actuator)" = "initializing AWS actuator" ]; then
    echo "CCO already runs the AWS actuator"
    return
  fi

  # CCO picks its actuator at startup from the infrastructure platform. Report AWS while it
  # restarts, with MCP master paused so MCO doesn't roll AWS-specific config onto the node.
  local rendered actuator
  rendered=$(oc get mcp master -o jsonpath='{.spec.configuration.name}')
  echo "pausing MCP master (rendered config: $rendered)"
  oc patch mcp master --type merge -p '{"spec":{"paused":true}}'

  restore_platform() {
    echo "switching the platform back to None"
    oc patch infrastructure cluster --subresource=status --type merge -p '{"status":{"platformStatus":{"type":"None","aws":null}}}'

    # Unpause only once MCO has fully processed the switch back. The pool alone is not enough:
    # right after the switch it still shows $rendered because MCO has not rendered the AWS config
    # yet, and that config lands moments later. Applied, it reboots the node into AWS kubelet units
    # that need EC2 metadata, and kubelet never comes back.
    echo "waiting for MCO to re-render from platform None and stay on $rendered for 30s..."
    local stable=0 deadline=$((SECONDS + 600)) platform generation observed templates pool
    while [ "$stable" -lt 3 ]; do
      if [ $SECONDS -ge $deadline ]; then
        echo "ERROR: MCO did not settle on $rendered; MCP master is LEFT PAUSED." >&2
        echo "Unpause once 'oc get mcp master' targets $rendered: oc patch mcp master --type merge -p '{\"spec\":{\"paused\":false}}'" >&2
        return 1
      fi
      sleep 10

      read -r platform generation observed templates <<<"$(oc get controllerconfig machine-config-controller -o jsonpath='{.spec.infra.status.platformStatus.type} {.metadata.generation} {.status.observedGeneration} {.status.conditions[?(@.type=="TemplateControllerCompleted")].status}' || true)"
      pool=$(oc get mcp master -o jsonpath='{.spec.configuration.name}' || true)
      echo "  platform=$platform generation=$observed/$generation templates=$templates pool=$pool"

      if [ "$platform" = None ] &&            # MCO picked up the switch back to None,
         [ "$observed" = "$generation" ] &&   # its template controller processed that change
         [ "$templates" = True ] &&           # and finished rendering,
         [ "$pool" = "$rendered" ]; then      # and the pool is back on the original config
        stable=$((stable + 1))
      else
        stable=0
      fi
    done
    oc patch mcp master --type merge -p '{"spec":{"paused":false}}'
  }
  # This replaces the trap set by make_workdir, so remove the work dir here as well.
  trap 'restore_platform; remove_workdir' EXIT

  oc patch infrastructure cluster --subresource=status --type merge \
    -p "{\"status\":{\"platformStatus\":{\"type\":\"AWS\",\"aws\":{\"region\":\"$AWS_REGION\"}}}}"
  oc delete pod -n "$CCO_NS" -l app=cloud-credential-operator --wait=true
  oc rollout status deployment/cloud-credential-operator -n "$CCO_NS" --timeout=5m
  for _ in {1..18}; do
    actuator=$(cco_actuator) && [ -n "$actuator" ] && break
    sleep 10
  done
  echo "CCO: ${actuator:-no actuator logged after 3 minutes}"

  trap remove_workdir EXIT
  restore_platform
  [ "$actuator" = "initializing AWS actuator" ] || die "CCO did not start the AWS actuator"
}

step7_smoke_test() {
  log "Step 7: smoke-test CCO"
  local ns=cco-smoke
  oc delete namespace "$ns" --ignore-not-found --wait=true
  oc create namespace "$ns"
  oc apply -f - <<EOF
apiVersion: cloudcredential.openshift.io/v1
kind: CredentialsRequest
metadata:
  name: smoke
  namespace: $ns
spec:
  cloudTokenPath: /var/run/secrets/storage/serviceaccount/token
  serviceAccountNames: [smoke]
  secretRef:
    name: smoke-managed-credentials
    namespace: $ns
  providerSpec:
    apiVersion: cloudcredential.openshift.io/v1
    kind: AWSProviderSpec
    stsIAMRoleARN: arn:aws:iam::123456789012:role/smoke
    statementEntries:
    - action: ["s3:GetObject"]
      effect: Allow
      resource: "arn:aws:s3:*:*:*"
EOF
  if ! oc wait credentialsrequest/smoke -n "$ns" --for=jsonpath='{.status.provisioned}'=true --timeout=2m; then
    echo "CCO actuator: $(cco_actuator)" >&2
    oc logs -n "$CCO_NS" deploy/cloud-credential-operator -c cloud-credential-operator --tail=30 >&2
    die "CredentialsRequest was not provisioned"
  fi
  oc get secret smoke-managed-credentials -n "$ns" -o jsonpath='{.data.credentials}' | base64 -d
  echo
  oc delete namespace "$ns" --wait=false
  echo "smoke test passed"
}

cleanup() {
  log "Delete the OIDC bucket and IAM provider"
  step2_get_ccoctl
  echo "deleting S3 bucket (with its contents) and IAM OIDC provider ${OIDC_BUCKET}"
  "$CCOCTL" aws delete --name "$OIDC_NAME" --region "$AWS_REGION"
  echo "The CRC cluster itself cannot be fully reverted; use 'crc delete && crc start' for a clean cluster."
}

case "${1:-}" in
  setup|smoke-test|cleanup) check_prereqs ;;
  *) usage ;;
esac

case "$1" in
  setup)
    confirm
    make_workdir
    step1_enable_cco
    step2_get_ccoctl
    step3_create_identity_provider
    step4_set_issuer
    step5_set_manual_mode
    step6_start_cco_with_aws_actuator
    step7_smoke_test
    log "Done. Cloud Credential Operator is enabled in Manual credentials mode with AWS Security Token Service."
    echo "To delete the AWS resources (S3 bucket and IAM OIDC provider $OIDC_BUCKET), run: $0 cleanup"
    ;;
  smoke-test) step7_smoke_test ;;
  cleanup)
    make_workdir
    cleanup
    ;;
esac
