# Senior DevOps/SRE Interview — Zen Pharma (EKS + Terraform + GitHub Actions)

**Interviewer:** 10+ years experience  
**Candidate level:** 5–6 years  
**Source:** This repository only (`Infra-tf/`, `.github/workflows/terraform.yml`, git history).  
**Format:** 25 substantive questions, 45–90 second answers, project-specific, no basic definitions or trivial mistakes.  
**Goal:** Assess architecture decisions, advanced Terraform, AWS/K8s, CI/CD design, security, reliability, and troubleshooting.

---

### Q1. Project architecture — end-to-end walkthrough

**Q:** Give me a high-level walkthrough of what this repository provisions and how the pieces connect.

**A:** This repo provisions the AWS foundation for the `dev` environment of the Zen Pharma platform. Under `Infra-tf/envs/dev`, the root module calls six wrapped AWS modules: VPC (address space 10.0.0.0/16, public/private/database subnets across two AZs, one NAT gateway, DNS support, database subnet group), EKS (cluster pharma-dev-cluster, Kubernetes 1.33, public+private API endpoints, managed node group with t3.small, min 1 / max 4 / desired 3, add-ons vpc-cni/kube-proxy/coredns/eks-pod-identity-agent), RDS PostgreSQL 17.9 (single-AZ, encrypted, 20 GB gp3, not publicly accessible, port 5432 open only to the EKS node SG), ten ECR repositories (image tag mutability mutable, scan-on-push, lifecycle policy keeping the 10 most recent images), IAM (GitHub OIDC provider, IRSA roles for ESO, ArgoCD, ALB controller, and a GitHub Actions CI role), and Secrets Manager (db-credentials and jwt-secret under `/pharma/dev/*`). Services run on EKS, read DB credentials via External Secrets Operator (which assumes the IRSA role), and push images to the ECR repos. The S3 backend (`zen-pharma-terraform-state-bhargav`, key `envs/dev/terraform.tfstate`, encrypt=true, use_lockfile=true) stores the Terraform state; runtime secrets (db_password, jwt_secret) are injected from GitHub Actions secrets at plan time.

**Follow-ups:** Why keep one `dev` env directory instead of Terraform workspaces? (Blast-radius isolation via per-env state keys; workspaces share state and can’t have different backends.) What would you add for `qa`/`prod`? (Copy `envs/dev` → `envs/qa`, parameterize region/account, key state at `envs/qa/terraform.tfstate`, separate GitHub secrets.)

---

### Q2. S3 backend design and state locking

**Q:** Walk me through the S3 backend configuration and how state locking works.

**A:** `Infra-tf/envs/dev/backend.tf` declares `backend "s3"` with bucket `zen-pharma-terraform-state-bhargav`, key `envs/dev/terraform.tfstate`, region `ap-south-1`, `encrypt = true` (S3 SSE-S3), and `use_lockfile = true` (creates `terraform.tfstate.tflock` in the bucket on every run). The lockfile is an S3 object; concurrent runs that attempt to acquire the lock are blocked. The workflow reinforces this with a GitHub concurrency group `terraform-${{ github.ref }}` and `cancel-in-progress: false`, so in‑flight runs are never forcibly cancelled mid‑apply. When a run fails or is cancelled, a workflow step removes a stale lock via `aws s3 rm s3://${TF_STATE_BUCKET}/envs/dev/terraform.tfstate.tflock || true`. Manual resolution requires confirming no apply is active (CloudTrail, team chat) then deleting the `.tflock` object.

**Follow-ups:** Why no DynamoDB lock table? (Lockfile avoids an extra table; DynamoDB is more robust under extreme concurrency but adds cost and another IAM permission.) What happens if two applies run simultaneously despite locking? (State file corruption, resource drift.) How would you migrate state to a new bucket? (`terraform init -reconfigure` with new backend block, then `terraform plan` should show no changes; state is copied on the next apply.)

---

### Q3. Backend region vs provider region mismatch

**Q:** I see a region discrepancy between the S3 backend and the AWS provider in this repo. Explain the risk and how you’d fix it.

