# AWS DevOps Engineer Interview — Zen Pharma (EKS + Terraform + GitHub Actions)

**Role level:** 5–6 years experience  
**Source material:** This repository only (`Infra-tf/`, `.github/workflows/terraform.yml`, git history).  
**Format:** 25 questions. Only substantive DevOps engineering challenges are included — basic syntax/capitalization/formatting issues and trivial configuration mistakes have been excluded. Each answer targets a 45–90 second spoken response, with project-specific examples and follow-ups.

---

### Q1. Project architecture — walk me through what this repo builds

**Category:** Project architecture

**Q:** Zen Pharma spans a backend monorepo, a frontend, and this Terraform repo. Walk me through the architecture and how the pieces connect.

**A:** It is a polyglot microservices platform: seven Spring Boot services (api-gateway:8080, auth:8081, drug-catalog:8082, inventory:8083, manufacturing:8084, supplier:8085) plus a Node.js notification service (8086) and a React frontend. This repo provisions the AWS foundation for a single `dev` environment under `Infra-tf/envs/dev`: a VPC with public/private/database subnets, an EKS 1.33 cluster with a managed node group, RDS PostgreSQL 17.9 in private subnets, ten ECR repositories, Secrets Manager secrets under `/pharma/dev/*`, and IAM roles for GitHub Actions OIDC plus IRSA roles for External Secrets Operator (ESO), ArgoCD, and the AWS Load Balancer Controller. Services run on EKS, read DB credentials from Secrets Manager via ESO, and their images go to ECR.

**Project example (`Infra-tf/envs/dev/main.tf`):**

```hcl
module "vpc" { source = "../../modules/vpc" ... }
module "eks"  { source = "../../modules/eks" ... vpc_id = module.vpc.vpc_id ... }
module "rds"  { source = "../../modules/rds" ... db_subnet_group_name = module.vpc.database_subnet_group_name ... }
module "ecr"  { source = "../../modules/ecr" repositories = ["api-gateway","auth-service",...] }
module "iam"  { source = "../../modules/iam" oidc_provider_url = module.eks.cluster_oidc_issuer_url ... }
```

**Follow-ups:** Where does ArgoCD run? (Companion `zen-gitops` repo, not here.) Why one `dev` env directory instead of workspaces? (Blast-radius isolation via per-env state keys.) What would adding `qa` require? (Copy the env dir, change `environment = "qa"`, key the state at `envs/qa/terraform.tfstate`.)

---

### Q2. Terraform module structure and the environment boundary

**Category:** Terraform modules

**Q:** How is the Terraform code organized, and where is the line between a reusable module and the environment that calls it?

**A:** Upstream AWS modules are wrapped under `Infra-tf/modules/` (vpc, eks, rds, ecr, iam, secrets-manager). Each wrapper pins a major version (`terraform-aws-modules/vpc/aws ~> 6.0`, `eks/aws ~> 21.0`, `rds/aws ~> 7.0`) and re-exposes only the inputs this project needs; see `modules/vpc/outputs.tf` as an example of explicit output re-exposure. `Infra-tf/envs/dev/main.tf` instantiates the wrappers with dev-specific values — that is the environment layer. Providers live in `envs/dev/providers.tf`, the S3 backend in `backend.tf`, and runtime secrets (db_password, jwt_secret) are injected as variables from CI.

**Follow-ups:** Why pin `~> 6.0` instead of `latest`? (Accept patches, avoid breaking changes.) Why wrap upstream modules at all? (Standardize versions and trim surface area; cost is re-exporting needed outputs.)

---

### Q3. VPC subnet tags and why EKS depends on them

**Category:** Terraform modules / EKS

**Q:** What networking does the VPC module create, and why do the subnet tags matter for EKS?

**A:** `modules/vpc/main.tf` calls `terraform-aws-modules/vpc/aws ~> 6.0`: VPC `10.0.0.0/16`, two public, two private, two database subnets across `us-east-1a`/`us-east-1b`, one NAT gateway, DNS hostnames/support enabled, and a database subnet group for RDS. The tags are operational requirements for EKS: public subnets get `kubernetes.io/role/elb = "1"`, private subnets get `kubernetes.io/role/internal-elb = "1"` and `kubernetes.io/cluster/pharma-dev-cluster = "owned"`. Without them, node placement and LoadBalancer discovery fail.

