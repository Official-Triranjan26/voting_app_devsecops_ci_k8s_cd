# Amazon EBS CSI Driver on Amazon EKS

## 1. Why is the EBS CSI Driver needed?

Kubernetes needs a storage integration layer to provision and manage AWS
EBS volumes.

Using node-local storage for persistent application data has
limitations:

-   Data is tied to a particular worker node.
-   A pod scheduled on another node may not be able to access that local
    data.
-   Persistent volumes have to be prepared and managed manually.
-   Storage lifecycle management is less integrated with Kubernetes.

The **Amazon EBS CSI Driver** connects Kubernetes storage management
with Amazon Elastic Block Store (EBS).

It enables Kubernetes to request EBS volumes dynamically through
PersistentVolumeClaims (PVCs), rather than requiring administrators to
create each EBS volume and PersistentVolume (PV) manually.

EBS is **block storage**. It is commonly suitable for workloads such as
PostgreSQL that need persistent storage. EBS volumes are Availability
Zone (AZ)-specific and are generally mounted read-write by one node at a
time (`ReadWriteOnce`).

## 2. Driver architecture --- high-level overview

The EBS CSI Driver has two main parts:

### Controller component

-   Runs as a Kubernetes Deployment, normally in the `kube-system`
    namespace.
-   Handles the control-plane side of storage operations.
-   Works with Kubernetes CSI sidecars to provision, attach, detach, and
    expand volumes.
-   Calls AWS APIs to create and manage EBS volumes.

Typical sidecars include: - **External provisioner:** Detects PVCs that
need dynamic provisioning and asks the driver to create a volume. -
**External attacher:** Coordinates volume attachment to worker nodes. -
**External resizer:** Coordinates supported volume expansion requests.

### Node component

-   Runs as a DaemonSet on eligible worker nodes.
-   Registers the CSI driver with kubelet.
-   Prepares an attached EBS device and makes the filesystem available
    to a pod.
-   Handles node-level mount and unmount operations.

### Other Kubernetes storage resources

-   **StorageClass:** Defines how storage should be provisioned, such as
    EBS volume type and reclaim policy.
-   **PVC:** A workload's request for storage.
-   **PV:** The Kubernetes resource representing the provisioned
    storage.
-   **VolumeAttachment:** Kubernetes resource that represents the
    attachment of a volume to a node.

The driver itself does not store application data. The actual data is
stored on the EBS volume in AWS.

## 3. Dynamic provisioning and use --- end-to-end overview

Suppose a PostgreSQL pod requests a 5 GiB volume.

1.  A user creates a **PVC** requesting 5 GiB and referencing an EBS
    **StorageClass**.
2.  The external provisioner detects the unbound PVC.
3.  The provisioner calls the EBS CSI controller to create a volume.
4.  The controller uses AWS credentials to call the AWS EC2 APIs.
5.  AWS creates the EBS volume and returns its volume ID.
6.  Kubernetes creates a **PV** representing that EBS volume and binds
    it to the PVC.
7.  When a pod uses the PVC, Kubernetes schedules the pod. With
    `WaitForFirstConsumer`, volume provisioning and topology selection
    are coordinated with pod scheduling.
8.  Kubernetes coordinates attachment of the EBS volume to the selected
    EC2 worker node.
9.  The EBS CSI node plugin prepares and mounts the volume on that node.
10. Kubelet makes the mounted volume available inside the container at
    the configured `mountPath`.

The application can now read and write data on the EBS volume.

**Key distinction:** Provisioning creates the EBS volume; attachment
connects it to a worker node; mounting makes its filesystem available to
the pod.

## 4. Configure the EBS CSI Driver on EKS

The following is a practical sequence using the **EKS managed add-on**
and **EKS Pod Identity**.

### Step 1 --- Install the EKS Pod Identity Agent

The Pod Identity Agent is an EKS add-on that enables pods to obtain
credentials for associated IAM roles.