**A:** `backend.tf` hardcodes `region = "ap-south-1"` for the S3 bucket, while `providers.tf` sets the AWS provider to `us-east-1` (changed from `ap-south-1` in commit `3aa5ea3`) and the CI workflow sets `AWS_REGION = us-east-1`. If the state bucket actually lives in `us-east-1`, every `terraform init`, plan, and apply fails with S3 endpoint/authorization errors (`AuthorizationHeaderMalformed`, 301 redirect, or 403) because the request signature is computed for `ap-south-1`. Investigation: run `aws s3api get-bucket-location --bucket zen-pharma-terraform-state-bhargav`. Fix: align `backend.tf` to the bucket’s true region, keep provider and CI region consistent, then run `terraform init -reconfigure` to reload the backend without migrating state.

**Follow-ups:** Can backend region differ from provider region intentionally? (Only if the bucket is genuinely in that region; still fragile because provider credentials are resolved in the provider’s region context.) What if the bucket doesn’t exist yet? (Someone must create it in the target region first — the S3 backend does not auto‑create the bucket.)

---

### Q4. Terraform module structure and the environment boundary

**Q:** How is the Terraform code organized, and where does the “environment” layer begin?

**A:** Upstream AWS modules are wrapped under `Infra-tf/modules/` (vpc, eks, rds, ecr, iam, secrets-manager). Each wrapper pins a major version (`terraform-aws-modules/vpc/aws ~> 6.0`, `eks/aws ~> 21.0`, `rds/aws ~> 7.0`) and re‑exposes only the inputs this project needs; see `modules/vpc/outputs.tf` for the explicit output re‑exposure. `Infra-tf/envs/dev/main.tf` instantiates the wrappers with dev‑specific values — that is the environment layer. Providers and the backend live in `envs/dev/`, and runtime secrets (db_password, jwt_secret) are injected as variables from CI, never committed. The environment directory also contains its own `backend.tf` and `providers.tf`, so each environment can have a different backend key and provider region if needed.

**Follow-ups:** Why pin `~> 6.0` instead of `latest`? (Accept patches, avoid breaking changes from new major versions.) What is the cost of wrapping upstream modules? (You must re‑export every output you need; see how many outputs each module declares.)

---

### Q5. VPC module, subnet CIDR allocation, and EKS subnet tags

**Q:** What networking does the VPC module create, and why are the subnet tags critical for EKS?

**A:** `modules/vpc/main.tf` calls `terraform-aws-modules/vpc/aws ~> 6.0`: VPC `10.0.0.0/16`, two public subnets (`10.0.1.0/24`, `10.0.2.0/24`), two private subnets (`10.0.3.0/24`, `10.0.4.0/24`), two database subnets (`10.0.5.0/24`, `10.0.6.0/24`), one NAT gateway, DNS hostnames/support enabled, and a database subnet group for RDS. The tags are operational requirements: public subnets get `kubernetes.io/role/elb = "1"`, private subnets get `kubernetes.io/role/internal-elb = "1"` and `kubernetes.io/cluster/pharma-dev-cluster = "owned"`. EKS reads these tags to place nodes and to provision internal load balancers; missing or mistagged subnets surface as “no eligible subnets” or LB scheduling failures.

**Follow-ups:** What does the NAT gateway enable? (Private subnets reach ECR, Secrets Manager, and the EKS API without node public IPs.) Single vs multiple NAT gateways? (Single for dev cost; multi‑AZ NATs avoid cross‑AZ data transfer charges in prod.)

---

### Q6. EKS module, IRSA, and add-on design

**Q:** How is the EKS cluster provisioned, and what does `enable_irsa = true` accomplish?

**A:** `modules/eks/main.tf` uses `terraform-aws-modules/eks/aws ~> 21.0`: cluster `pharma-dev-cluster`, Kubernetes 1.33, public and private API endpoints, one managed node group (`main`), and add‑ons `vpc-cni`, `kube-proxy`, `coredns`, `eks-pod-identity-agent`. `enable_irsa = true` creates the cluster’s OIDC identity provider so Kubernetes service accounts can exchange a projected OIDC token for AWS IAM credentials via `sts:AssumeRoleWithWebIdentity` — workloads (ESO, ArgoCD, ALB controller) assume AWS roles with short‑lived tokens instead of long‑lived keys on the nodes.

