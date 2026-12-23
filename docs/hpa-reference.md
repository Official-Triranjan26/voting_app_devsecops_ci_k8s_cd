# Kubernetes Horizontal Pod Autoscaler (HPA)

## Reference notes: Kind and Amazon EKS

## 1. Why do we need HPA?

Horizontal Pod Autoscaler (HPA) automatically adjusts the number of pod
replicas in a workload based on observed metrics.

For example: - Low traffic: 2 application pods may be enough. - Traffic
increases: CPU usage rises, so HPA can increase the replica count. -
Traffic decreases: HPA can reduce the replica count again, subject to
its scale-down policies.

Without HPA, someone or another automation system would need to change
the replica count manually.

### Horizontal vs. vertical scaling

-   **Horizontal scaling:** add or remove pod replicas.
-   **Vertical scaling:** increase or decrease the CPU/memory allocated
    to an existing container or pod.

HPA performs horizontal scaling. It does not increase worker-node
capacity.

## 2. HPA architecture

A typical CPU/memory resource-metrics path is:

``` text
Application containers
    |
    | Linux cgroups account for resource usage and enforce limits
    v
Container runtime / kernel resource accounting
    |
    v
cAdvisor and kubelet resource-statistics mechanisms
    |
    | kubelet exposes resource metrics at /metrics/resource
    v
Metrics Server (usually in kube-system)
    |
    | periodically scrapes kubelets, typically about every 15 seconds
    | retains the latest metrics in memory
    v
Kubernetes API Server
    |
    | exposes metrics through the aggregated Metrics API:
    | metrics.k8s.io
    v
HPA controller (inside kube-controller-manager)
    |
    | reads metrics and HPA configuration
    | calculates desired replica count
    v
Target workload's scale subresource
    |
    v
Deployment controller
    |
    v
ReplicaSet
    |
    v
Pods are created or removed
```

### What each component does

  -----------------------------------------------------------------------
  Component                           Responsibility
  ----------------------------------- -----------------------------------
  Linux cgroups                       Account for container resource
                                      usage and enforce resource
                                      controls/limits.

  cAdvisor / kubelet resource         Collect or expose container and pod
  collection                          resource statistics. Exact internal
                                      collection details can vary by
                                      Kubernetes version and runtime.

  kubelet                             Runs on each node, manages its
                                      pods, and exposes resource metrics
                                      for Metrics Server.

  Metrics Server                      Scrapes kubelets, keeps recent
                                      metrics in memory, and provides
                                      them to the Kubernetes Metrics API.

  API Server                          Makes the aggregated
                                      `metrics.k8s.io` API available to
                                      clients and controllers.

  HPA controller                      Compares current metrics with
                                      configured targets and calculates
                                      the desired replica count.

  Deployment / ReplicaSet             Reconcile the desired replica count
                                      by creating or deleting pods.
  -----------------------------------------------------------------------

**Important:** cAdvisor is not necessarily a separate process or a
mandatory standalone hop in every Kubernetes runtime/version. The key
interface used by Metrics Server is the kubelet resource metrics
endpoint, commonly `/metrics/resource`.

Metrics Server is not Prometheus: it is intended to provide recent
resource metrics for autoscaling and commands such as `kubectl top`, not
long-term monitoring or historical dashboards.

## 3. How HPA works

1.  Containers run and consume CPU/memory.
2.  Linux resource accounting tracks their usage.
3.  Each node's kubelet exposes resource metrics.
4.  Metrics Server periodically scrapes kubelets and keeps the latest
    measurements.
5.  The API Server exposes these metrics through `metrics.k8s.io`.
6.  The HPA controller periodically reads the HPA object, target
    workload and relevant metrics.
7.  HPA calculates the desired replica count and updates the target's
    `scale` subresource.
8.  The Deployment controller and ReplicaSet create or remove pods to
    match the desired count.
9.  The process repeats continuously.

The HPA controller's default sync period is typically 15 seconds.
Metrics collection and scaling are not instantaneous; readiness, missing
metrics, policies and stabilization can affect the result.

### Basic replica calculation

For a resource metric such as CPU utilization:

``` text
desired replicas =
  ceil(current replicas × current metric / target metric)
```