``` bash
aws eks create-addon \
  --cluster-name "$CLUSTER_NAME" \
  --addon-name eks-pod-identity-agent \
  --region "$AWS_REGION"
```

If it is already installed, do not install it again.

### Step 2 --- Create an IAM role for the EBS CSI controller

Create an IAM role with a trust policy that allows EKS Pod Identity to
assume it. The trust relationship uses the service principal:

``` text
pods.eks.amazonaws.com
```

Attach the appropriate AWS-managed EBS CSI permissions policy to the
role. For example:

``` text
AmazonEBSCSIDriverPolicyV2
```

For stricter isolation, evaluate the EKS cluster-scoped EBS CSI policy
and configure it according to the AWS documentation. Add any extra
permissions required by features you use, such as customer-managed KMS
keys or snapshots.

Keep the role ARN available:

``` bash
export EBS_CSI_ROLE_ARN="arn:aws:iam::<account-id>:role/<role-name>"
```

### Step 3 --- Create the Pod Identity association

Associate the IAM role with the EBS CSI controller's Kubernetes service
account:

``` bash
aws eks create-pod-identity-association \
  --cluster-name "$CLUSTER_NAME" \
  --namespace kube-system \
  --service-account ebs-csi-controller-sa \
  --role-arn "$EBS_CSI_ROLE_ARN" \
  --region "$AWS_REGION"
```

**Important:** A Pod Identity association is an EKS-side mapping of
cluster, namespace, service-account name, and IAM role. The Kubernetes
ServiceAccount does not have to exist when the association is created.
The EBS CSI add-on will create/use its service account.

You can also configure the Pod Identity association as part of the
add-on creation/update workflow, where supported by the AWS CLI/API
version you use.

### Step 4 --- Install the EBS CSI Driver add-on

``` bash
aws eks create-addon \
  --cluster-name "$CLUSTER_NAME" \
  --addon-name aws-ebs-csi-driver \
  --region "$AWS_REGION"
```

The EKS managed add-on installs and manages the driver components and
their Kubernetes resources, including the controller, node DaemonSet,
service accounts, and required RBAC resources.

You normally do **not** need to create `ebs-csi-controller-sa`,
ClusterRoles, or ClusterRoleBindings manually when using the managed
add-on.

If the add-on already exists, use `aws eks update-addon` rather than
`create-addon`.

### Step 5 --- Verify the installation

Check the add-on:

``` bash
aws eks describe-addon \
  --cluster-name "$CLUSTER_NAME" \
  --addon-name aws-ebs-csi-driver \
  --region "$AWS_REGION"
```

Check the service account and driver pods:

``` bash
kubectl get sa ebs-csi-controller-sa -n kube-system
kubectl get pods -n kube-system | grep ebs-csi
kubectl get daemonset -n kube-system
kubectl get deployment -n kube-system
```

Check the Pod Identity association:

``` bash
aws eks list-pod-identity-associations \
  --cluster-name "$CLUSTER_NAME" \
  --namespace kube-system \
  --region "$AWS_REGION"
```

### Step 6 --- Create a StorageClass

Example `ebs-gp3-storageclass.yaml`:

``` yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ebs-gp3
provisioner: ebs.csi.aws.com
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
reclaimPolicy: Delete
parameters:
  type: gp3
  encrypted: "true"
```

Apply it:

``` bash
kubectl apply -f ebs-gp3-storageclass.yaml
```

`WaitForFirstConsumer` lets Kubernetes consider the pod's scheduling and
AZ topology before provisioning the EBS volume.

**Data-safety note:** With `reclaimPolicy: Delete`, deleting a PVC can
result in deletion of its dynamically provisioned EBS volume. Use
`Retain` when the volume must be preserved for manual recovery or reuse.

### Step 7 --- Create a PVC and use it in a pod

Example PVC:

``` yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: app-pvc
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ebs-gp3
  resources:
    requests:
      storage: 5Gi
```

A pod or Deployment can reference this claim in its `volumes` section
and mount it into a container using `volumeMounts`.

Apply the PVC and workload, then verify:

