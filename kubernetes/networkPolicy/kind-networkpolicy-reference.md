# Kubernetes NetworkPolicy on Kind — Practical Reference

A reusable guide for practising Kubernetes NetworkPolicies locally with **Kind + Calico**, using the Docker Example Voting App as the example workload.

> **Scope:** Kind only. EKS-specific setup is intentionally excluded.
>
> **Lab assumptions used in the examples:** namespace `vote-app`; application labels `app=vote`, `app=redis`, `app=worker`, `app=postgres`, and `app=result`; Services named `redis` and `db`. Change selectors and names to match your actual manifests. Kubernetes label matching is exact.

---

## 1. What NetworkPolicy does

A Kubernetes `NetworkPolicy` defines which connections are allowed to or from selected Pods. It is a **Layer 3/Layer 4** control: it can match Pods, namespaces, IP ranges, protocols, and ports. Standard NetworkPolicy does not provide FQDN-based rules or application-layer rules such as HTTP paths.

Important concepts:

- **NetworkPolicy is enforced by the CNI plugin**, not by the Kubernetes API server itself. A cluster can accept a NetworkPolicy YAML even when its network plugin does not enforce it.
- Kind's default networking setup does not provide the Calico policy enforcement used in this lab. Install a policy-capable CNI such as Calico.
- By default, Pods are non-isolated: traffic is allowed unless a policy selects them for ingress or egress isolation.
- A policy's `podSelector` selects Pods in the **same namespace as the NetworkPolicy**. An empty selector (`podSelector: {}`) selects every Pod in that namespace.
- Policies are **additive**. The effective allowed traffic is the union of all matching policies. There is no standard NetworkPolicy priority and no explicit `deny` rule.
- For a connection to work, source egress and destination ingress must both permit it when those respective Pods are isolated. Return traffic for an allowed connection is normally permitted automatically.

### Ingress vs egress

- **Ingress**: traffic entering a selected Pod.
- **Egress**: traffic leaving a selected Pod.

Example: `worker -> redis:6379` may require:

1. A worker egress rule allowing TCP/6379 to Redis.
2. A Redis ingress rule allowing TCP/6379 from Worker.

If either side is isolated and does not allow the connection, it will fail.

---

## 2. Create a Kind cluster configured for Calico and NodePort testing

### 2.1 Prerequisites

Have these installed and working:

- Docker Desktop / Docker Engine
- `kind`
- `kubectl`

Check versions and Docker access:

```bash
docker version
kind version
kubectl version --client
```

### 2.2 Create the Kind configuration file

Create `kind-config.yaml`:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4

networking:
  # Do not start Kind's default CNI. Calico will provide Pod networking.
  disableDefaultCNI: true
  # Match the Calico default IP pool used by the manifest in this lab.
  podSubnet: "192.168.0.0/16"

nodes:
  - role: control-plane
    # Map host port 8080 to NodePort 30080 on this Kind node.
    # This is useful for testing a Service from the host machine.
    extraPortMappings:
      - containerPort: 30080
        hostPort: 8080
        listenAddress: "0.0.0.0"
        protocol: TCP
  - role: worker
