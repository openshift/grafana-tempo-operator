#!/bin/bash
set -euo pipefail

if [ -n "${CLUSTER_PROFILE_DIR:-}" ]; then
    # Prow CI: Fetch AWS credentials based on CLUSTER_PROFILE_DIR variable
    export AWS_ACCESS_KEY_ID=$(grep "aws_access_key_id=" "${CLUSTER_PROFILE_DIR}/.awscred" | cut -d '=' -f2)
    export AWS_SECRET_ACCESS_KEY=$(grep "aws_secret_access_key=" "${CLUSTER_PROFILE_DIR}/.awscred" | cut -d '=' -f2)
elif oc get secret aws-creds -n kube-system >/dev/null 2>&1; then
    # cluster-bot, or any IPI AWS cluster
    export AWS_ACCESS_KEY_ID=$(oc get secret aws-creds -n kube-system -o jsonpath='{.data.aws_access_key_id}' | base64 -d)
    export AWS_SECRET_ACCESS_KEY=$(oc get secret aws-creds -n kube-system -o jsonpath='{.data.aws_secret_access_key}' | base64 -d)
fi

# Tempo needs long-lived keys for this test
if [ -z "${AWS_ACCESS_KEY_ID:-}" ] || [ -z "${AWS_SECRET_ACCESS_KEY:-}" ]; then
    echo "No static AWS access key found (temporary credentials from 'aws login' or SSO are not supported)"
    cat <<'EOF'

To create an IAM user with a static access key, run:
  aws iam create-user --user-name tempo-operator-e2e
  aws iam attach-user-policy --user-name tempo-operator-e2e --policy-arn arn:aws:iam::aws:policy/AmazonS3FullAccess
  aws iam create-access-key --user-name tempo-operator-e2e

Then export AccessKeyId and SecretAccessKey from the create-access-key output:
export AWS_ACCESS_KEY_ID=...
export AWS_SECRET_ACCESS_KEY=...
and re-run the test.
EOF
    exit 1
fi

export AWS_PAGER=""
AWS_REGION="us-east-2"
CLUSTER_ID=$(oc get clusterversion version -o jsonpath='{.spec.clusterID}') || { echo "Failed to get cluster ID"; exit 1; }
AWS_NAME_PREFIX="tempo-operator-e2e-${NAMESPACE}-${CLUSTER_ID:0:8}"
BUCKET_NAME="${AWS_NAME_PREFIX}"

echo "AWS resources managed by this script:"
echo "  S3 bucket: ${BUCKET_NAME} (region ${AWS_REGION})"
echo

setup() {
    cleanup

    aws s3api create-bucket --bucket "$BUCKET_NAME" --region "$AWS_REGION" --create-bucket-configuration LocationConstraint="$AWS_REGION" \
        || { echo "Failed to create bucket"; exit 1; }
    echo "Bucket $BUCKET_NAME created successfully"

    kubectl -n "$NAMESPACE" create secret generic s3-secret \
      --from-literal=bucket="$BUCKET_NAME" \
      --from-literal=endpoint="https://s3.${AWS_REGION}.amazonaws.com" \
      --from-literal=access_key_id="$AWS_ACCESS_KEY_ID" \
      --from-literal=access_key_secret="$AWS_SECRET_ACCESS_KEY" \
        || { echo "Failed to create secret"; exit 1; }
}

cleanup() {
    if aws s3api head-bucket --bucket "$BUCKET_NAME" --region "$AWS_REGION" 2>/dev/null; then
        aws s3 rb "s3://$BUCKET_NAME" --region "$AWS_REGION" --force || { echo "Failed to remove bucket"; exit 1; }
        aws s3api wait bucket-not-exists --bucket "$BUCKET_NAME" --region "$AWS_REGION"
        echo "Bucket $BUCKET_NAME removed successfully"
    fi
}

case "${1:-}" in
create) setup ;;
delete) cleanup ;;
*)
    echo "Usage: $0 <create|delete>"
    exit 1
    ;;
esac