``` bash
kubectl get pvc
kubectl get pv
kubectl get pods
kubectl get volumeattachments
```

With `WaitForFirstConsumer`, the PVC may remain `Pending` until a pod
that uses it can be scheduled. This is expected.

## 5. How IAM, RBAC, ServiceAccounts, and EKS Pod Identity work together

These mechanisms secure different parts of the system.

### Kubernetes RBAC --- permissions inside Kubernetes

RBAC controls what the EBS CSI components can do through the Kubernetes
API.

For example, the controller needs permissions to watch PVCs, read
StorageClasses, create PVs, and work with VolumeAttachment resources.

The EKS managed add-on normally installs the required Kubernetes
ServiceAccounts, ClusterRoles, and ClusterRoleBindings.

### ServiceAccount --- Kubernetes workload identity

The controller pod runs using the service account:

``` text
ebs-csi-controller-sa
```

This identifies the controller to Kubernetes and is also the identity
used by EKS Pod Identity to select the associated IAM role.

The application pod does not need to use the CSI controller's service
account.

### IAM --- permissions inside AWS

IAM controls which AWS API operations the controller is allowed to
perform.

The IAM role attached to the EBS CSI controller should grant only the
required EBS permissions, such as creating, attaching, detaching, and
deleting driver-managed volumes.

### EKS Pod Identity Agent --- delivers AWS credentials to pods

The Pod Identity Agent runs on the EKS worker nodes. It works with the
EKS Pod Identity service to provide temporary credentials to eligible
pods.

At a high level:

1.  The controller pod runs with `ebs-csi-controller-sa`.
2.  EKS has a Pod Identity association mapping that service account to
    an IAM role.
3.  The Pod Identity Agent facilitates credential delivery.
4.  The controller obtains temporary AWS credentials for the associated
    IAM role.
5.  The controller uses those credentials to call AWS APIs.

No static AWS access keys need to be stored in Kubernetes Secrets.

### Putting the identities and permissions together

``` text
EBS CSI Controller Pod
        |
        v
Kubernetes ServiceAccount
ebs-csi-controller-sa
        |
        +------------------------------+
        |                              |
        v                              v
Kubernetes RBAC                 EKS Pod Identity
        |                              |
        v                              v
Kubernetes API permissions       IAM Role
                                       |
                                       v
                                  IAM Policy
                                       |
                                       v
                                  AWS EBS APIs
```

In short:

-   **ServiceAccount:** Identifies the controller workload.
-   **RBAC:** Authorizes its Kubernetes API operations.
-   **Pod Identity association:** Maps the service account to an IAM
    role.
-   **Pod Identity Agent:** Facilitates delivery of temporary AWS
    credentials.
-   **IAM role and policy:** Authorize its AWS API operations.

The controller needs both Kubernetes permissions and AWS permissions to
perform its full job. The node plugin performs node-level mounting
operations and normally does not need the controller's EBS-management
IAM role.

## Quick checklist

-   [ ] EKS Pod Identity Agent installed.
-   [ ] IAM role created with the correct Pod Identity trust policy.
-   [ ] Appropriate EBS CSI IAM policy attached to the role.
-   [ ] Pod Identity association created for
    `kube-system/ebs-csi-controller-sa`.
-   [ ] EBS CSI managed add-on installed and healthy.
-   [ ] Controller and node components running.
-   [ ] GP3 StorageClass created.
-   [ ] PVC dynamically provisions and binds to a PV.
-   [ ] Workload mounts the volume successfully.
-   [ ] Data persists after deleting and recreating the pod.

## Official AWS references

-   EBS CSI Driver for EKS:
    https://docs.aws.amazon.com/eks/latest/userguide/ebs-csi.html
-   EKS Pod Identity:
    https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html
-   EKS add-ons:
    https://docs.aws.amazon.com/eks/latest/userguide/eks-add-ons.html
-   Kubernetes persistent volumes:
    https://kubernetes.io/docs/concepts/storage/persistent-volumes/
