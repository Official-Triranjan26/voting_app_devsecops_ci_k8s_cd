# Docker Sample Voting App — Kind to Amazon EKS

A short reference for the EKS environment, AWS Load Balancer Controller setup, migration decisions, and issues encountered.

## 1. Goal and architecture

Move the Docker Sample Voting App from a local **Kind** cluster to **standard Amazon EKS** (EKS Auto Mode is disabled).

```text
Internet / Browser
       |
       v
Internet-facing ALB (public subnets, two AZs)
       |
       v
AWS Load Balancer Controller (runs in EKS)
       |
       v
Ingress rules -> Kubernetes Services -> application Pods
                                      (private worker nodes)

Private worker nodes -- outbound traffic --> NAT Gateway --> Internet Gateway
Application images: Amazon ECR
Persistent application data: EBS volumes via EBS CSI Driver (planned)
```

With `alb.ingress.kubernetes.io/target-type: ip`, the ALB target group sends traffic directly to Pod IPs. The Kubernetes Service is still the Ingress backend and is used by the controller to discover the endpoints; traffic does not need to traverse a NodePort.

## 2. VPC and subnet layout

Existing VPC details recorded during setup:

| Resource | CIDR |
|---|---|
| VPC | `10.0.0.0/24` |
| Public subnet — AZ1 | `10.0.0.0/26` |
| Private subnet — AZ1 | `10.0.0.64/26` |
| Private subnet — AZ2 | `10.0.0.128/26` |
| Remaining range | `10.0.0.192/26` |

Recommended final layout is to create the remaining range as a **second public subnet in AZ2**. An internet-facing ALB needs public subnets in at least two Availability Zones. Verify this subnet exists before relying on ALB subnet auto-discovery.

Routing:

- Internet Gateway is attached to the VPC.
- Public route table: VPC local route plus `0.0.0.0/0 -> Internet Gateway`.
- Private route table: VPC local route plus `0.0.0.0/0 -> NAT Gateway`.
- NAT Gateway must be in a public subnet and have an Elastic IP.
- For higher availability, use one NAT Gateway per AZ; one NAT is a lower-cost learning setup but is a single-AZ dependency.

Subnet tags for AWS Load Balancer Controller discovery:

| Subnet type | Tag key | Value |
|---|---|---|
| Public | `kubernetes.io/role/elb` | `1` |
| Private | `kubernetes.io/role/internal-elb` | `1` |

The controller can also use the cluster tag `kubernetes.io/cluster/<cluster-name> = shared` where required by the chosen discovery configuration. Keep enough free IP addresses in the ALB subnets.

## 3. EKS cluster and identities

- Cluster name used in examples: `voting-app-eks`.
- Region used in examples: `ap-south-1` — confirm/change this to the actual region.
- Cluster type: **standard EKS**, not Auto Mode.
- Worker compute: EC2 Managed Node Group in the private subnets.
- One worker node is sufficient for initial learning and Nginx testing; it does not provide worker-node high availability. A second node can be added later.
- Cluster IAM role: used by the EKS control plane.
- Node IAM role: used by EC2 worker nodes. It needs the standard EKS worker-node and ECR pull permissions; Pod Identity Agent support must also be present in the node permissions/policies for the cluster's chosen setup.

### Local `kubectl` access is separate from workload IAM

The AWS identity used by the local AWS CLI is the identity `kubectl` uses to obtain an EKS authentication token. Check it with:

```bash
aws sts get-caller-identity
aws eks update-kubeconfig --name voting-app-eks --region <region>
```

Two permission layers apply:

1. **AWS IAM** allows the caller to invoke AWS APIs (for example, creating add-ons, IAM roles, or Pod Identity associations).
2. **EKS access entries / Kubernetes RBAC** authorize Kubernetes API operations (`kubectl get pods`, `kubectl apply`, etc.).

For a personal learning cluster, grant the correct IAM principal an EKS Access Entry and associate `AmazonEKSClusterAdminPolicy` with cluster scope if full administrative access is intended. Do not assume that attaching `AmazonEKSClusterPolicy` or `AmazonEKSWorkerNodePolicy` to a human IAM user grants Kubernetes admin access; those policies are intended for cluster/node roles.

Useful checks:

```bash
aws eks describe-cluster --name voting-app-eks --region <region> \
  --query 'cluster.accessConfig'
aws eks list-access-entries --cluster-name voting-app-eks --region <region>
kubectl auth can-i --list
```

## 4. AWS Load Balancer Controller — Pod Identity + Helm

The controller watches Kubernetes Ingress resources and creates/manages AWS load balancers, listeners, target groups, and related security-group rules.

### 4.1 Install the EKS Pod Identity Agent add-on

Check whether it is installed:

```bash
aws eks list-addons --cluster-name voting-app-eks --region <region>
```

If missing:

```bash
aws eks create-addon \
  --cluster-name voting-app-eks \
  --addon-name eks-pod-identity-agent \
  --region <region>
```

Verify:

```bash
aws eks describe-addon --cluster-name voting-app-eks \
  --addon-name eks-pod-identity-agent --region <region> \
  --query 'addon.status'
kubectl get pods -n kube-system -l app.kubernetes.io/name=eks-pod-identity-agent
```

### 4.2 Create the controller IAM policy

Download the policy file for the **same AWS Load Balancer Controller release** you plan to install. A versioned example used during this setup was `v3.6.3`; verify the current AWS installation guide/release before a fresh install or upgrade.

```bash
curl -o iam-policy.json \
  https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v3.6.3/docs/install/iam_policy.json

aws iam create-policy \
  --policy-name AWSLoadBalancerControllerIAMPolicy \
  --policy-document file://iam-policy.json
```

If the policy already exists, retrieve its ARN rather than creating a duplicate. Attach this policy to the **controller role**, not the worker-node role.

### 4.3 Create the IAM role for Pod Identity

Create an IAM role such as `AmazonEKSLoadBalancerControllerRole`. Its trust relationship must allow the EKS Pod Identity service principal:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Service": "pods.eks.amazonaws.com" },
    "Action": ["sts:AssumeRole", "sts:TagSession"]
  }]
}
```

Attach `AWSLoadBalancerControllerIAMPolicy` to this role.

### 4.4 Create the Kubernetes ServiceAccount

Create the ServiceAccount in `kube-system` (or confirm it already exists):

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: aws-load-balancer-controller
  namespace: kube-system
```

```bash
kubectl apply -f aws-load-balancer-controller-sa.yaml
```

### 4.5 Create the EKS Pod Identity association

In the EKS console: **Clusters -> voting-app-eks -> Access -> Pod Identity associations -> Create**. Select:

- IAM role: `AmazonEKSLoadBalancerControllerRole`
- Namespace: `kube-system`
- ServiceAccount: `aws-load-balancer-controller`

The association is an EKS-side mapping; it is not stored as an annotation on the ServiceAccount. IRSA's OIDC provider and `eks.amazonaws.com/role-arn` annotation are not needed for this Pod Identity setup.

### 4.6 Install the controller with Helm

```bash
helm repo add eks https://aws.github.io/eks-charts
helm repo update eks

helm install aws-load-balancer-controller \
  eks/aws-load-balancer-controller \
  --namespace kube-system \
  --version <chart-version> \
  --set clusterName=voting-app-eks \
  --set region=<region> \
  --set vpcId=<vpc-id> \
  --set serviceAccount.create=false \
  --set serviceAccount.name=aws-load-balancer-controller
```

Use the chart/controller version compatible with the IAM policy version downloaded above. Earlier commands in this migration walkthrough used `3.6.3`; check the installed version with `helm list -n kube-system` and `helm status aws-load-balancer-controller -n kube-system` rather than assuming it.

Verify:

```bash
kubectl get deployment aws-load-balancer-controller -n kube-system
kubectl get pods -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
kubectl logs -n kube-system deployment/aws-load-balancer-controller --tail=100
```

### Why `eksctl create podidentityassociation` failed

The convenience command attempted to provision supporting AWS resources through a CloudFormation stack. The local IAM user did not have all permissions needed for that provisioning workflow, so the stack creation failed. This was an AWS IAM/CloudFormation provisioning-permissions issue, not proof that Pod Identity itself was broken.

For this setup, the IAM role, Kubernetes ServiceAccount, and EKS Pod Identity association were created separately. This is a valid approach. The principal creating the association needs `eks:CreatePodIdentityAssociation` and `iam:PassRole` for the selected role; creating the IAM role/policy and using CloudFormation/`eksctl` requires additional permissions for those operations.

## 5. Nginx smoke test and ALB Ingress

Deploy a small Nginx Deployment and expose it internally with a `ClusterIP` Service. Example Service:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: nginx-service
spec:
  type: ClusterIP
  selector:
    app: nginx
  ports:
    - name: http
      port: 80
      targetPort: 80
```

Test internally before creating an ALB:

```bash
kubectl port-forward svc/nginx-service 8080:80
curl http://localhost:8080
```

Example Ingress:

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: nginx-ingress
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP":80}]'
    alb.ingress.kubernetes.io/healthcheck-path: /
spec:
  ingressClassName: alb
  rules:
    - http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: nginx-service
                port:
                  number: 80
```

```bash
kubectl apply -f nginx-ingress.yaml
kubectl get ingress -w
```