```

The `containerPort` in `extraPortMappings` must match the Service's `nodePort` (`30080` in this example).

### 2.3 Create the cluster

```bash
kind create cluster --name vote-lab --config kind-config.yaml
kubectl cluster-info --context kind-vote-lab
kubectl get nodes -o wide
```

Because the default CNI is disabled, Pods will not become fully network-ready until Calico is installed. This is expected at this point.

### 2.4 Install Calico

The following manifest version worked in this lab:

```bash
kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/calico.yaml
```

This is the **known-working version from this lab**, not a claim that it is the newest release or that it is suitable for every cluster version.

Wait for the nodes and Calico components:

```bash
kubectl get nodes
kubectl get pods -A -o wide
kubectl get pods -n calico-system
```

You can also wait for the Calico namespace's Pods to become Ready:

```bash
kubectl wait --for=condition=Ready pods --all -n calico-system --timeout=300s
```

Depending on the manifest, Calico components may appear in more than one namespace. Inspect all namespaces with `kubectl get pods -A` if needed.

### 2.5 Verify the cluster before deploying the app

```bash
kubectl get nodes
kubectl get pods -A
kubectl get nodes --show-labels
```

Make sure:

- All Kind nodes are `Ready`.
- Calico components are running and Ready.
- Your application Pods can start and communicate before you introduce NetworkPolicies.

If the cluster already exists without the required `extraPortMappings`, editing `kind-config.yaml` does **not** add Docker port mappings to existing Kind node containers. Recreate the cluster with the desired configuration, or use an exposure path that already exists.

> **Caution:** `kind delete cluster --name vote-lab` deletes that entire local cluster and its workloads. Export anything you need first.

---

## 3. Deploy the Voting App and verify labels

Create the namespace if it does not already exist:

```bash
kubectl create namespace vote-app
```

Deploy the application using your existing manifests, then inspect Pods, Services, and labels:

```bash
kubectl get pods -n vote-app --show-labels
kubectl get svc -n vote-app
kubectl get deployments -n vote-app
```

The examples in this guide expect labels similar to:

| Component | Example Pod label | Service / port used in examples |
|---|---|---|
| Vote | `app=vote` | Vote web port; commonly TCP/80 inside the cluster, depending on the container and Service |
| Redis | `app=redis` | `redis`, TCP/6379 |
| Worker | `app=worker` | Usually a background worker; normally does not need inbound traffic |
| PostgreSQL | `app=postgres` | `db`, TCP/5432 |
| Result | `app=result` | Result web port; commonly TCP/80 inside the cluster, depending on the Service |

**Do not assume these labels match your manifests.** Check the actual labels and update each policy selector accordingly.

Useful commands:

```bash
kubectl get pods -n vote-app --show-labels
kubectl get pods -n vote-app -l app=worker
kubectl get pods -n vote-app -l app=redis
kubectl describe pod -n vote-app <pod-name>
```

---

## 4. A recommended default-deny baseline

A common security starting point is to isolate every Pod in the application namespace for both ingress and egress, then add only the required communication paths.

Create `00-default-deny.yaml`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: vote-app
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
  ingress: []
  egress: []
```

Apply and inspect it:

```bash
kubectl apply -f 00-default-deny.yaml
kubectl get networkpolicy -n vote-app
kubectl describe networkpolicy default-deny-all -n vote-app
```

This selects every Pod in `vote-app` and allows no new ingress or egress connections, except traffic permitted by other matching policies and normal handling of return traffic for established allowed connections.

**Expect DNS lookups and application connectivity to fail** until you add the required egress and ingress policies.

---

## 5. Voting App example: Redis and Worker policies

This section shows the core communication paths:

- Vote -> Redis on TCP/6379
- Worker -> Redis on TCP/6379
- Worker -> PostgreSQL on TCP/5432
- Result -> PostgreSQL on TCP/5432

### 5.1 Allow Redis ingress from Vote and Worker

Create `10-redis-ingress.yaml`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-redis-from-vote-and-worker
  namespace: vote-app
spec:
  podSelector:
    matchLabels:
      app: redis
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: vote
        - podSelector:
            matchLabels:
              app: worker
      ports:
        - protocol: TCP
          port: 6379
```

The two entries under `from` are OR conditions: traffic from a Pod labelled `app=vote` **or** `app=worker` is allowed on TCP/6379. Because each peer uses only `podSelector`, it matches Pods in the same namespace (`vote-app`).

### 5.2 Allow Worker egress to Redis and PostgreSQL, plus DNS

Create `11-worker-egress.yaml`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-worker-to-redis-db-and-dns
  namespace: vote-app
spec:
  podSelector:
    matchLabels:
      app: worker
  policyTypes:
    - Egress
  egress:
    # Worker -> Redis
    - to:
        - podSelector:
            matchLabels:
              app: redis
      ports:
        - protocol: TCP
          port: 6379

    # Worker -> PostgreSQL
    - to:
        - podSelector:
            matchLabels:
              app: postgres
      ports:
        - protocol: TCP
          port: 5432

    # Worker -> CoreDNS (DNS queries)
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
```