**Follow-ups:** Why both public and private endpoints? (Private for in‑VPC traffic; public so CI can reach the API — restrict by CIDR in prod.) What is `eks-pod-identity-agent` vs classic IRSA? (The newer AWS Pod Identity mechanism; this repo uses the classic IRSA trust‑policy model.)

---

### Q7. EKS node‑group sizing, instance types, and autoscaling

**Q:** The dev env passes `instance_types = ["t3.small"]` with `min_size = 1`, `max_size = 4`, `desired_size = 3`. What is wrong, and how should sizing be chosen?

**A:** `t3.small` is not a supported EKS managed‑node instance type; AWS rejects it during node group creation. Supported general‑purpose options start at `t3.medium` (or Graviton `c7i‑flex.large`, which is the module default). The size parameters control the autoscaling envelope: `desired` is the starting node count, `min` protects against scale‑in, `max` caps scale‑out. For dev (3 desired, min 1, max 4) this is a cost‑safe envelope; for production you would raise `min`/`desired` and enable a multi‑AZ node group.

**Follow-ups:** How do you confirm supported types before apply? (AWS EKS supported instance types docs, or `aws ec2 describe-instance-types` filtered for EKS.) What is the trade‑off of a wider `max_size`? (More headroom vs higher baseline cost.)

---

### Q8. RDS module: write‑only password and rotation strategy

**Q:** How does the RDS module handle the master password, and what forces a password rotation?

**A:** `modules/rds/main.tf` uses `terraform-aws-modules/rds/aws ~> 7.0`: PostgreSQL 17.9, `db.t3.micro`, 20 GB gp3, single‑AZ, database `pharmadb`, user `pharmaadmin`, `storage_encrypted = true`, `publicly_accessible = false`, port 5432 open only to the EKS node SG. The key password control is `manage_master_user_password = false` with `password_wo` (write‑only): Terraform sends the password to RDS once and never stores it in state or plan output. Rotation is driven by bumping `password_version` — RDS treats the write‑only password + version as the rotation trigger. The actual password still reaches AWS Secrets Manager via `modules/secrets-manager`, so ESO can sync it into the cluster.

**Follow-ups:** What would you change for prod? (`multi_az = true`, `backup_retention_period > 0`, `deletion_protection = true`, `skip_final_snapshot = false`.) How do you verify a password rotation succeeded? (Check the new version number in Secrets Manager, then restart pods that consume the secret.)

---

### Q9. ECR module: `for_each`, tag mutability, and lifecycle policy

**Q:** What does the ECR module create and why the lifecycle policy?

**A:** `modules/ecr/main.tf` uses `for_each = toset(var.repositories)` over ten names (api‑gateway, auth‑service, drug‑catalog‑service, inventory‑service, manufacturing‑service, notification‑service, pharma‑ui, supplier‑service, qc‑service), each with `image_tag_mutability = "MUTABLE"` and `scan_on_push = true`. Each repository also gets a lifecycle policy: rule priority 1, keep the 10 most recent images (`imageCountMoreThan`, `countNumber = 10`, action `expire`). Outputs map repository name → `repository_url` so CI knows where to push each service image.

**Follow-ups:** Why mutable tags when CI should use immutable SHA tags? (Mutable allows a promoted image to be re‑tagged, e.g. `sha‑abc1234` → `dev`; the digest stays immutable.) What if a service is removed from the list? (Terraform would destroy its ECR repository — confirm that is intended before apply.)

---

### Q10. IAM module: three IRSA roles for EKS workloads

**Q:** Which IRSA roles does the IAM module create, and what does each trust condition authorize?

