#!/bin/bash
set -euo pipefail

# Usage: aws-sts-bucket.sh create TEMPO_SERVICEACCOUNT
#        aws-sts-bucket.sh delete

if [ -n "${CLUSTER_PROFILE_DIR:-}" ]; then
    # Prow CI: Use AWS credentials from CLUSTER_PROFILE_DIR
    export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
fi
# Otherwise use local AWS CLI credentials (env vars, or the configured profile).
# Temporary credentials (e.g. from 'aws login' or SSO) are fine, Tempo uses the IAM role created below.

export AWS_PAGER=""
AWS_REGION="us-east-2"
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text) || { echo "Failed to get AWS account ID"; exit 1; }
CLUSTER_ID=$(oc get clusterversion version -o jsonpath='{.spec.clusterID}') || { echo "Failed to get cluster ID"; exit 1; }
AWS_NAME_PREFIX="tempo-operator-e2e-${NAMESPACE}-${CLUSTER_ID:0:8}"
BUCKET_NAME="${AWS_NAME_PREFIX}"
ROLE_NAME="${AWS_NAME_PREFIX}"
TEMPO_SERVICEACCOUNT="${2:-}"

echo "AWS resources managed by this script:"
echo "  S3 bucket: ${BUCKET_NAME} (region ${AWS_REGION})"
echo "  IAM role:  ${ROLE_NAME}"
echo

setup() {
    if [ -z "$TEMPO_SERVICEACCOUNT" ]; then
        echo "Usage: $0 create TEMPO_SERVICEACCOUNT"
        exit 1
    fi

    cleanup

    aws s3api create-bucket --bucket "$BUCKET_NAME" --region "$AWS_REGION" --create-bucket-configuration LocationConstraint="$AWS_REGION" \
        || { echo "Failed to create bucket"; exit 1; }
    echo "Bucket $BUCKET_NAME created successfully"

    OIDC_PROVIDER=$(oc get authentication cluster -o jsonpath='{.spec.serviceAccountIssuer}' | sed 's~http[s]*://~~g')
    TRUST_POLICY=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::${AWS_ACCOUNT_ID}:oidc-provider/${OIDC_PROVIDER}"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "${OIDC_PROVIDER}:sub": [
            "system:serviceaccount:${NAMESPACE}:${TEMPO_SERVICEACCOUNT}",
            "system:serviceaccount:${NAMESPACE}:${TEMPO_SERVICEACCOUNT}-query-frontend"
          ]
        }
      }
    }
  ]
}
EOF
)

    ROLE_ARN=$(aws iam create-role --role-name "$ROLE_NAME" --assume-role-policy-document "$TRUST_POLICY" --query Role.Arn --output text) \
        || { echo "Failed to create IAM role"; exit 1; }
    # Minimal permissions required by Tempo, see https://grafana.com/docs/tempo/v2.10.x/configuration/hosted-storage/s3/
    S3_POLICY=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "TempoPermissions",
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:GetObject",
        "s3:ListBucket",
        "s3:DeleteObject",
        "s3:GetObjectTagging",
        "s3:PutObjectTagging"
      ],
      "Resource": ["arn:aws:s3:::${BUCKET_NAME}/*", "arn:aws:s3:::${BUCKET_NAME}"]
    }
  ]
}
EOF
)
    aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name tempo-s3 --policy-document "$S3_POLICY" \
        || { echo "Failed to add policy to IAM role"; exit 1; }
    echo "IAM role $ROLE_NAME created successfully"

    kubectl -n "$NAMESPACE" create secret generic aws-sts \
      --from-literal=bucket="$BUCKET_NAME" \
      --from-literal=region="$AWS_REGION" \
      --from-literal=role_arn="$ROLE_ARN" \
        || { echo "Failed to create secret"; exit 1; }

}

cleanup() {
    if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
        aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name tempo-s3 2>/dev/null || true
        aws iam delete-role --role-name "$ROLE_NAME" || { echo "Failed to remove IAM role"; exit 1; }
        echo "IAM role $ROLE_NAME removed successfully"
    fi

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
    echo "Usage: $0 <create TEMPO_SERVICEACCOUNT|delete>"
    exit 1
    ;;
esac
