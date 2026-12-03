# terraform-eks-setup
Personal EKS lab in Stockholm (`eu-north-1`). Terraform reuses the existing VPC and two public subnets. The cluster uses standard EKS with EC2 Auto Scaling groups that Terraform manages directly. Amazon Linux 2023 runs on a `t3.medium` and Windows Server 2022 Core runs on a `t3.large`, each with the AMI's default root disk. Each group runs one instance in steady state and can surge to two during an instance refresh. EC2 health checks govern the refresh, so check Kubernetes node readiness after a worker upgrade.

## First plan

1. From the repository root, add the read permissions required by the workflow to the existing GitHub OIDC role. The role also uses its existing EC2 and S3 backend permissions.

   ```bash
   aws iam put-role-policy --profile eks-admin \
     --role-name GitHubActions-Terraform-Lab-Role \
     --policy-name Terraform-EKS-Plan-Read \
     --policy-document file://iam/github-actions-plan-read.json
   ```

2. Check that `109.41.177.127/32` still matches your Mac's public IPv4 address. If it changed, update the default of `public_access_cidrs` in `terraform/cluster.tf`. This variable controls both the public EKS endpoint and worker NodePort ingress.
3. Commit the files, including `terraform/.terraform.lock.hcl`, and push to `main`. Open **Actions → Terraform EKS plan** to review the plan. You can also dispatch the workflow manually on `main`. It uses Terraform 1.14.0, GitHub OIDC, and the S3 state key `eks/arushi-eks-cluster/terraform.tfstate` with native S3 locking.
4. Review the plan before running the first apply.

## First apply

From the repository root, scope the existing role to this repository's `main` branch and add its initial provisioning permissions. The trust update replaces the role's trust policy. Use it if this role is dedicated to this lab.

```bash
aws iam update-assume-role-policy --profile eks-admin \
  --role-name GitHubActions-Terraform-Lab-Role \
  --policy-document file://iam/github-actions-trust.json

aws iam put-role-policy --profile eks-admin \
  --role-name GitHubActions-Terraform-Lab-Role \
  --policy-name Terraform-EKS-First-Apply \
  --policy-document file://iam/github-actions-first-apply.json
```

Open **Actions → Terraform EKS first apply → Run workflow**, select `main`, and type `arushi-eks-cluster`. This workflow creates a fresh plan, checks that the plan only adds resources, and applies that saved plan. This starts AWS charges for the cluster and workers. A push to `main` runs the plan workflow. Run future updates or destroy operations through a separately reviewed plan and IAM authorization.

## After an approved apply

Connect from the approved public CIDR. Wait for one Linux and one Windows node to become Ready.

```bash
aws eks update-kubeconfig --profile eks-admin --region eu-north-1 --name arushi-eks-cluster
kubectl --context arn:aws:eks:eu-north-1:788353521849:cluster/arushi-eks-cluster get nodes -L kubernetes.io/os
kubectl get pods -n kube-system -o wide
```

### Argo CD

From the repository root, install the pinned chart with Helm after the Linux node and CoreDNS are ready.

```bash
helm upgrade --install argocd argo-cd \
  --repo https://argoproj.github.io/argo-helm \
  --version 9.4.0 --namespace argocd --create-namespace \
  --values kubernetes/argocd-values.yaml --wait --timeout 10m

aws ec2 describe-instances --profile eks-admin --region eu-north-1 \
  --filters 'Name=tag:Name,Values=arushi-eks-cluster-linux' 'Name=instance-state-name,Values=running' \
  --query 'Reservations[].Instances[].PublicIpAddress' --output text
```

Open `https://<linux-worker-public-ip>:30043`. Argo CD uses a self-signed certificate by default. The public IP can change after worker replacement. Use `argocd admin initial-password -n argocd` to retrieve the initial admin password and change it after signing in.

### Verify workload networking

```bash
kubectl apply -f kubernetes/smoke-test.yaml
kubectl get pods linux-dns-check windows-dns-check -o wide
kubectl logs linux-dns-check
kubectl logs windows-dns-check
```

Both pods should complete and print a DNS answer. When finished, delete them with `kubectl delete -f kubernetes/smoke-test.yaml`.