The `namespaceSelector` and `podSelector` in the **same peer item** are combined with AND: the destination must be a Pod labelled `k8s-app=kube-dns` in the `kube-system` namespace.

The CoreDNS label shown is common in Kubernetes clusters. Verify it in your Kind cluster before relying on it:

```bash
kubectl get pods -n kube-system --show-labels
```

If the DNS Pods have a different label, change the selector. DNS is normally UDP/53, but TCP/53 should also be allowed for cases where DNS uses TCP.

### 5.3 Allow PostgreSQL ingress from Worker and Result

Create `12-db-ingress.yaml`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-db-from-worker-and-result
  namespace: vote-app
spec:
  podSelector:
    matchLabels:
      app: postgres
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: worker
        - podSelector:
            matchLabels:
              app: result
      ports:
        - protocol: TCP
          port: 5432
```

### 5.4 Allow Vote egress to Redis and DNS

Create `13-vote-egress.yaml`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-vote-to-redis-and-dns
  namespace: vote-app
spec:
  podSelector:
    matchLabels:
      app: vote
  policyTypes:
    - Egress
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: redis
      ports:
        - protocol: TCP
          port: 6379
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
```

### 5.5 Apply the policies

```bash
kubectl apply -f 00-default-deny.yaml
kubectl apply -f 10-redis-ingress.yaml
kubectl apply -f 11-worker-egress.yaml
kubectl apply -f 12-db-ingress.yaml
kubectl apply -f 13-vote-egress.yaml

kubectl get networkpolicy -n vote-app
```

You can also apply a directory of YAML files:

```bash
kubectl apply -f ./network-policies/
```

### 5.6 What should be allowed after these examples?

| Source | Destination | Expected | Why |
|---|---|---:|---|
| Vote | Redis TCP/6379 | Allow | Vote egress + Redis ingress |
| Worker | Redis TCP/6379 | Allow | Worker egress + Redis ingress |
| Worker | PostgreSQL TCP/5432 | Allow | Worker egress + DB ingress |
| Result | PostgreSQL TCP/5432 | **Not yet allowed** | DB ingress allows Result, but Result egress is not allowed by the default-deny baseline |
| Vote | PostgreSQL TCP/5432 | Block | No matching egress/ingress allowance |
| Result | Redis TCP/6379 | Block | No matching egress/ingress allowance |
| PostgreSQL | Redis TCP/6379 | Block | No matching egress/ingress allowance |

To permit Result -> PostgreSQL, add a Result egress policy similar to the Worker policy, allowing TCP/5432 to `app=postgres`, and allow DNS if Result resolves the database by Service name.

A Worker usually runs as a background process and does not need inbound connections. Do not add Worker ingress permissions unless your actual application requires them.

---

## 6. Common NetworkPolicy syntax patterns

The following are reusable patterns. Put them inside a complete `NetworkPolicy` resource and ensure the policy's `podSelector` selects the intended destination/source Pods.

### 6.1 Block all ingress and egress for selected Pods

This is the default-deny pattern from Section 4:

```yaml
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
  ingress: []
  egress: []
```

- `podSelector: {}` selects all Pods in the policy's namespace.
- `ingress: []` adds no ingress allow rules.
- `egress: []` adds no egress allow rules.
- The policy isolates selected Pods in the directions listed in `policyTypes`.

To default-deny **only ingress**:

```yaml
spec:
  podSelector: {}
  policyTypes:
    - Ingress
  ingress: []
```

To default-deny **only egress**:

```yaml
spec:
  podSelector: {}
  policyTypes:
    - Egress
  egress: []
```

### 6.2 Allow all ingress and all ports to selected Pods

```yaml
spec:
  podSelector:
    matchLabels:
      app: busybox
  policyTypes:
    - Ingress
  ingress:
    - {}
```

`ingress: - {}` means any source and any port/protocol are allowed to the selected Pods for ingress. It is very broad.

### 6.3 Allow all egress and all ports from selected Pods