When the ALB address appears, check **EC2 -> Load Balancers** and the associated target group. The ALB should be internet-facing, use the two public subnets, and show the Nginx Pod IP as a healthy target. Then open `http://<ALB-DNS-name>`.

## 6. Multi-service Ingress issue: backend receives request but returns 404

### What was observed

Requests for `/vote` and `/result` reached the respective backend Pods (`gunicorn` for Vote and Express for Result). The ALB, target groups, security groups, and Pod Identity path were therefore functioning sufficiently to deliver the requests. The `404` came from application routing: ALB forwarded the original path (`/vote` or `/result`), while the applications expected `/` or routes that did not include those prefixes.

### Why it happened

Ingress path matching selects a backend; it does not inherently mean that the matched prefix is removed before forwarding. The backend receives the request path unless a rewrite is configured or the application handles that prefix.

### Solutions

Choose one approach:

1. **Application-side routing (simple and portable):** configure Vote to serve `/vote` and Result to serve `/result` (and any nested routes/assets under those prefixes).
2. **ALB URL rewrite transform:** supported by current AWS Load Balancer Controller versions. Add a per-Service transform annotation to remove the prefix before forwarding. Confirm the deployed controller version supports URL rewrite transforms and follow its documentation.

Example for services named `vote-service` and `result-service`:

```yaml
metadata:
  annotations:
    alb.ingress.kubernetes.io/transforms.vote-service: >
      [{"type":"url-rewrite","urlRewriteConfig":{"rewrites":[{"regex":"^/vote/?(.*)$","replace":"/$1"}]}}]
    alb.ingress.kubernetes.io/transforms.result-service: >
      [{"type":"url-rewrite","urlRewriteConfig":{"rewrites":[{"regex":"^/result/?(.*)$","replace":"/$1"}]}}]
```

Use these annotations on the Ingress that contains the matching backend Services. Ensure the annotation suffix exactly matches each Kubernetes Service name. Test `/vote`, `/vote/`, nested paths, `/result`, and `/result/` after applying the rewrite. If the application generates absolute links or static asset URLs, verify those too; a rewrite of incoming requests does not automatically fix URLs generated in HTML.

## 7. Common checks when something fails

| Symptom | First checks |
|---|---|
| AWS CLI `AccessDenied` | `aws sts get-caller-identity`; inspect IAM permissions for the exact AWS API action |
| `kubectl` says `Forbidden` | EKS Access Entry / associated access policy / Kubernetes RBAC |
| `kubectl` cannot connect | kubeconfig context, API endpoint access, public CIDR allow-list, network reachability |
| Ingress has no ALB address | Controller logs, Pod Identity association, controller role policy, public subnet tags, two-AZ subnet availability |
| ALB exists but target is unhealthy | Target type, Pod readiness, Service selector/endpoints, health-check path/port, security-group rules |
| Backend returns 404 | Check the exact path reaching the container and the application's routes; configure app base paths or an ALB URL rewrite transform |

Useful commands:

```bash
kubectl get nodes
kubectl get pods -A
kubectl get svc -A
kubectl get ingress -A
kubectl describe ingress <ingress-name>
kubectl get endpointslices -A
kubectl logs -n kube-system deployment/aws-load-balancer-controller --tail=100
helm list -n kube-system
```

## 8. Next migration tasks

- [ ] Build/tag/push application images from GHCR (or local builds) to Amazon ECR; update Kubernetes image references.
- [ ] Install the Amazon EBS CSI Driver and give it its own IAM permissions.
- [ ] Replace Kind-only `hostPath`/local PV usage with a `gp3` StorageClass and PVCs backed by EBS. Back up and restore database data if it must be preserved; an existing local PV does not automatically migrate to EBS.
- [ ] Deploy the five Sample Voting App components: Vote, Redis, Worker, PostgreSQL, and Result.
- [ ] Add requests/limits, probes, Secrets, Metrics Server and HPA.
- [ ] Add Helm application charts and Argo CD GitOps after the basic EKS deployment is stable.

## 9. Official references

- [EKS cluster access entries](https://docs.aws.amazon.com/eks/latest/userguide/access-entries.html)
- [EKS Pod Identity association](https://docs.aws.amazon.com/eks/latest/userguide/pod-id-association.html)
- [AWS Load Balancer Controller — EKS installation with Helm](https://docs.aws.amazon.com/eks/latest/userguide/lbc-helm.html)
- [AWS Load Balancer Controller — URL rewrite](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/tasks/url_rewrite/)
- [AWS Load Balancer Controller — Ingress annotations](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/ingress/annotations/)

---

**Reminder:** Replace example region, VPC ID, chart version and resource names with the values actually used in the AWS account. Never commit AWS access keys, secret keys, kubeconfig credentials, or application secrets to this README or source control.
