#!/bin/sh
backup_dir=/backup
backup_date=$(date +%Y%m%d)
backupdate=3

mkdir -p $backup_dir/backup_${backup_date}
if [ -z "$NAMESPACES" ]; then
    NAMESPACES=$(kubectl get ns -o jsonpath={.items[*].metadata.name})
fi

RESOURCETYPES="${RESOURCETYPES:-"ingress deployment ds secret configmap svc pvc sa sts role rolebinding prometheus alertmanager PodDisruptionBudget cj PrometheusRule catalogs tasktemplates pipelines"}"
GLOBALRESOURCES="${GLOBALRESOURCES:-"namespace storageclass clusterrole clusterrolebinding apiservice customresourcedefinition pv"}"

# Start kubernetes state export
for resource in $GLOBALRESOURCES; do
    echo "Exporting resource: ${resource}" >/dev/stderr
    kubectl get -o=json "$resource" | jq --sort-keys \
        'del(
          .items[].metadata.annotations."kubectl.kubernetes.io/last-applied-configuration",
          .items[].metadata.annotations."control-plane.alpha.kubernetes.io/leader",
          .items[].metadata.uid,
          .items[].metadata.selfLink,
          .items[].metadata.resourceVersion,
          .items[].metadata.creationTimestamp,
          .items[].metadata.generation,
          .items[].metadata.managedFields,
          .items[].spec.claimRef.uid
      )' | python3 -c 'import sys, yaml, json; yaml.safe_dump(json.load(sys.stdin), sys.stdout, default_flow_style=False)' > "$backup_dir/backup_${backup_date}/${resource}.yaml"
done


for namespace in $NAMESPACES; do
    [ -d "$backup_dir/backup_${backup_date}/${namespace}" ] || mkdir -p "$backup_dir/backup_${backup_date}/${namespace}"
    for type in $RESOURCETYPES; do
        echo "[${namespace}] Exporting resources: ${type}" >/dev/stderr

        label_selector=""
        if [[ "$type" == 'configmap' && -z "${INCLUDE_TILLER_CONFIGMAPS:-}" ]]; then
            label_selector="-l OWNER!=TILLER"
        fi

        kubectl --namespace="${namespace}" get "$type" $label_selector -o custom-columns=SPACE:.metadata.namespace,KIND:.kind,NAME:.metadata.name --no-headers | while read -r a b name; do
            [ -z $name ] && continue

        # Service account tokens cannot be exported
        if [[ "$type" == 'secret' && $(kubectl get -n "${namespace}" -o jsonpath="{.type}" secret "$name") == "kubernetes.io/service-account-token" ]]; then
            continue
        fi

        kubectl --namespace="${namespace}" get -o=json "$type" "$name" | jq --sort-keys \
        'del(
            .metadata.annotations."control-plane.alpha.kubernetes.io/leader",
            .metadata.annotations."kubectl.kubernetes.io/last-applied-configuration",
            .metadata.creationTimestamp,
            .metadata.generation,
            .metadata.resourceVersion,
            .metadata.selfLink,
            .metadata.uid,
            .spec.clusterIP,
            .spec.clusterIPs,
            .metadata.annotations."pv.kubernetes.io/bind-completed",
            .metadata.managedFields,
            .status
        )' | python3 -c 'import sys, yaml, json; yaml.safe_dump(json.load(sys.stdin), sys.stdout, default_flow_style=False)' > "$backup_dir/backup_${backup_date}/${namespace}/${name}-${type}.yaml"
        done
    done
done