```yaml
spec:
  podSelector:
    matchLabels:
      app: busybox
  policyTypes:
    - Egress
  egress:
    - {}
```

This allows selected Pods to reach any destination on any port/protocol. It also allows DNS because all egress is allowed.

### 6.4 Allow all ingress from one Pod or group of Pods, all ports

```yaml
spec:
  podSelector:
    matchLabels:
      app: redis
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: worker
```

Because `ports` is omitted, all ports and protocols are allowed from the selected Worker Pods. The peer `podSelector` is scoped to the NetworkPolicy namespace.

### 6.5 Allow all ingress from one namespace, all ports

```yaml
ingress:
  - from:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: monitoring
```

This allows all Pods in the `monitoring` namespace, on all ports, to reach the selected Pods. The namespace must have the matching label. Kubernetes normally sets `kubernetes.io/metadata.name` automatically.

### 6.6 Allow all traffic from a namespace AND a particular Pod label

```yaml
ingress:
  - from:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: monitoring
        podSelector:
          matchLabels:
            app: prometheus
```

When `namespaceSelector` and `podSelector` appear in the **same list item**, they are ANDed: the source must be a Prometheus-labelled Pod in the `monitoring` namespace.

By contrast, two separate entries under `from` are ORed:

```yaml
ingress:
  - from:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: monitoring
      - podSelector:
          matchLabels:
            app: worker
```

This allows traffic from any Pod in the `monitoring` namespace OR a Worker Pod in the policy's own namespace.

### 6.7 Allow traffic from any source, but only on a specific port

```yaml
ingress:
  - ports:
      - protocol: TCP
        port: 8080
```

There is no `from` field, so any source is allowed, but only TCP/8080 is allowed.

### 6.8 Restrict ingress by source IP/CIDR and port

```yaml
ingress:
  - from:
      - ipBlock:
          cidr: 203.0.113.0/24
          except:
            - 203.0.113.128/25
    ports:
      - protocol: TCP
        port: 443
```

This allows TCP/443 from the specified CIDR except the excluded range.

### 6.9 Restrict egress to an IP/CIDR and port

```yaml
egress:
  - to:
      - ipBlock:
          cidr: 198.51.100.10/32
    ports:
      - protocol: TCP
        port: 443
```

This allows egress to that single IPv4 address on TCP/443.

### 6.10 Allow a specific IP range (including all IPs)

For ingress from any IPv4 address, you could write:

```yaml
ingress:
  - from:
      - ipBlock:
          cidr: 0.0.0.0/0
    ports:
      - protocol: TCP
        port: 443
```

For egress to any IPv4 address:

```yaml
egress:
  - to:
      - ipBlock:
          cidr: 0.0.0.0/0
    ports:
      - protocol: TCP
        port: 443
```

Use `::/0` for all IPv6 addresses. When you truly intend to allow every source or destination, omitting `from` or `to` is usually simpler than writing an all-address CIDR. `ipBlock` is most useful when you need to specify or exclude particular IP ranges.

### 6.11 Allow a port range

```yaml
ports:
  - protocol: TCP
    port: 8000
    endPort: 8010
```

This allows TCP ports 8000 through 8010 inclusive. `endPort` must be greater than or equal to `port`; the rule requires a numeric port value. Check support in the Kubernetes / CNI versions used by your cluster.

### 6.12 Allow UDP and TCP DNS

```yaml
egress:
  - to:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: kube-system
        podSelector:
          matchLabels:
            k8s-app: kube-dns
    ports:
      - protocol: UDP
        port: 53
      - protocol: TCP
        port: 53
```

Verify the DNS Pod labels in your cluster. Do not assume every cluster uses the same labels.

---

## 7. Expose a Service from Kind for a host-machine test

Use a NodePort Service and the `extraPortMappings` configured when the Kind cluster was created. Do **not** use `kubectl port-forward` as a NetworkPolicy dataplane test.

Example Service (adjust the selector and target port to the actual workload):

```yaml
apiVersion: v1
kind: Service
metadata:
  name: vote-nodeport
  namespace: vote-app
spec:
  type: NodePort
  selector:
    app: vote
  ports:
    - name: http
      protocol: TCP
      port: 80
      targetPort: 80
      nodePort: 30080
```