**A:** Three roles in `modules/iam/main.tf`: `eso_role` (`pharma-dev-eso-role`) trusts `system:serviceaccount:external-secrets:external-secrets`; `argocd_role` trusts `system:serviceaccount:argocd:argocd-application-controller`; `alb_controller_role` trusts `system:serviceaccount:kube-system:aws-load-balancer-controller`. All use `sts:AssumeRoleWithWebIdentity`, `Federated` principal = the EKS cluster OIDC provider ARN (`module.eks.oidc_provider_arn`), `StringEquals` `:aud = sts.amazonaws.com`, and `StringEquals` `:sub = <service‑account sub>`. The ESO role policy allows `secretsmanager:GetSecretValue`/`DescribeSecret` on `arn:aws:secretsmanager:*:<account>:secret:/pharma/*`; the ALB controller policy covers EC2/ELB/WAF/Shield calls needed to provision ingress resources.

**Follow-ups:** How does the K8s service account actually assume the role? (Annotate the service account with `eks.amazonaws.com/role-arn`; the pod’s projected web‑identity token is exchanged via STS.) What if `:sub` does not match the pod’s service account namespace/name? (AssumeRole fails — the workload cannot read secrets / manage load balancers.)

---

### Q11. GitHub Actions OIDC federation design

**Q:** Walk me through the OIDC provider and trust policy Terraform creates for GitHub Actions.

**A:** `modules/iam/github-actions-oidc.tf` creates `aws_iam_openid_connect_provider` for `https://token.actions.githubusercontent.com` with `client_id_list = ["sts.amazonaws.com"]`, plus role `pharma-dev-github-actions-role` (`max_session_duration = 3600`). The trust policy allows `sts:AssumeRoleWithWebIdentity` from the provider ARN with `StringEquals` on `aud = sts.amazonaws.com` and `StringLike` on `sub = repo:${github_repo}:ref:refs/heads/main` — only the configured repo’s `main` branch can assume it. The role policy permits `ecr:GetAuthorizationToken` (`*`), ECR push/pull on account repositories (`ecr:BatchCheckLayerAvailability`, `PutImage`, etc.), and `eks:DescribeCluster`/`eks:ListClusters` (`*`).

**Follow-ups:** Why `StringLike` for `sub` but `StringEquals` for `aud`? (`sub` can carry wildcards to cover branches/PRs; `aud` is fixed by GitHub OIDC to `sts.amazonaws.com`.) What is missing from the CI role policy? (S3 access to the state bucket — see Q21.)

---

### Q12. GitHub Actions workflow: plan job and tfplan artifact handoff

**Q:** How does the workflow carry the plan from the `plan` job to the `apply` job, and what path bug was fixed?

**A:** The `plan` job runs `terraform plan -out=tfplan` and uploads the binary as artifact `tfplan` (retention 1 day). The `apply` job downloads it with `path: Infra-tf/envs/dev/tfplan`, so the file lands at `Infra-tf/envs/dev/tfplan/tfplan` — apply must target `tfplan/tfplan`. Commit `7c79975` ("added the check to verify tfplan") fixed exactly this: apply originally ran `terraform apply tfplan`, failed with "could not find plan file tfplan", and was corrected to `terraform apply -auto-approve -no-color tfplan/tfplan`. The design intent is that apply executes exactly the reviewed plan rather than re‑planning in the apply job.

**Follow-ups:** Why upload a plan file instead of re‑running plan in `apply`? (The applied diff matches the reviewed one — no drift between review and apply.) What is the risk? (If state changed between plan and apply, the saved plan can fail or surprise you; consider re‑planning immediately before apply in critical paths.)

---

### Q13. GitHub concurrency group and state‑lock interaction

**Q:** How does the workflow’s concurrency group interact with the S3 state lock?

**A:** `concurrency: group = terraform-${{ github.ref }}` with `cancel-in-progress: false` means only one run per git ref proceeds at a time, and an in‑flight run is never cancelled mid‑apply (safer for Terraform than killing it). Combined with the S3 native lockfile (`use_lockfile = true`, Q2), double‑applys are blocked at both the GitHub layer and the AWS state layer. On failure or cancellation, a workflow step removes a stale `.tflock` so the next run is not blocked forever.

**Follow-ups:** What if two different PRs touch the same `dev` environment? (Different refs → separate concurrency groups, so they could overlap — the S3 lock is the real backstop.) What would you change for a high‑frequency team? (`cancel-in-progress: true` for stale PR runs; DynamoDB locking; per‑environment state files.)