**Project example (`modules/vpc/main.tf`):**

```hcl
public_subnet_tags = { "kubernetes.io/role/elb" = "1" }
private_subnet_tags = {
  "kubernetes.io/role/internal-elb" = "1"
  "kubernetes.io/cluster/${var.project}-${var.env}-cluster" = "owned"
}
```

**Follow-ups:** What does the NAT gateway provide? (Private subnets reach ECR/Secrets Manager/EKS API without node public IPs.) Single vs multiple NAT gateways? (Single for dev cost; multi for production across AZs.)

---

### Q4. EKS module, add-ons, and IRSA

**Category:** Terraform modules / EKS / IRSA

**Q:** How is the EKS cluster provisioned, and what does `enable_irsa = true` buy you?

**A:** `modules/eks/main.tf` uses `terraform-aws-modules/eks/aws ~> 21.0`: cluster `pharma-dev-cluster`, Kubernetes 1.33, public and private API endpoints, one managed node group, and add-ons `vpc-cni`, `kube-proxy`, `coredns`, `eks-pod-identity-agent`. `enable_irsa = true` creates the cluster's OIDC identity provider, so Kubernetes service accounts can exchange a projected OIDC token for AWS IAM credentials via `sts:AssumeRoleWithWebIdentity` — ESO, ArgoCD, and the ALB controller assume roles with short-lived tokens instead of long-lived access keys on nodes.

**Follow-ups:** Why both public and private endpoints? (Private for in-VPC traffic; public so CI can reach the API — restrict by CIDR in prod.) What is `eks-pod-identity-agent` vs classic IRSA? (The newer AWS Pod Identity mechanism; this repo uses the classic IRSA trust-policy model.)

---

### Q5. EKS node group instance types and autoscaling sizing

**Category:** EKS

**Q:** The dev env passes `instance_types = ["t3.small"]` to the EKS node group. What is wrong with this, and how should sizing be chosen?