Apply and inspect:

```bash
kubectl apply -f vote-nodeport.yaml
kubectl get svc -n vote-app vote-nodeport
```

Test from the host machine:

```bash
curl -i http://localhost:8080
```

The mapping is:

`host localhost:8080 -> Kind node container:30080 -> NodePort Service -> Vote Pod targetPort`

**Important:** NodePort makes the Service reachable through the mapped host port; it does not automatically grant or deny access. NetworkPolicy still needs to allow the relevant traffic. The source address visible to policy enforcement can vary because of Service routing and NAT details. Validate the actual behavior in your Kind setup rather than assuming the original host IP is always what the Pod sees.

To allow external ingress to a selected app Pod on its application port, a broad example is:

```yaml
spec:
  podSelector:
    matchLabels:
      app: vote
  policyTypes:
    - Ingress
  ingress:
    - ports:
        - protocol: TCP
          port: 80
```

Since this rule has no `from`, it allows any source on TCP/80. Use a more restrictive source rule only after confirming which source address / identity the dataplane sees on the NodePort path.

---

## 8. Testing NetworkPolicies

### 8.1 Inspect the policies and selected Pods

```bash
kubectl get networkpolicy -n vote-app
kubectl describe networkpolicy -n vote-app
kubectl get pods -n vote-app --show-labels
kubectl get svc -n vote-app
```

A policy with a selector that matches zero Pods will not protect the Pods you intended. Check spelling and labels carefully.

### 8.2 Use temporary BusyBox probe Pods

Minimal app images often do not include `nc`, `wget`, or `curl`. Instead, create temporary probe Pods that carry the application labels you want to test.

Example: create a probe that has the Worker label:

```bash
kubectl run worker-probe \
  -n vote-app \
  --image=busybox:1.36 \
  --restart=Never \
  --labels='app=worker' \
  --command -- sleep 3600
```

Create a Redis-labelled probe if needed:

```bash
kubectl run redis-probe \
  -n vote-app \
  --image=busybox:1.36 \
  --restart=Never \
  --labels='app=redis' \
  --command -- sleep 3600
```

Wait for them:

```bash
kubectl wait --for=condition=Ready pod/worker-probe -n vote-app --timeout=90s
kubectl wait --for=condition=Ready pod/redis-probe -n vote-app --timeout=90s
```

Test TCP connectivity from the Worker-labelled probe to Redis:

```bash
kubectl exec -n vote-app worker-probe -- nc -z -w 2 redis 6379
```

Test Worker -> PostgreSQL:

```bash
kubectl exec -n vote-app worker-probe -- nc -z -w 2 db 5432
```

A successful `nc -z` usually exits with status `0`; a blocked or unreachable connection times out or returns a non-zero status. Confirm the target Service names and ports with `kubectl get svc -n vote-app`.

Clean up:

```bash
kubectl delete pod -n vote-app worker-probe redis-probe
```

### 8.3 Python socket alternative

If a probe image does not contain `nc`, use a Python image or another temporary diagnostic Pod and test a TCP socket. Example command from a Python-based probe:

```bash
python -c "import socket; s=socket.create_connection(('redis',6379),timeout=3); print('CONNECTED'); s.close()"
```

### 8.4 Important caveat about label-based probes

A probe labelled `app=worker` is treated by NetworkPolicy as a Worker Pod for selector matching. This is useful for testing rules, but it does **not** prove that only the real Worker Deployment can use that identity. Any actor allowed to create Pods with that label may be able to imitate it.

In real environments, control who can create or modify Pods and who can assign trusted labels. NetworkPolicy is not a substitute for Kubernetes RBAC or admission controls.

### 8.5 Separate the test types

Keep these tests distinct:

1. **Pod-to-Pod / Service policy tests:** use temporary probes inside the cluster.
2. **Host-to-Service exposure tests:** use NodePort with Kind `extraPortMappings`, or a real ingress route that is configured for the cluster.