Example: - Current replicas: 2 - Average CPU utilization: 90% - Target
CPU utilization: 50%

``` text
ceil(2 × 90 / 50) = ceil(3.6) = 4 replicas
```

This is the basic calculation. The final recommendation is constrained
by min/max replicas and can be affected by missing metrics,
not-yet-ready pods, scaling policies and stabilization windows.

### CPU utilization is based on CPU requests

Suppose a container has:

``` yaml
resources:
  requests:
    cpu: 100m
  limits:
    cpu: 500m
```

If it uses 80m CPU:

``` text
CPU utilization = (80m / 100m) × 100 = 80%
```

If the HPA target is 50%, the pod is above target.

**CPU requests are important:** utilization targets are calculated
relative to resource requests. If relevant containers do not have CPU
requests configured, CPU utilization may be unavailable for HPA
calculations.

### Minimum and maximum replicas

-   `minReplicas`: lowest replica count HPA may maintain.
-   `maxReplicas`: highest replica count HPA may request.
-   HPA will not scale outside these configured bounds.

### Multiple metrics

If HPA uses more than one metric, Kubernetes calculates a replica
recommendation for each metric and generally uses the largest
recommendation, subject to the configured limits and metric
availability.

## 4. Prerequisites and points to note

Before creating a CPU-based HPA:

-   Metrics Server must be running and its API must be available.
-   The target Deployment must have CPU `requests` configured for its
    containers.
-   The target workload must be scalable (for example, a Deployment).
-   Set sensible `minReplicas` and `maxReplicas`.
-   Ensure the cluster has enough capacity to schedule additional pods.
-   Use readiness and liveness probes appropriately.
-   Avoid setting a fixed `spec.replicas` in a GitOps/Deployment
    manifest that repeatedly overwrites the replica count managed by
    HPA. Once HPA owns scaling, omit `replicas` from the applied
    workload manifest or configure your deployment tooling to avoid
    fighting HPA.
-   HPA scales pods, not worker nodes.
-   Metrics Server is not a replacement for Prometheus/Grafana.
-   Memory-based HPA can be less useful for applications that retain
    memory and do not release it under lower load.
-   For production, choose requests and targets based on observed
    workload behaviour, not arbitrary example values.

### HPA versus node autoscaling

-   **HPA:** changes the number of application pods.
-   **Cluster Autoscaler / Karpenter:** can add or remove worker nodes
    when capacity is insufficient or no longer needed.

If HPA requests more pods than the existing nodes can accommodate, some
pods may remain `Pending` until capacity becomes available. HPA does not
itself provision nodes.

## 5. Configure HPA in a local Kind cluster

This lab uses NGINX so HPA can be tested independently before applying
it to an application.

### Step 1: Check the Kind cluster

``` bash
kubectl config current-context
kubectl get nodes
```

### Step 2: Install Metrics Server

``` bash
kubectl apply -f \
  https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
```

Wait for it:

``` bash
kubectl rollout status deployment/metrics-server -n kube-system
kubectl get pods -n kube-system
```

### Step 3: Handle the common Kind kubelet certificate issue

In some local Kind setups, Metrics Server cannot validate the kubelet
serving certificate. For a disposable local learning cluster only, you
can add:

``` bash
kubectl patch deployment metrics-server \
  -n kube-system \
  --type=json \
  -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
```

Then wait for the rollout:

``` bash
kubectl rollout status deployment/metrics-server -n kube-system
```

This disables kubelet certificate verification. **Do not use this as a
production EKS configuration.** In EKS, keep verification enabled and
fix certificate, address, or network configuration problems instead.

### Step 4: Verify the Metrics API

``` bash
kubectl get apiservices | grep metrics
kubectl top nodes
kubectl top pods -A
```

The APIService for `v1beta1.metrics.k8s.io` should show `True`. Do not
proceed until `kubectl top` works.

### Step 5: Create an NGINX Deployment

Save as `nginx-deployment.yaml`:

``` yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nginx
spec:
  replicas: 2
  selector:
    matchLabels:
      app: nginx
  template:
    metadata:
      labels:
        app: nginx
    spec:
      containers:
        - name: nginx
          image: nginx:1.27
          ports:
            - containerPort: 80
          resources:
            requests:
              cpu: 100m
              memory: 64Mi
            limits:
              cpu: 500m
              memory: 128Mi
```

Apply and check:

``` bash
kubectl apply -f nginx-deployment.yaml
kubectl rollout status deployment/nginx
kubectl get pods
```

### Step 6: Expose NGINX inside the cluster

``` bash
kubectl expose deployment nginx --port=80 --target-port=80
```

This creates a ClusterIP Service named `nginx`.

### Step 7: Create the HPA

Save as `nginx-hpa.yaml`:

``` yaml
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: nginx-hpa
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: nginx
  minReplicas: 2
  maxReplicas: 6
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: 50
```

Apply and inspect:

``` bash
kubectl apply -f nginx-hpa.yaml
kubectl get hpa
kubectl describe hpa nginx-hpa
```

### Step 8: Generate load

Run a BusyBox pod that repeatedly sends requests to the NGINX Service:

``` bash
kubectl run load-generator \
  --image=busybox:1.36 \
  --restart=Never \
  -- /bin/sh -c \
  "while true; do wget -q -O- http://nginx; done"
```

Observe HPA and pods in separate terminals:

``` bash
kubectl get hpa nginx-hpa -w
```

``` bash
kubectl get pods -w
```

The load generator may not create enough CPU pressure because NGINX
serves simple requests efficiently. If CPU does not cross the target,
use a more CPU-intensive test workload or increase the load. Do not
assume that request volume alone guarantees high CPU.

### Step 9: Stop the load and observe scale-down

``` bash
kubectl delete pod load-generator
kubectl get hpa nginx-hpa -w
```

Scale-down is subject to the default stabilization window (typically 5
minutes) and other HPA policies. It may not return to the minimum
immediately.

### Step 10: Clean up the lab

``` bash
kubectl delete hpa nginx-hpa
kubectl delete service nginx
kubectl delete deployment nginx
```

Delete the Metrics Server only if you no longer need it for other
workloads:

``` bash
kubectl delete -f \
  https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
```

## 6. Configure HPA in Amazon EKS

The HPA manifest is essentially the same in Kind and EKS. The main
difference is the cluster setup and metrics collection prerequisites.

### Step 1: Connect to EKS

``` bash
aws eks update-kubeconfig \
  --region "$AWS_REGION" \
  --name "$CLUSTER_NAME"

kubectl config current-context
kubectl get nodes
```

### Step 2: Install Metrics Server

Metrics Server is not automatically installed in every EKS cluster.
Install it if it is not already present:

``` bash
kubectl apply -f \
  https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
```

Wait for it:

``` bash
kubectl rollout status deployment/metrics-server -n kube-system
kubectl get pods -n kube-system
```

If your cluster already has Metrics Server (for example, installed as an
EKS add-on), do not install a duplicate. Check the existing installation
first.

### Step 3: Verify metrics

``` bash
kubectl get apiservices | grep metrics
kubectl top nodes
kubectl top pods -A
```

If these commands fail, troubleshoot Metrics Server, kubelet
connectivity, certificates, permissions and API registration before
proceeding.

Do not copy the Kind `--kubelet-insecure-tls` workaround into EKS.

### Step 4: Deploy the application with resource requests

Example container configuration:

``` yaml
resources:
  requests:
    cpu: 100m
    memory: 128Mi
  limits:
    cpu: 500m
    memory: 256Mi
```

The values above are examples only. Measure the application and choose
suitable requests and limits.

### Step 5: Apply the HPA

For example, apply the same `vote-hpa.yaml` used in your project:

``` bash
kubectl apply -f vote-hpa.yaml
kubectl get hpa
kubectl describe hpa vote-hpa
```

Example HPA resource:

``` yaml
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: vote-hpa
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: vote
  minReplicas: 2
  maxReplicas: 5
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: 60
  behavior:
    scaleDown:
      stabilizationWindowSeconds: 120
```

Ensure the Deployment is actually named `vote` and that the HPA and
Deployment are in the same namespace.

Create a separate HPA for `result` if required, with resource requests
and targets appropriate to that workload.

