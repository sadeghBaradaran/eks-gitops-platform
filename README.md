# eks-gitops-platform

[![CI](https://github.com/sadeghBaradaran/eks-gitops-platform/actions/workflows/ci.yml/badge.svg)](https://github.com/sadeghBaradaran/eks-gitops-platform/actions/workflows/ci.yml)

A Kubernetes platform on AWS EKS where **Terraform builds the cluster once and Git drives everything after it**. Argo CD watches this repository and keeps each cluster in the state described here: changing a file in `gitops/` or `charts/` is the only way to deploy.

The same GitOps setup runs on a local [kind](https://kind.sigs.k8s.io/) cluster, so you can try the whole flow without an AWS account.

## Architecture

```mermaid
flowchart LR
  dev([Engineer]) -->|git push| repo[(GitHub repo)]
  dev -->|terraform apply| tf[Terraform]

  subgraph aws[AWS account]
    tf --> vpc[VPC: 3 AZs, public and private subnets]
    tf --> eks[EKS cluster + managed node group]
    tf -->|Helm| argocd[Argo CD]
    tf -->|Helm| root[root Application]

    subgraph cluster[EKS cluster]
      argocd
      root -->|app-of-apps| pulse[pulse Application]
      pulse --> deploy[Deployment, Service, HPA, PDB]
    end
  end

  argocd -->|polls| repo
  deploy -->|pulls image| ghcr[(GHCR)]
```

**Flow:**
1. `terraform apply` creates the VPC, the EKS cluster, Argo CD, and one *root* Application.
2. The root Application points at `gitops/clusters/<env>/` and creates every Application it finds there (the app-of-apps pattern).
3. Each Application renders a Helm chart from this repo and syncs it to the cluster. Drift is reverted automatically (`selfHeal`), and deleted files are pruned.

## Repository layout

```
app/                  Go service "pulse": JSON endpoint, health probes, Prometheus metrics
charts/pulse/         Helm chart, with values-dev.yaml and values-prod.yaml
gitops/
  argocd/values.yaml  Argo CD install values (shared by EKS and kind)
  clusters/dev/       Applications deployed to the dev cluster
  clusters/prod/      Applications deployed to the prod cluster
  root-local.yaml     Root Application for the local kind cluster
terraform/
  bootstrap/          One-time S3 bucket for remote state
  envs/               Per-environment tfvars and backend config
  *.tf                VPC, EKS, Argo CD
local/                kind cluster config
scripts/e2e.sh        End-to-end test of the GitOps flow
scripts/preload-*.sh  Pulls the Argo CD images with retries for CI
.devcontainer/        Codespaces setup with every tool installed
.github/workflows/    CI (test, lint, validate, end-to-end) and image release
```

## Quick start: local (free)

Needs Docker, kind, kubectl and Helm.

```bash
make local-up          # kind cluster + Argo CD + root app
make argocd-password   # admin password
make argocd-ui         # http://localhost:8081, user: admin
make app               # http://localhost:8080
make local-down
```

**Not enough memory for a local cluster?** Give Docker at least 4 GB, or open the repo in GitHub Codespaces: the dev container has every tool installed, and the same `make` commands work there.

## End-to-end test

Every pull request creates a real kind cluster in CI, installs Argo CD, and deploys that commit through it. The test then checks that the service answers with the right version, and that Argo CD reverts a manual change. Run it on your own cluster with:

```bash
make local-cluster local-argocd e2e
```

## Deploy to AWS

Needs the AWS CLI with credentials, and Terraform ≥ 1.10.

```bash
# 1. Once per account: create the state bucket
terraform -chdir=terraform/bootstrap init
terraform -chdir=terraform/bootstrap apply
# Put the printed bucket name into terraform/envs/dev.s3.tfbackend

# 2. Create the dev environment (about 15 minutes)
make tf-init ENV=dev
make tf-plan ENV=dev
make tf-apply ENV=dev

# 3. Connect kubectl, then watch Argo CD deploy the app
aws eks update-kubeconfig --name gitops-dev --region eu-central-1
kubectl -n argocd get applications

# 4. Tear it down when you are done
make tf-destroy ENV=dev
```

**Cost:** dev runs about $0.20 an hour plus data transfer: the EKS control plane ($0.10), one NAT gateway, and 2 Spot `t3.medium` nodes. Destroy it after each session.

## Environments

| | dev | prod |
|---|---|---|
| Nodes | 2 × Spot `t3.medium` / `t3a.medium` | 3 to 6 × on-demand `m6i.large` |
| NAT gateways | 1 shared | 1 per AZ |
| pulse replicas | 1 | 3 to 10, autoscaled on CPU |
| PodDisruptionBudget | off | `minAvailable: 1` |

## Design decisions

- **Terraform stops at Argo CD.** Terraform owns AWS resources and the bootstrap. Everything inside the cluster is owned by Argo CD. One owner per resource avoids the two tools fighting over the same object.
- **The root Application is created through the `argocd-apps` Helm chart**, not `kubernetes_manifest`. `kubernetes_manifest` needs a reachable cluster at plan time, which breaks the first `terraform apply`.
- **S3 native state locking** (`use_lockfile`, Terraform 1.10+) instead of a DynamoDB lock table: one resource less to create and pay for.
- **EKS access entries** instead of the `aws-auth` ConfigMap, and the Helm provider authenticates with a short-lived `aws eks get-token`. No kubeconfig or static credentials end up in state.
- **Plain Application manifests per environment**, not an ApplicationSet. With two environments, explicit files are easier to review. An ApplicationSet starts to pay off around the third or fourth environment.
- **Spot nodes for dev, with two instance types.** This is cheaper, and two types lower the odds of capacity errors. Prod stays on-demand.
- **Hardened pods by default:** non-root distroless image, read-only root filesystem, all capabilities dropped, seccomp `RuntimeDefault`, no service account token mounted, and pods spread across zones.
- **Graceful shutdown:** on `SIGTERM` the service fails readiness first, waits for the Service to stop routing to it, then drains in-flight requests. Rolling updates drop no requests.
- **GitHub Actions are pinned to commit SHAs**, with the version in a comment. A tag can be moved to other code after review; a commit cannot. In March 2026 attackers [moved almost every `trivy-action` tag](https://github.com/aquasecurity/trivy/security/advisories/GHSA-69fq-xp46-6x23) to code that stole CI secrets.
- **CI jobs start with no permissions** (`permissions: {}`) and each job requests only the scopes it uses, so a compromised step can do little with its token.
- **Trivy blocks a merge only on HIGH or CRITICAL findings that have a fix.** A gate that fails on things nobody can fix gets switched off. The policy is in `trivy.yaml`, so `trivy config .` gives the same answer on a laptop. Accepted findings are in `.trivyignore.yaml`, each limited to one file with a written reason. Results also go to GitHub code scanning, and a weekly run catches CVEs published after the last commit.
- **Keyless signing instead of a signing key.** cosign exchanges the workflow's GitHub OIDC token for a short-lived certificate, so there is no private key to store, leak or rotate. The image is signed by digest, because a tag can be moved to another image.
- **Images are on GHCR, not ECR**, so the project runs without an AWS account. On EKS, ECR is the natural alternative: nodes pull through IAM instead of a public package, and CI can push with an OIDC role.
- **A release opens a pull request; it does not write to `main`.** A person decides when to deploy, and Git history shows who did. The workflow uses the built-in `GITHUB_TOKEN`, so there is no extra token to store. The cost is that GitHub does not start CI on pull requests created with that token. The release job therefore lints and renders the chart before opening it, and closing and reopening the pull request runs full CI.

## Delivery pipeline

```mermaid
flowchart LR
  pr([Pull request]) --> ci[Test, lint, validate]
  pr --> gate{Trivy: image and config}
  ci --> merge[Merge to main]
  gate -->|no fixable HIGH or CRITICAL| merge

  merge --> tag([Push tag v1.2.3])
  tag --> scan{Trivy: image}
  scan --> push[Push to GHCR]
  push --> sign[cosign: sign the digest]
  sign --> attest[Attest SBOM and provenance]
  attest --> bump[Open image bump PR]
  bump -->|a person merges| argocd[Argo CD rolls it out]
```

To release a new version:

1. Push a tag: `git tag v0.1.1 && git push origin v0.1.1`. The release workflow scans, publishes, signs and attests `ghcr.io/sadeghbaradaran/pulse:0.1.1`, then opens a pull request that sets `appVersion` in `charts/pulse/Chart.yaml`.
2. Merge that pull request. Argo CD rolls the version out. To roll back, revert it.

One-time setup:

- Make the `pulse` package public in GitHub → Packages, so clusters can pull it without credentials.
- Turn on **Settings → Actions → General → Allow GitHub Actions to create and approve pull requests**.

## Verify a release

Releases after v0.1.0 are signed with [cosign](https://docs.sigstore.dev/) (version 3). There is no public key to fetch: the signature proves that the image was built by this repository's release workflow, from that exact tag.

```bash
VERSION=0.1.1
cosign verify "ghcr.io/sadeghbaradaran/pulse:${VERSION}" \
  --certificate-identity "https://github.com/sadeghBaradaran/eks-gitops-platform/.github/workflows/release.yml@refs/tags/v${VERSION}" \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

The provenance (which commit and workflow built the image) and the SBOM (what is inside it) are signed attestations, checked with the GitHub CLI:

```bash
gh attestation verify "oci://ghcr.io/sadeghbaradaran/pulse:${VERSION}" --repo sadeghBaradaran/eks-gitops-platform
gh attestation verify "oci://ghcr.io/sadeghbaradaran/pulse:${VERSION}" --repo sadeghBaradaran/eks-gitops-platform \
  --predicate-type https://spdx.dev/Document/v2.3
```

## Roadmap

- [x] CI/CD with security gates: image scanning, signing, and automatic image bumps
- [ ] Observability: Prometheus, Grafana, Loki, and OpenTelemetry, deployed through Argo CD
- [ ] Ingress through the AWS Load Balancer Controller with Pod Identity
- [ ] Chaos and cost lab: failure drills with postmortems, plus an Infracost report
