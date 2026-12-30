ARGOCD_CHART_VERSION := 10.20.9
KIND_CLUSTER         := gitops-local
ENV                  ?= dev
TF                   := terraform -chdir=terraform

.PHONY: help test lint local-up local-cluster local-images local-argocd local-down e2e argocd-ui argocd-password app tf-init tf-plan tf-apply tf-destroy

help: ## List targets
	@grep -E '^[a-z0-9-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

test: ## Run the Go tests
	cd app && go test ./...

lint: ## Lint the chart and Terraform
	helm lint charts/pulse -f charts/pulse/values-dev.yaml
	helm lint charts/pulse -f charts/pulse/values-prod.yaml
	terraform fmt -recursive -check terraform

# ---- Local: kind cluster, no cloud cost ----

local-up: local-cluster local-argocd ## Create a kind cluster, install Argo CD, apply the root app
	kubectl apply -f gitops/root-local.yaml
	@echo "Argo CD is syncing. Run 'make argocd-ui' and 'make argocd-password'."

local-cluster: ## Create the kind cluster only
	kind create cluster --config local/kind-config.yaml

local-images: ## Pull the Argo CD images with retries and load them into kind
	KIND_CLUSTER=$(KIND_CLUSTER) ARGOCD_CHART_VERSION=$(ARGOCD_CHART_VERSION) ./scripts/preload-argocd-images.sh

local-argocd: ## Install Argo CD into the current cluster
	helm upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm \
		--version $(ARGOCD_CHART_VERSION) -n argocd --create-namespace \
		-f gitops/argocd/values.yaml --wait --timeout 5m

e2e: ## Test the GitOps flow on the kind cluster (REVISION=main by default)
	KIND_CLUSTER=$(KIND_CLUSTER) ./scripts/e2e.sh

local-down: ## Delete the kind cluster
	kind delete cluster --name $(KIND_CLUSTER)

argocd-ui: ## Port-forward the Argo CD UI to http://localhost:8081
	kubectl -n argocd port-forward svc/argocd-server 8081:80

argocd-password: ## Print the initial Argo CD admin password
	@kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo

app: ## Port-forward the pulse service to http://localhost:8080
	kubectl -n pulse port-forward svc/pulse 8080:80

# ---- AWS: ENV=dev or ENV=prod ----

tf-init: ## terraform init for ENV
	$(TF) init -reconfigure -backend-config=envs/$(ENV).s3.tfbackend

tf-plan: ## terraform plan for ENV
	$(TF) plan -var-file=envs/$(ENV).tfvars -out=$(ENV).tfplan

tf-apply: ## Apply the saved plan for ENV
	$(TF) apply $(ENV).tfplan

tf-destroy: ## Destroy ENV (stops all AWS charges for it)
	$(TF) destroy -var-file=envs/$(ENV).tfvars
