#!/bin/bash
set -euo pipefail

# Sets or unsets an env var in the Tempo Operator subscription.
# LEADER_ELECTION_RESOURCE_NAME is used because changing it does not affect other tests.
# Note: this replaces all env vars configured in the subscription.

ENV_NAME="LEADER_ELECTION_RESOURCE_NAME"
ENV_VALUE="tempo-operator-leader-operator-config"

OPERATOR_NAMESPACE=$(oc get pods -A -l control-plane=controller-manager,app.kubernetes.io/name=tempo-operator \
    -o jsonpath='{.items[0].metadata.namespace}')

OPERATOR_SUB=$(oc get subscription -n "$OPERATOR_NAMESPACE" -o jsonpath='{.items[0].metadata.name}')

# Wait until OLM propagated the change to the deployment and the rollout is complete
wait_for_operator() {
    expected="$1"
    for _ in $(seq 60); do
        actual=$(oc get deployment tempo-operator-controller -n "$OPERATOR_NAMESPACE" \
            -o jsonpath="{.spec.template.spec.containers[?(@.name==\"manager\")].env[?(@.name==\"$ENV_NAME\")].value}")
        [ "$actual" = "$expected" ] && break
        sleep 2
    done
    [ "$actual" = "$expected" ] || { echo "Deployment was not updated by OLM"; exit 1; }

    oc rollout status deployment/tempo-operator-controller -n "$OPERATOR_NAMESPACE" --timeout=120s
    OPERATOR_CSV=$(oc get subscription "$OPERATOR_SUB" -n "$OPERATOR_NAMESPACE" -o jsonpath='{.status.installedCSV}')
    oc wait csv "$OPERATOR_CSV" -n "$OPERATOR_NAMESPACE" --for=jsonpath='{.status.phase}'=Succeeded --timeout=120s
}

case "${1:-}" in
set)
    oc patch subscription "$OPERATOR_SUB" -n "$OPERATOR_NAMESPACE" --type=merge \
        -p '{"spec": {"config": {"env": [{"name": "'"$ENV_NAME"'", "value": "'"$ENV_VALUE"'"}]}}}'
    wait_for_operator "$ENV_VALUE"
    ;;
unset)
    oc patch subscription "$OPERATOR_SUB" -n "$OPERATOR_NAMESPACE" --type=merge -p '{"spec": {"config": {"env": null}}}'
    wait_for_operator ""
    oc delete lease "$ENV_VALUE" -n "$OPERATOR_NAMESPACE" --ignore-not-found
    ;;
*)
    echo "Usage: $0 <set|unset>"
    exit 1
    ;;
esac