---

### Q14. Workflow triggers, environment approval gates, and destroy confirmation

**Q:** When does the Terraform workflow run, and where are the manual gates?

**A:** Triggers: `push` to `main` and `pull_request` to `main` (paths `Infra-tf/envs/dev/**`, `Infra-tf/modules/**`) run the plan job; `workflow_dispatch` offers `action` (`plan`/`apply`/`destroy`) and `confirm_destroy`. The `apply` job runs on GitHub environment `dev`, which pauses for manual approval before applying — so a merge to main plans automatically but applies only after human approval. Destroy additionally requires `action = destroy` and `confirm_destroy = destroy`, plus the same environment approval. After a successful plan, `tfplan` is uploaded (1‑day retention) so apply executes the reviewed plan.

**Follow-ups:** Why plan on PRs but apply only on main? (Catch breakage early; production‑grade changes get reviewed/approved before any apply.) What environment protection rules would you add? (Required reviewers, allowed branches, deployment branch policy.)

---

### Q15. Kubernetes provider exec plugin authentication to EKS

**Q:** The root `providers.tf` configures a `kubernetes` provider. How does it authenticate to the EKS API server?

**A:** The provider block takes `host` from `module.eks.cluster_endpoint`, the CA from `base64decode(module.eks.cluster_certificate_authority_data)`, and authenticates exec‑based tokens via an `exec` block that shells out to the AWS CLI: `aws eks get-token --cluster-name <module.eks.cluster_name>`. This requires the AWS CLI v2 on the machine running `terraform plan/apply`, plus IAM permission to describe the cluster and the `eks:GetToken` action. Note the provider config reads module outputs, so it only evaluates after the EKS module outputs exist.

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

### Q16. External Secrets Operator delivery flow

**Q:** How are application secrets delivered to EKS workloads without the apps calling AWS directly?

**A:** `modules/secrets-manager/main.tf` creates Secrets Manager secrets `/pharma/dev/db-credentials` (JSON: username, password, host) and `/pharma/dev/jwt-secret` (JSON: secret), each with `recovery_window_in_days = 0`. The ESO IRSA role (Q14) grants `secretsmanager:GetSecretValue`/`DescribeSecret` on `arn:aws:secretsmanager:*:<account>:secret:/pharma/*`. In the cluster, ESO’s `SecretStore` assumes that IRSA role; `ExternalSecret` resources map Secrets Manager keys into Kubernetes secrets, which pods consume as environment variables or volume mounts — no AWS SDK in the app.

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

**Follow-ups:** What is the IAM trust precondition? (The ESO service account must match the `:sub` in the trust policy, Q14.) How do you rotate DB passwords? (Update the Secrets Manager secret version; ESO re‑syncs into the K8s secret; pods restart to pick it up.)

---

### Q17. Secrets flow: sensitive vars, RDS, and Secrets Manager interaction

**Q:** How do `db_password` and `jwt_secret` travel from GitHub Secrets to the running services, and where could they leak?

**A:** Both are declared `type = string`, `sensitive = true`, with no defaults in `envs/dev/variables.tf`; CI injects them via `-var="db_password=${{ secrets.DEV_DB_PASSWORD }}"` and `-var="jwt_secret=${{ secrets.DEV_JWT_SECRET }}"`. RDS receives the password via write‑only `password_wo` (never in state/plan). The secrets-manager module writes the values into Secrets Manager secret versions (`jsonencode({username, password, host})` and `jsonencode({secret})`). Controls: artifacts retained 1 day, secrets not echoed in logs, state encrypted at rest (`encrypt = true`), and IAM‑restricted access to the state bucket.

**Follow-ups:** Where else could secrets leak? (Local Terraform state, plan JSON/artifact if `sensitive` is missed, CI logs echoing `$DEV_DB_PASSWORD`.) What is safer for prod? (Customer‑managed KMS for state encryption, short‑lived OIDC credentials — see Q13.)

---

### Q18. Real production incident: stuck state lock resolution

**Q:** Walk me through how you’d resolve a stuck Terraform state lock in this environment.