A host-to-Service test validates the externally exposed path. A probe-to-Service test validates internal workload communication. Both are useful, but they answer different questions.

---

## 9. Problems encountered in the lab and solutions

### Problem 1: Calico manifest version `v3.31.3` caused `ErrImagePull`

**What happened:** Applying the Calico `v3.31.3` manifest led to Calico Pods reporting image pull errors in this environment.

**What worked in this lab:**

```bash
kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/calico.yaml
```

**Troubleshooting commands:**

```bash
kubectl get pods -A
kubectl describe pod -n calico-system <calico-pod>
kubectl get events -A --sort-by=.lastTimestamp
```

Check the exact image name/tag and event message. `ErrImagePull` can have different causes, so do not assume the version alone is always the cause. The `v3.33.1` manifest is the version that worked in this lab.

### Problem 2: `kubectl port-forward` appeared to bypass NetworkPolicy

**What happened:** A port-forward test could reach a Service / Pod even when the policy was expected to block traffic.

**Why it is not a valid policy test here:** `kubectl port-forward` uses the Kubernetes API server / kubelet streaming path rather than behaving like an ordinary Pod-to-Pod packet path through the CNI dataplane. It can therefore give a false impression of whether Calico policy rules are enforced for normal network traffic.

**Solution:**

- Use temporary Pods to test Pod-to-Pod / Service traffic.
- Use NodePort plus Kind `extraPortMappings` to test traffic from the host machine.
- Do not treat a successful port-forward as proof that the policy allows normal network traffic.

### Problem 3: Application images did not contain `nc` or `wget`

**What happened:** Commands such as `nc` or `wget` were unavailable inside minimal application containers.

**Solution:** Create a temporary BusyBox probe Pod, or use a Python-based probe and a socket connection. Avoid modifying production application images just to add diagnostic utilities.

### Problem 4: Label typo / mismatch (for example `postgress` vs `postgres`)

**What happened:** A selector or test probe used a spelling that did not match the actual application Pod label.

**Solution:** Inspect the actual labels and make all Deployment labels, Service selectors, NetworkPolicy selectors, and probe labels consistent:

```bash
kubectl get pods -n vote-app --show-labels
```

The earlier test harness used `app=postgress` in one place. Treat that as a possible typo, not as the canonical label. The examples in this document use `app=postgres`; change it to match your real manifests.

### Problem 5: Default-deny broke DNS and application name resolution

**What happened:** After enabling egress isolation, Pods could no longer resolve names such as `redis` or `db`.

**Why:** DNS queries are egress traffic to the cluster DNS Pods, normally on UDP/53 and sometimes TCP/53.

**Solution:** Add the DNS egress rule shown in the Worker / Vote examples. Verify the CoreDNS namespace and labels in your cluster before applying the selector.

### Problem 6: A policy existed, but traffic was still allowed

**Possible reasons:**

- The policy's `podSelector` did not match the intended Pods.
- The traffic was allowed by another NetworkPolicy selecting the same Pods (policies are additive).
- The test used `kubectl port-forward` rather than the CNI dataplane.
- The cluster CNI was not enforcing NetworkPolicy.
- The source probe used an allowed application label.

**Solution:** Check Pod labels, all policies in the namespace, Calico health, and the actual test path.

### Problem 7: A connection was blocked even though one side had an allow rule

**Why:** The source Pod's egress and destination Pod's ingress are independent. If both are isolated, both directions must allow the connection.

**Solution:** For each connection, check:

- Is source egress isolated? If yes, is there a matching egress allow rule?
- Is destination ingress isolated? If yes, is there a matching ingress allow rule?
- Is DNS separately allowed if the destination is addressed by a Service name?

---

## 10. Points to remember