### Step 6: Test scaling

Generate representative application traffic, then observe:

``` bash
kubectl get hpa -w
kubectl get pods -w
kubectl describe hpa vote-hpa
kubectl top pods
```

### Step 7: Understand node capacity

If HPA increases the desired pod count but the nodes lack CPU or memory
capacity, some pods may remain Pending.

For node autoscaling, investigate: - Cluster Autoscaler - Karpenter

These are separate from HPA and are not prerequisites for a basic HPA
lab.

## 7. Applying HPA to the Docker Example Voting App

Suggested starting point:

-   `vote`: stateless web workload; a reasonable HPA candidate.
-   `result`: web workload; a reasonable HPA candidate after checking
    application behaviour.
-   `worker`: evaluate its workload and queue-processing behaviour
    before scaling.
-   `redis` and `postgres`: do not blindly apply the same stateless
    web-tier scaling approach. Stateful services need their own
    availability, storage, replication and scaling design.

For each candidate Deployment:

1.  Add realistic CPU and memory requests.
2.  Observe baseline and load-test resource usage.
3.  Create an independent HPA.
4.  Choose minimum, maximum and target values.
5.  Test scale-up and scale-down.
6.  Verify that additional replicas work correctly with Services and the
    application architecture.

## 8. Common troubleshooting

  -----------------------------------------------------------------------
  Symptom                             Things to check
  ----------------------------------- -----------------------------------
  `kubectl top` fails                 Metrics Server health, APIService
                                      status, kubelet connectivity and
                                      certificates.

  HPA shows `<unknown>`               Metrics unavailable, missing CPU
                                      requests, or pods not yet reporting
                                      usable metrics.

  `FailedGetResourceMetric`           Metrics API or resource metrics
                                      problem.

  HPA does not scale                  CPU may not exceed target; inspect
                                      `kubectl describe hpa` and current
                                      metrics.

  Pods remain Pending                 Insufficient node capacity,
                                      scheduling constraints, affinity or
                                      resource requests.

  Scale-down takes time               Stabilization window and scaling
                                      policies.

  HPA reports missing request         Add CPU requests to relevant
                                      containers.
  -----------------------------------------------------------------------

Useful commands:

``` bash
kubectl get hpa -A
kubectl describe hpa <hpa-name>
kubectl top nodes
kubectl top pods -A
kubectl get apiservices
kubectl get pods -n kube-system
kubectl get events --sort-by=.lastTimestamp
kubectl get deployment <deployment-name> -o yaml
```

## 9. Important follow-up topics

After basic CPU-based HPA works, explore:

1.  Memory-based HPA.
2.  Multiple metrics (CPU and memory).
3.  HPA `behavior`, scale-up policies and scale-down stabilization.
4.  Custom metrics (for example, application request rate).
5.  External metrics (for example, queue length).
6.  Prometheus Adapter or another metrics adapter for custom/external
    metrics.
7.  Cluster Autoscaler or Karpenter for node scaling.
8.  HPA configuration in Helm charts.

## 10. Quick recap

-   HPA automatically changes pod replica counts based on metrics.
-   Linux cgroups account for container resource usage.
-   Kubelet exposes resource metrics from each node.
-   Metrics Server collects recent metrics from kubelets.
-   The API Server exposes them through `metrics.k8s.io`.
-   The HPA controller calculates the desired replica count.
-   HPA updates the target workload's scale subresource.
-   Deployment and ReplicaSet reconcile the pod count.
-   CPU utilization targets depend on CPU requests.
-   HPA scales pods; Cluster Autoscaler/Karpenter scale nodes.
-   The HPA manifest can be reused across Kind and EKS, provided the
    metrics pipeline and workload prerequisites are satisfied.

## Official documentation

-   Kubernetes HPA:
    https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/
-   HPA algorithm details:
    https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/#algorithm-details
-   Resource metrics pipeline:
    https://kubernetes.io/docs/tasks/debug/debug-cluster/resource-metrics-pipeline/
-   Metrics Server: https://github.com/kubernetes-sigs/metrics-server
-   Amazon EKS documentation:
    https://docs.aws.amazon.com/eks/latest/userguide/
