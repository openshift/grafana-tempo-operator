#!/bin/bash
set -euo pipefail

# Usage: operator-rolearn.sh setup ROLE_ARN
#        operator-rolearn.sh cleanup
#
# Sets or removes the ROLEARN env var in the Tempo Operator subscription.
# Note: this replaces all env vars configured in the subscription.

ROLE_ARN="${2:-}"

OPERATOR_NAMESPACE=$(oc get pods -A -l control-plane=controller-manager,app.kubernetes.io/name=tempo-operator \
    -o jsonpath='{.items[0].metadata.namespace}')

OPERATOR_SUB=$(oc get subscription -n "$OPERATOR_NAMESPACE" -o jsonpath='{.items[0].metadata.name}')

# Wait until OLM propagated the change to the deployment and the rollout is complete
wait_for_operator() {
    expected="$1"
    for _ in $(seq 60); do
        actual=$(oc get deployment tempo-operator-controller -n "$OPERATOR_NAMESPACE" \
            -o jsonpath='{.spec.template.spec.containers[?(@.name=="manager")].env[?(@.name=="ROLEARN")].value}')
        [ "$actual" = "$expected" ] && break
        sleep 2
    done
    [ "$actual" = "$expected" ] || { echo "Deployment was not updated by OLM"; exit 1; }

    oc rollout status deployment/tempo-operator-controller -n "$OPERATOR_NAMESPACE" --timeout=120s

    # Verify the CSV is still healthy
    OPERATOR_CSV=$(oc get subscription "$OPERATOR_SUB" -n "$OPERATOR_NAMESPACE" -o jsonpath='{.status.installedCSV}')
    oc wait csv "$OPERATOR_CSV" -n "$OPERATOR_NAMESPACE" --for=jsonpath='{.status.phase}'=Succeeded --timeout=120s
}

setup() {
    if [ -z "$ROLE_ARN" ]; then
        echo "Usage: $0 setup ROLE_ARN"
        exit 1
    fi

    oc patch subscription "$OPERATOR_SUB" -n "$OPERATOR_NAMESPACE" --type=merge \
        -p '{"spec": {"config": {"env": [{"name": "ROLEARN", "value": "'"$ROLE_ARN"'"}]}}}'
    wait_for_operator "$ROLE_ARN"
}

cleanup() {
    oc patch subscription "$OPERATOR_SUB" -n "$OPERATOR_NAMESPACE" --type=merge -p '{"spec": {"config": {"env": null}}}'
    wait_for_operator ""
}

case "${1:-}" in
setup) setup ;;
cleanup) cleanup ;;
*)
    echo "Usage: $0 <setup ROLE_ARN|cleanup>"
    exit 1
    ;;
esac