1. **Install a policy-capable CNI.** Creating NetworkPolicy objects alone does not guarantee enforcement.
2. **Use `disableDefaultCNI: true` when creating this Kind cluster for the Calico-based lab.** Install Calico before deploying workloads.
3. **The policy namespace matters.** A plain `podSelector` in a policy peer selects Pods in the policy's namespace. Use `namespaceSelector` to select another namespace.
4. **Selectors are exact.** `app=postgres` and `app=postgress` are different labels.
5. **`podSelector: {}` selects all Pods in the policy namespace.** It does not select Pods in every namespace.
6. **Policies are additive.** A second broad allow policy can widen access even if a restrictive policy also exists.
7. **There is no explicit deny rule or policy priority** in standard Kubernetes NetworkPolicy. Implement blocking through isolation plus narrowly scoped allow rules.
8. **Omitting `ports` means all ports/protocols** for the matched peer in that rule. Omitting `from` on ingress means any source; omitting `to` on egress means any destination.
9. **`namespaceSelector` + `podSelector` in one peer item means AND.** Separate peer items in the same `from` / `to` list mean OR.
10. **Default-deny egress usually needs an explicit DNS rule.** Also allow any other dependencies the workload really requires.
11. **A Service is not a security boundary.** `ClusterIP` limits how a Service is exposed, but does not replace Pod-level network controls.
12. **Do not use `kubectl port-forward` to validate Calico NetworkPolicy behavior.** Use actual Pod network traffic or a real NodePort / ingress path.
13. **A label-based probe imitates the selected workload identity.** Protect trusted labels with RBAC and admission controls in a real cluster.
14. **`ipBlock` and external source-IP behavior can be affected by routing and NAT.** Validate the actual path in your environment.
15. **NetworkPolicy is not a replacement for RBAC, Secrets, TLS, IAM, host firewalls, or other security controls.**

---

## 11. Quick troubleshooting checklist

When a connection behaves unexpectedly, work through this order:

```bash
# 1. Check that Pods are running and inspect their labels
kubectl get pods -n vote-app -o wide --show-labels

# 2. Check Services and their ports/selectors
kubectl get svc -n vote-app -o wide
kubectl describe svc -n vote-app redis

# 3. Check all NetworkPolicies in the namespace
kubectl get networkpolicy -n vote-app
kubectl describe networkpolicy -n vote-app

# 4. Check CoreDNS labels and readiness
kubectl get pods -n kube-system --show-labels

# 5. Check Calico components and cluster events
kubectl get pods -A | grep -i calico
kubectl get events -A --sort-by=.lastTimestamp

# 6. Test from a temporary probe Pod using the correct source label
kubectl exec -n vote-app <probe-pod> -- nc -z -w 2 redis 6379
```

Also verify that the Service's `targetPort` matches the listening port in the destination container. A failed connection is not necessarily a NetworkPolicy failure; it can also be caused by an incorrect Service selector, wrong port, unready Pod, or application not listening.

---

## 12. Reference commands

```bash
# Kind cluster
kind get clusters
kind get nodes --name vote-lab
kubectl config get-contexts
kubectl config use-context kind-vote-lab

# Workloads and labels
kubectl get pods -A -o wide --show-labels
kubectl get svc -n vote-app
kubectl get deployments -n vote-app

# Policies
kubectl get netpol -A
kubectl describe netpol -n vote-app
kubectl delete netpol <policy-name> -n vote-app

# Calico / events
kubectl get pods -A | grep -i calico
kubectl get events -A --sort-by=.lastTimestamp

# Temporary probes
kubectl get pods -n vote-app
kubectl delete pod -n vote-app <probe-pod>
```

---

## 13. Suggested lab progression

1. Create the Kind cluster with Calico and verify all nodes / CNI Pods are Ready.
2. Deploy the Voting App and record the actual Pod labels, Service names, and ports.
3. Test the app without NetworkPolicies to establish a working baseline.
4. Apply default-deny ingress and egress in `vote-app`.
5. Add DNS egress and only the required application paths (Vote -> Redis, Worker -> Redis, Worker -> DB, Result -> DB).
6. Use BusyBox probes to test both expected-allow and expected-block paths.
7. Add a NodePort / Kind host mapping only when you want to test host-to-Service traffic.
8. Review the policies for accidental broad rules such as `ingress: - {}` or `egress: - {}`.

**Core principle:** start with default-deny, then allow only the traffic that each component genuinely needs. Test the actual network path, and verify both source egress and destination ingress rules.
