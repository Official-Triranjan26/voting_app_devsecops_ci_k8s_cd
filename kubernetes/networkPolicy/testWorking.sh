# #!/usr/bin/env bash
# set -u
# NS="vote-app"
# REDIS_SVC="redis"
# PG_SVC="postgres"

# check() {
#   local desc="$1" expect="$2" pod="$3" host="$4" port="$5"
#   local out rc
#   out=$(kubectl exec -n "$NS" "$pod" -- sh -c "nc -zv -w 2 $host $port" 2>&1)
#   rc=$?
#   if [[ "$expect" == "ALLOW" && $rc -eq 0 ]]; then
#     echo "PASS  $desc (ALLOWED)"
#   elif [[ "$expect" == "BLOCK" && $rc -ne 0 ]]; then
#     echo "PASS  $desc (BLOCKED)"
#   else
#     echo "FAIL  $desc (expected $expect, rc=$rc): $out"
#   fi
# }

# check "vote -> redis:6379"          ALLOW "deploy/vote-deployment"   "$REDIS_SVC" 6379
# check "worker -> redis:6379"        ALLOW "deploy/worker-deployment" "$REDIS_SVC" 6379
# check "worker -> postgres:5432"     ALLOW "deploy/worker-deployment" "$PG_SVC"    5432
# check "result -> postgres:5432"     ALLOW "deploy/result-deployment" "$PG_SVC"    5432
# check "vote -> postgres:5432"       BLOCK "deploy/vote-deployment"   "$PG_SVC"    5432
# check "result -> redis:6379"        BLOCK "deploy/result-deployment" "$REDIS_SVC" 6379
# check "postgres -> redis:6379"      BLOCK "statefulset/postgress-statefulset" "$REDIS_SVC" 6379
#!/usr/bin/env bash
set -u

NS="vote-app"
REDIS_SVC="redis"
PG_SVC="db"

VOTE_PROBE="np-vote-test"
WORKER_PROBE="np-worker-test"
RESULT_PROBE="np-result-test"
POSTGRES_PROBE="np-postgress-test"

cleanup() {
  kubectl delete pod -n "$NS" \
    "$VOTE_PROBE" "$WORKER_PROBE" "$RESULT_PROBE" "$POSTGRES_PROBE" \
    --ignore-not-found
}

create_probe() {
  local name="$1"
  local app_label="$2"

  kubectl run -n "$NS" "$name" \
    --image=busybox:1.36 \
    --restart=Never \
    --labels="app=$app_label" \
    --command -- sleep 3600 || return 1

  kubectl wait -n "$NS" \
    --for=condition=Ready "pod/$name" \
    --timeout=60s
}

check() {
  local desc="$1" expect="$2" pod="$3" host="$4" port="$5"
  local out rc

  out=$(kubectl exec -n "$NS" "$pod" -- nc -z -w 2 "$host" "$port" 2>&1)
  rc=$?

  if [[ "$expect" == "ALLOW" && "$rc" -eq 0 ]]; then
    echo "PASS  $desc (ALLOWED)"
  elif [[ "$expect" == "BLOCK" && "$rc" -ne 0 ]]; then
    echo "PASS  $desc (BLOCKED)"
  else
    echo "FAIL  $desc (expected $expect, rc=$rc): $out"
  fi
}

trap cleanup EXIT

create_probe "$VOTE_PROBE" "vote" || exit 1
create_probe "$WORKER_PROBE" "worker" || exit 1
create_probe "$RESULT_PROBE" "result" || exit 1
create_probe "$POSTGRES_PROBE" "postgress" || exit 1

REDIS_IP=$(kubectl get service -n "$NS" "$REDIS_SVC" \
  -o jsonpath='{.spec.clusterIP}')

check "vote -> redis:6379"       ALLOW "$VOTE_PROBE"    "$REDIS_SVC" 6379
check "worker -> redis:6379"     ALLOW "$WORKER_PROBE"  "$REDIS_SVC" 6379
check "worker -> db:5432"        ALLOW "$WORKER_PROBE"  "$PG_SVC"    5432
check "result -> db:5432"        ALLOW "$RESULT_PROBE"  "$PG_SVC"    5432
check "vote -> db:5432"          BLOCK "$VOTE_PROBE"    "$PG_SVC"    5432
check "result -> redis:6379"     BLOCK "$RESULT_PROBE"  "$REDIS_SVC" 6379
check "postgress -> redis:6379"  BLOCK "$POSTGRES_PROBE" "$REDIS_IP" 6379