**A:** First confirm no apply is active (check CloudTrail, ask the team). Then run `aws s3 rm s3://zen-pharma-terraform-state-bhargav/envs/dev/terraform.tfstate.tflock || true` to delete the stale lock object. If the lock was left from a crashed CI run, the workflow’s "Release state lock on failure" step should have already removed it; if not, a manual run clears it. After the lock is gone, the next `terraform apply` proceeds. Never delete the lock while a run is active — two concurrent applys will corrupt the state file.

**Follow-ups:** Why is deleting a live lock dangerous? (Two concurrent applys → state file corruption / duplicate resources.) What is the DynamoDB alternative? (`dynamodb_table` in the backend block — more robust for high concurrency, but adds cost and another IAM permission.)

---

### Q19. Real incident: plan vs state drift before apply

**Q:** The plan job saves `terraform plan -out=tfplan`, and the apply job later applies that saved plan. What can go wrong?

**A:** The plan is computed against the state at plan time. If state changes before the apply job runs (another run applied changes, manual edits, or a teammate re‑planned the same env), applying the saved plan can fail: resources the plan expects to create may already exist, or the plan’s diff no longer matches real state ("Provider produced inconsistent result"). The design intent is to apply exactly the reviewed diff; the risk is drift between plan and state.

**Project example (plan step):**

```bash
terraform plan -var="db_password=..." -out=tfplan -no-color
```

**Follow-ups:** How do you mitigate drift? (Re‑plan immediately before apply in critical paths; or accept the saved plan and fix the conflict with `terraform apply`’s `-replace` flag.) What does `terraform apply tfplan` do with a stale plan? (It fails or produces unexpected results; the plan file is a snapshot, not a re‑check.)

---

### Q20. Real incident: OIDC trust mismatch causing assume‑role failure

**Q:** A pod that should assume the ESO IRSA role fails at runtime with an `sts:AssumeRoleWithWebIdentity` error. Walk me through investigation.

**A:** First check the pod events for the AssumeRoleWithWebIdentity error. Verify the service account annotation `eks.amazonaws.com/role-arn` (the pod must be annotated with the role ARN). Then compare the trust policy `:sub` value with the actual service account subject: it must equal `system:serviceaccount:<namespace>:<serviceaccount-name>`. Also verify the OIDC provider exists (the trust uses the cluster OIDC provider ARN from `module.eks.oidc_provider_arn`) and that the role policy grants the required secretsmanager actions. Most failures are sub mismatches or missing role‑arn annotation.

**Project example (`modules/iam/main.tf`):**

```hcl
variable = "${replace(var.oidc_provider_url, "https://", "")}:sub"
values   = ["system:serviceaccount:external-secrets:external-secrets"]
```

**Follow-ups:** What error does a sub mismatch produce? (`AccessDenied` / `InvalidIdentityToken` from STS.) How do you inspect a pod’s service account subject? (`kubectl get serviceaccount -o yaml`, or decode the projected token claims.)

---

### Q21. CI role policy missing S3 state‑bucket access

**Q:** The `github_actions_ci` role policy grants ECR push and EKS read, but CI also needs to touch Terraform state. What is missing?

**A:** The policy in `modules/iam/github-actions-oidc.tf` allows `ecr:GetAuthorizationToken`, ECR push actions on account repository ARNs, and `eks:DescribeCluster`/`eks:ListClusters` only. If CI authenticates via the OIDC role (Q13), it must also read/write the S3 state bucket: `s3:GetObject` on `arn:aws:s3:::zen-pharma-terraform-state-bhargav/envs/dev/terraform.tfstate` (and the `.tflock` object), plus `s3:PutObject`/`DeleteObject` on the same prefix, because `terraform init/plan/apply` against the S3 backend reads the state and the lockfile.

**Follow-ups:** Why is the workflow still using static keys? (Gap between the OIDC design and the workflow wiring — Q13.) What would you scope the S3 policy to? (Exact key prefix `envs/dev/terraform.tfstate*` rather than `:*`.)

---

### Q22. End‑to‑end DB password rotation with ESO