**A:** `t3.small` is not a supported EKS managed-node instance type — AWS rejects it when the node group is created; supported general-purpose options start at `t3.medium` (or Graviton like the module's `c7i-flex.large` default). The min/max/desired values control the autoscaling envelope: desired is the starting size, min protects against scale-in, max caps scale-out. For dev (3 desired, min 1, max 4) this is a cost-safe envelope; for production you would raise min/desired and enable multi-AZ node groups.

**Project example (`Infra-tf/envs/dev/main.tf`):**

```hcl
instance_types = ["t3.small"]
min_size       = 1
max_size       = 4
desired_size   = 3
```

**Follow-ups:** How do you confirm supported types before apply? (AWS EKS supported instance types list, or `aws ec2 describe-instance-types` filtered for EKS.) What is the trade-off of max_size for cost? (Tighter max = less over-provisioning; wider max = more headroom.)

---

### Q6. RDS: write-only password and rotation strategy

**Category:** Terraform modules / security

**Q:** How is RDS provisioned, and how are database passwords handled so they are not stored in Terraform state?

**A:** `modules/rds/main.tf` uses `terraform-aws-modules/rds/aws ~> 7.0`: PostgreSQL 17.9, `db.t3.micro`, 20 GB gp3, single-AZ, database `pharmadb`, user `pharmaadmin`, `storage_encrypted = true`, `publicly_accessible = false`, and port 5432 open only to the EKS node security group. The key control is `manage_master_user_password = false` with `password_wo` (write-only): Terraform sends the password to RDS once and never stores it in state or plan output; rotation is driven by bumping `password_version`. The value still reaches AWS Secrets Manager via `modules/secrets-manager`, which ESO syncs into the cluster.

**Follow-ups:** What forces a new RDS password? (Bumping `password_version`.) What would you change for prod? (`multi_az = true`, `backup_retention_period > 0`, `deletion_protection = true`, `skip_final_snapshot = false`.)

---

### Q7. ECR module: for_each, tag mutability, and lifecycle policy

**Category:** Terraform modules

**Q:** What does the ECR module create and why is the lifecycle policy there?

**A:** `modules/ecr/main.tf` uses `for_each = toset(var.repositories)` over ten names (api-gateway, auth-service, drug-catalog-service, inventory-service, manufacturing-service, notification-service, pharma-ui, supplier-service, qc-service), each with `image_tag_mutability = "MUTABLE"` and `scan_on_push = true`. Each repository also gets a lifecycle policy: keep the 10 most recent images (`imageCountMoreThan`, `countNumber = 10`, action `expire`). Outputs map repository name → `repository_url` for CI.

**Follow-ups:** Why mutable tags when CI tags by SHA? (Mutable lets a promoted image be re-tagged, e.g. `sha-abc1234` → `dev`; the digest stays immutable.) What if a service is removed from the list? (Its ECR repository is destroyed — confirm that is intended.)

---

### Q8. S3 backend design

**Category:** State management / S3 backend

**Q:** How is Terraform state stored, and what does `backend.tf` declare?

**A:** `Infra-tf/envs/dev/backend.tf` configures an S3 backend: bucket `zen-pharma-terraform-state-bhargav`, key `envs/dev/terraform.tfstate`, region `ap-south-1`, `encrypt = true` (S3-managed encryption), `use_lockfile = true` (S3 native locking, no DynamoDB table). One bucket holds state for all environments keyed by path; every developer and CI run reads/writes the same state file through this backend. To consume it, run `terraform init -backend-config=...` or rely on the checked-in backend block.

**Follow-ups:** Why no DynamoDB lock table? (Native lockfile avoids the extra table; DynamoDB is more robust under heavy concurrency.) What is the blast radius of a single state file? (One bad apply can corrupt everything for `dev`; split by environment at scale.)

---

### Q9. Backend vs provider region mismatch — state inaccessible

**Category:** State management / troubleshooting

**Q:** What mismatch exists between the S3 backend and the AWS provider, and what failure does it cause?

**A:** `backend.tf` hardcodes `region = "ap-south-1"`, while `providers.tf` sets the AWS provider to `us-east-1` and CI runs with `AWS_REGION = us-east-1`. The backend signs state requests against `ap-south-1`. If the state bucket actually lives in `us-east-1`, `terraform init`, plan, and apply fail with S3 endpoint/authorization errors (`AuthorizationHeaderMalformed`, 301, or 403) because the request signature was computed for the wrong region. Fix: align `backend.tf` to the bucket's region and run `terraform init -reconfigure`.

**Verification:**

```bash
aws s3api get-bucket-location --bucket zen-pharma-terraform-state-bhargav
```

**Follow-ups:** Can backend region differ from provider region? (Yes if the bucket is genuinely in that region, but it is fragile — best practice is to align.) What does `-reconfigure` do? (Refreshes backend initialization without migrating state; state stays in S3.)

---

### Q10. State locking and stuck locks

**Category:** State management

**Q:** How does state locking work here, and what do you do when a lock is stuck?

**A:** `use_lockfile = true` creates `envs/dev/terraform.tfstate.tflock` in the S3 bucket on every run; concurrent runs block instead of corrupting state. CI reinforces this with a concurrency group `terraform-${{ github.ref }}` and `cancel-in-progress: false`, so in-flight runs are never cancelled mid-apply. When a run crashes, the `.tflock` object remains and blocks the next run; the workflow's "Release state lock on failure" step removes a stale lock via `aws s3 rm s3://<bucket>/envs/dev/terraform.tfstate.tflock || true` on failure or cancellation. Manual resolution requires confirming no apply is active.

**Follow-ups:** Why is deleting a live lock dangerous? (Two concurrent applies → corrupted state file.) What is the DynamoDB alternative? (`dynamodb_table` in the backend block — more robust for high concurrency.)

---

### Q11. Plan artifact handoff from plan job to apply job

**Category:** GitHub Actions CI/CD / troubleshooting

**Q:** How does the workflow carry the plan from the `plan` job to the `apply` job, and where did a path bug bite?

**A:** The `plan` job runs `terraform plan -out=tfplan` and uploads it as artifact `tfplan` (retention 1 day). The `apply` job downloads it with `path: Infra-tf/envs/dev/tfplan`, so the file lands at `Infra-tf/envs/dev/tfplan/tfplan` — apply must target `tfplan/tfplan`. This path was the actual bug: apply originally ran `terraform apply tfplan`, which fails with "could not find plan file tfplan". The design intent is that apply executes exactly the reviewed plan rather than re-planning in the apply job.

**Project example (workflow):**

```yaml
- name: download plan file
  uses: actions/download-artifact@v6
  with:
    name: tfplan
    path: Infra-tf/envs/dev/tfplan
- name: Terraform Apply
  run: terraform apply -auto-approve -no-color tfplan/tfplan
```

**Follow-ups:** Why upload a plan file instead of re-running plan in `apply`? (The applied diff matches the reviewed one.) What is the risk? (If state changed between plan and apply, the saved plan can fail or surprise; consider re-planning immediately before apply in critical paths.)

---

### Q12. GitHub OIDC provider and least-privilege trust policy

**Category:** OIDC / IAM

**Q:** How does Terraform configure GitHub Actions OIDC, and which conditions restrict who can assume the CI role?

**A:** `modules/iam/github-actions-oidc.tf` creates `aws_iam_openid_connect_provider` for `https://token.actions.githubusercontent.com` with `client_id_list = ["sts.amazonaws.com"]`, plus role `pharma-dev-github-actions-role` (`max_session_duration = 3600`). The trust policy allows `sts:AssumeRoleWithWebIdentity` from the provider ARN with `StringEquals` on `aud = sts.amazonaws.com` and `StringLike` on `sub = repo:${github_repo}:ref:refs/heads/main` — only the configured repo's main branch can assume it. The role policy grants `ecr:GetAuthorizationToken` (`*`), ECR push/pull on account repositories, and `eks:DescribeCluster`/`eks:ListClusters`.

**Project example:**

```hcl
condition {
  test     = "StringLike"
  variable = "token.actions.githubusercontent.com:sub"
  values   = ["repo:${var.github_repo}:ref:refs/heads/main"]
}
```

**Follow-ups:** Why `StringLike` for `sub` but `StringEquals` for `aud`? (`sub` can carry wildcards to cover branches/PRs; `aud` is fixed to `sts.amazonaws.com`.) What is missing from the CI role policy? (S3 access to the state bucket — see Q21.)

---

### Q13. OIDC role exists, but CI uses static keys

**Category:** Security / GitHub Actions CI/CD

**Q:** Terraform creates a GitHub OIDC provider and a `github_actions_ci` role, yet the workflow still authenticates with static AWS keys. What is wrong, and how do you fix it?

**A:** `modules/iam/github-actions-oidc.tf` builds the OIDC provider and role explicitly for `role-to-assume` (short-lived tokens, nothing to rotate or store in GitHub Secrets). But `.github/workflows/terraform.yml` calls `aws-actions/configure-aws-credentials` with `aws-access-key-id` / `aws-secret-access-key` from GitHub Secrets (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`) — long-lived credentials that bypass the OIDC role entirely. Fix: remove the static secrets, add `role-to-assume: arn:aws:iam::<account>:role/pharma-dev-github-actions-role` (and a `role-session-name`), and delete the static keys after verifying. Also the role policy needs S3 permissions for the state bucket (see Q21).

**Follow-ups:** Why is OIDC safer? (Tokens are short-lived, max ~1 hour here; no secret to rotate or leak.) What breaks if the role trust `sub` doesn't match? (`AssumeRoleWithWebIdentity` denied.)

---

### Q14. IRSA roles for EKS workloads

**Category:** IRSA / IAM

**Q:** Which IRSA roles does the IAM module create for EKS workloads, and what does each trust condition authorize?

**A:** Three roles in `modules/iam/main.tf`: `eso_role` (`pharma-dev-eso-role`) trusts `system:serviceaccount:external-secrets:external-secrets`; `argocd_role` trusts `system:serviceaccount:argocd:argocd-application-controller`; `alb_controller_role` trusts `system:serviceaccount:kube-system:aws-load-balancer-controller`. All use `sts:AssumeRoleWithWebIdentity`, `Federated` principal = the EKS OIDC provider ARN, `StringEquals` `:aud = sts.amazonaws.com`, and `StringEquals` `:sub = <service-account sub>`. The ESO role policy allows `secretsmanager:GetSecretValue`/`DescribeSecret` on `arn:aws:secretsmanager:*:<account>:secret:/pharma/*`; the ALB controller policy covers EC2/ELB/WAF/Shield calls for ingress.

**Project example (ESO trust):**

```hcl
condition {
  test     = "StringEquals"
  variable = "${replace(var.oidc_provider_url, "https://", "")}:sub"
  values   = ["system:serviceaccount:external-secrets:external-secrets"]
}
principals {
  identifiers = [var.oidc_provider_arn]
  type        = "Federated"
}
```

**Follow-ups:** How does the K8s service account assume the role? (Annotate the service account with `eks.amazonaws.com/role-arn`; the pod's web-identity token is exchanged via STS.) What if `:sub` doesn't match the pod's service account? (AssumeRole fails.)

---

### Q15. External Secrets Operator delivery

**Category:** External Secrets Operator

**Q:** How are application secrets delivered to EKS workloads without the apps calling AWS directly?

**A:** `modules/secrets-manager/main.tf` creates Secrets Manager secrets `/pharma/dev/db-credentials` (JSON: username, password, host) and `/pharma/dev/jwt-secret` (JSON: secret), each with `recovery_window_in_days = 0`. The ESO IRSA role (Q14) grants `secretsmanager:GetSecretValue`/`DescribeSecret` on `arn:aws:secretsmanager:*:<account>:secret:/pharma/*`. In the cluster, ESO's SecretStore assumes that IRSA role; ExternalSecret resources map Secrets Manager keys into Kubernetes secrets, which pods consume as env vars or volumes — no AWS SDK in the app.

**Example (cluster manifests live in the companion `zen-gitops` repo):**

```yaml
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: db-credentials
spec:
  storeRef: { name: pharma-store, kind: ClusterSecretStore }
  data:
    - secretKey: password
      remoteRef: { key: /pharma/dev/db-credentials, property: password }
```

**Follow-ups:** What is the IAM trust precondition? (The ESO service account must match the `:sub` in the trust policy, Q14.) How do you rotate DB passwords? (Update the Secrets Manager secret version; ESO re-syncs into the K8s secret.)

---

### Q16. Secrets flow: sensitive vars, RDS, and Secrets Manager

**Category:** Security

**Q:** How do `db_password` and `jwt_secret` reach RDS and Secrets Manager, and where could they leak?

**A:** Both are `type = string`, `sensitive = true`, no defaults in `envs/dev/variables.tf`; CI injects them via `-var="db_password=${{ secrets.DEV_DB_PASSWORD }}"` and `-var="jwt_secret=${{ secrets.DEV_JWT_SECRET }}"`. RDS receives the password via write-only `password_wo` (never in state). The secrets-manager module writes the values into Secrets Manager secret versions (`jsonencode({username, password, host})` and `jsonencode({secret})`). Controls: artifacts are retained 1 day, secrets are not echoed in logs, state is encrypted at rest (`encrypt = true`), and access is IAM-restricted.

**Follow-ups:** Where else could secrets leak? (Local state, plan JSON/artifact if `sensitive` is missed, CI logs echoing variables.) What is safer for prod? (Customer-managed KMS for state, short-lived OIDC credentials — see Q13.)

---

### Q17. Workflow triggers and environment approval gates

**Category:** GitHub Actions CI/CD

**Q:** When does the Terraform workflow run, and where are the manual gates?

**A:** Triggers: `push` to `main` and `pull_request` to `main` (paths `Infra-tf/envs/dev/**`, `Infra-tf/modules/**`) run the plan job; `workflow_dispatch` offers `action` (plan/apply/destroy) and `confirm_destroy`. The `apply` job needs `plan` and runs on GitHub environment `dev`, which pauses for manual approval before applying — a merge to main plans automatically but applies only after human approval. Destroy additionally requires `action = destroy` and `confirm_destroy = destroy`, plus the same environment approval. After a successful plan, `tfplan` is uploaded (1-day retention) so apply executes the reviewed plan.

**Follow-ups:** Why plan on PRs but apply only on main? (Catch breakage early; production-grade changes get reviewed/approved.) What environment protection rules would you add? (Required reviewers, deployment branch policy.)

---

### Q18. Concurrency and state-conflict prevention

**Category:** GitHub Actions CI/CD / state management

**Q:** How does the workflow prevent concurrent Terraform runs from corrupting shared state?

**A:** `concurrency: group = terraform-${{ github.ref }}` with `cancel-in-progress: false` means only one run per git ref proceeds at a time, and in-flight runs are never cancelled mid-apply (safer for Terraform than killing it). Combined with the S3 native lockfile (`use_lockfile = true`, Q10), double-applys are blocked at both the GitHub layer and the AWS state layer. On failure or cancellation, a step removes a stale `.tflock` so the next run is not blocked.

**Follow-ups:** What if two different PRs touch the same `dev` env? (Different refs → different groups; they could overlap — the S3 lock is the real backstop.) What would you change for a high-frequency team? (`cancel-in-progress: true` for stale PR runs; DynamoDB locking; per-env state files.)

---

### Q19. Security posture summary

**Category:** Security

**Q:** Summarize the security controls in this Terraform setup and what you would harden next.

**A:** Controls in place: `default_tags` (`Project`, `environment`, `managedby`) on every resource; RDS in private subnets, `publicly_accessible = false`, 5432 open only to the EKS node security group, `storage_encrypted = true`; Secrets Manager secrets with `recovery_window_in_days = 0`; `sensitive = true` on `db_password`/`jwt_secret`, injected from GitHub Secrets; ECR `scan_on_push = true` plus a 10-image lifecycle policy; least-privilege IAM (CI role: ECR push + EKS read; ESO role: Get/Describe secrets under `/pharma/*`); OIDC federation for GitHub and EKS IRSA, avoiding long-lived keys where configured. Hardening next: customer-managed KMS for state, S3 Block Public Access on the state bucket, RDS Multi-AZ/backups for prod, `deletion_protection = true`, and completing the move from static keys to OIDC `role-to-assume` (Q13).

**Follow-ups:** What is the risk of `encrypt = true` without a KMS key? (SSE-S3 is AWS-managed; no key audit/rotation.) Why keep `skip_final_snapshot = true` in dev? (Avoids snapshot cost/delays in a throwaway env.)

---

### Q20. Kubernetes provider authentication to EKS

**Category:** EKS

**Q:** The root `providers.tf` configures a `kubernetes` provider. How does it authenticate to the EKS API server?

**A:** The provider block takes `host` from `module.eks.cluster_endpoint`, the CA from `base64decode(module.eks.cluster_certificate_authority_data)`, and authenticates exec-based tokens via an `exec` block that shells out to the AWS CLI: `aws eks get-token --cluster-name <module.eks.cluster_name>`. This requires the AWS CLI (v2) on the machine running `terraform plan/apply`, plus IAM permission to describe the cluster and assume the `aws eks get-token` action. Note the provider config reads module outputs, so it only evaluates after the EKS module outputs exist.

**Project example (`Infra-tf/envs/dev/providers.tf`):**

```hcl
provider "kubernetes" {
  host                   = module.eks.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name]
  }
}
```

**Follow-ups:** Why `v1beta1` and not a newer version? (The exec credential plugin version the AWS CLI emits; check the AWS CLI version for the latest supported.) What breaks if the AWS CLI is missing? ("exec" provider plugin not found / no credentials.)

---

### Q21. The GitHub OIDC CI role policy is missing S3 access

**Category:** IAM / CI/CD

**Q:** The `github_actions_ci` role policy grants ECR push and EKS read, but the CI job also needs to touch Terraform state. What is missing?

**A:** The policy in `modules/iam/github-actions-oidc.tf` allows `ecr:GetAuthorizationToken`, ECR push actions on account repository ARNs, and `eks:DescribeCluster`/`eks:ListClusters` only. If CI authenticates via the OIDC role (Q13), it must also read/write the S3 state bucket: `s3:GetObject` on `arn:aws:s3:::zen-pharma-terraform-state-bhargav/envs/dev/terraform.tfstate` (and the `.tflock` object), plus `s3:PutObject`/`DeleteObject` on the same prefix, because `terraform init/plan/apply` against the S3 backend reads the state and the lockfile.

**Follow-ups:** Why is the workflow still using static keys? (Gap between the OIDC design and the workflow wiring — Q13.) What would you scope the S3 policy to? (Exact key prefix `envs/dev/terraform.tfstate*` rather than `:*`.)

---

### Q22. End-to-end DB password rotation

**Category:** Security / RDS / ESO

**Q:** The DB password lives in `db_password`, is used by RDS (write-only), and is stored in Secrets Manager. How do you rotate it without breaking services?

**A:** Rotation is multi-step: change the `db_password` variable (from CI secrets), bump the RDS `password_version` (write-only password + version is the rotation trigger), and the secrets-manager module creates a new version of the db-credentials secret in Secrets Manager. ESO then re-syncs the new password into the Kubernetes secret, and pods restart to pick it up. RDS keeps the old password until the new version is applied; services using the old password fail until restarted with the new secret.

**Project example (`Infra-tf/modules/rds/main.tf`):**

```hcl
manage_master_user_password = false
password_wo          = var.password
password_wo_version = var.password_version
```

**Follow-ups:** Why write-only for RDS but a normal secret version for Secrets Manager? (RDS write-only avoids the password in state/plan; Secrets Manager versions are designed for rotation.) What rollback plan exists? (RDS final snapshot, Secrets Manager version history.)

---

### Q23. Saved tfplan vs state drift before apply

**Category:** GitHub Actions CI/CD / troubleshooting

**Q:** The plan job saves `terraform plan -out=tfplan`, and the apply job later applies that saved plan. What can go wrong?

**A:** The plan is computed against the state at plan time. If state changes before the apply job runs (another run applied changes, manual edits, or a teammate re-planned the same env), applying the saved plan can fail: resources the plan expects to create may already exist, or the plan's diff no longer matches real state ("Provider produced inconsistent result" / plan is stale). Design intent is to apply exactly the reviewed diff; the risk is drift between plan and state.

**Project example (plan step):**

```bash
terraform plan -var="db_password=..." -out=tfplan -no-color
```

**Follow-ups:** How do you mitigate drift? (Re-plan immediately before apply in critical paths; or accept the saved plan and fix the conflict.) What does `terraform apply tfplan` do with a stale plan? (It fails or produces unexpected results; the plan file is a snapshot, not a re-check.)

---

### Q24. Adding a new environment (qa) following the pattern

**Category:** Project architecture

**Q:** You are asked to add a `qa` environment following this repo's pattern. What changes, and what stays reusable?

**A:** Copy `envs/dev` to `envs/qa` and change the dev-specific values: `locals { environment = "qa" }`, the S3 backend key to `envs/qa/terraform.tfstate`, and any region/account differences. The module wrappers under `Infra-tf/modules/` stay reusable as-is; only the environment wiring and locals change. Secrets for qa come from separate CI secrets/variables. This keeps environments isolated in state (separate key per env) while sharing the same module code.

**Follow-ups:** What must change in the backend block? (Key path `envs/qa/terraform.tfstate`.) How do you parameterize region/account instead of hardcoding? (Add variables for region/account and thread through locals.)

---

### Q25. Debugging an IRSA trust mismatch failure

**Category:** IRSA / troubleshooting

**Q:** A pod that should assume the ESO IRSA role fails at runtime with an `sts:AssumeRoleWithWebIdentity` error. Walk me through the investigation.

**A:** First reproduce: `kubectl describe pod` / events for the AssumeRoleWithWebIdentity error. Check the service account annotation `eks.amazonaws.com/role-arn` (the pod must be annotated with the role ARN). Then compare the trust policy `:sub` value with the actual service account subject: it must equal `system:serviceaccount:<namespace>:<serviceaccount-name>`. Also verify the OIDC provider exists (the trust uses the cluster OIDC provider ARN from `module.eks.oidc_provider_arn`) and that the role policy grants the required secretsmanager actions. Most failures are sub mismatches or missing role-arn annotation.

**Project example (`modules/iam/main.tf`):**

```hcl
variable = "${replace(var.oidc_provider_url, "https://", "")}:sub"
values   = ["system:serviceaccount:external-secrets:external-secrets"]
```

**Follow-ups:** What error does a sub mismatch produce? (`AccessDenied` / `InvalidIdentityToken` from STS.) How do you inspect a pod's service account subject? (`kubectl get serviceaccount -o yaml`, or decode the projected token claims.)

---

## Answer-length guide

Each answer is written for a 45–90 second spoken response (~130–220 words): state the fact, give the project-specific evidence, then the implication or fix. In an interview, lead with the direct answer, reference the file (`Infra-tf/modules/eks/main.tf:11`), and end with the trade-off or next step.