**Q:** The DB password lives in `db_password`, is used by RDS (write‑only), and is stored in Secrets Manager. How do you rotate it without breaking services?

**A:** Rotation is multi‑step: change the `db_password` variable (from CI secrets), bump the RDS `password_version` (write‑only password + version is the rotation trigger), and the secrets-manager module creates a new version of the db‑credentials secret in Secrets Manager. ESO then re‑syncs the new password into the Kubernetes secret, and pods restart to pick it up. RDS keeps the old password until the new version is applied; services using the old password fail until restarted with the new secret.

**Project example (`Infra-tf/modules/rds/main.tf`):**

```hcl
manage_master_user_password = false
password_wo          = var.password
password_wo_version = var.password_version
```

**Follow-ups:** Why write‑only for RDS but a normal secret version for Secrets Manager? (RDS write‑only avoids the password in state/plan; Secrets Manager versions are designed for rotation.) What rollback plan exists? (RDS final snapshot, Secrets Manager version history.)

---

### Q23. Saved tfplan vs state drift before apply — design trade‑off

**Q:** Beyond the path bug, what is the deeper design trade‑off of saving a plan artifact and applying it later?

**A:** The plan is a binary snapshot of the desired state at plan time. If the remote state changes before the apply job runs (another CI run, manual `terraform apply`, or a teammate’s edit), applying the saved plan can conflict: the plan may try to create resources that already exist, or the diff no longer applies cleanly. The workflow’s intent is to apply exactly the reviewed plan; the risk is state drift. Mitigation: re‑plan immediately before apply in critical paths, or accept the saved plan and resolve conflicts with `terraform apply` plus manual state inspection.

**Follow-ups:** What is the practical effect of `terraform apply` with a stale plan? (It fails or produces unexpected results; the plan file is a snapshot, not a re-check.) When would you skip the extra re-plan? (When the review cycle is tight and you are confident no one else touched the environment.)

---

### Q24. Production hardening recommendations

**Q:** Summarize the security controls in this Terraform setup and what you would harden for production.

**A:** Controls in place: `default_tags` (`Project`, `environment`, `managedby`) on every resource for ownership and cost allocation; RDS in private subnets, `publicly_accessible = false`, 5432 open only to the EKS node SG, `storage_encrypted = true`; Secrets Manager secrets with `recovery_window_in_days = 0`; `sensitive = true` on `db_password`/`jwt_secret`, injected from GitHub Secrets at runtime; ECR `scan_on_push = true` plus a 10‑image lifecycle policy; least‑privilege IAM (CI role: ECR push + EKS read; ESO role: Get/Describe secrets under `/pharma/*` only); OIDC federation for GitHub and EKS IRSA, avoiding long‑lived keys where configured. Hardening next: customer‑managed KMS key for state encryption, S3 Block Public Access on the state bucket, RDS Multi‑AZ and automated backups for prod, `deletion_protection = true`, and completing the move from static AWS keys to OIDC `role-to-assume` (Q13).

**Follow-ups:** What is the risk of `encrypt = true` without a KMS key? (SSE‑S3 is AWS‑managed; no key audit/rotation, no CloudTrail control over the key.) Why keep `skip_final_snapshot = true` in dev? (Avoids snapshot cost and deletion delays in a throwaway environment.)

---

### Q25. Design trade‑off: separate state files per environment vs. workspaces

**Q:** You are asked to add a `qa` environment following this repo’s pattern. What changes, and what stays reusable?

**A:** Copy `envs/dev` to `envs/qa` and change the dev‑specific values: `locals { environment = "qa" }`, the S3 backend key to `envs/qa/terraform.tfstate`, and any region/account differences. The module wrappers under `Infra-tf/modules/` stay reusable as‑is; only the environment wiring and locals change. Secrets for qa come from separate CI secrets/variables. This keeps environments isolated in state (separate key per env) while sharing the same module code.

**Follow-ups:** What must change in the backend block? (Key path `envs/qa/terraform.tfstate`.) How do you parameterize region/account instead of hardcoding? (Add variables for region/account and thread through locals, or use workspaces with separate backend configs per workspace.)

---

