.PHONY: help all build-connected setup-transit setup-airgap deploy test clean slo-generate test-alert-rules test-policies test-pss-levels scan-secrets check check-go check-manifests check-rules check-policies check-misconfig check-image-list check-shell check-terraform check-ansible mirror-pull mirror-push mirror-verify

# Colors for output
GREEN  := \033[0;32m
YELLOW := \033[1;33m
RED    := \033[0;31m
NC     := \033[0m # No Color

help: ## Show this help message
	@echo "$(GREEN)Lumen Airgap Kubernetes Project$(NC)"
	@echo ""
	@echo "Usage: make [target]"
	@echo ""
	@echo "Targets:"
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  $(YELLOW)%-20s$(NC) %s\n", $$1, $$2}'

all: build-connected setup-transit setup-airgap deploy test ## Run complete setup (all zones)
	@echo "$(GREEN)✓ Complete setup finished!$(NC)"

# Connected Zone
build-connected: mirror-pull ## Pull everything mirror.yaml lists (same as mirror-pull)

test-api-local: ## Test API locally with docker-compose
	@echo "$(YELLOW)[Connected Zone]$(NC) Testing API locally..."
	cd 01-connected-zone && docker-compose up -d
	@sleep 5
	@echo "Testing endpoints..."
	@curl -s http://localhost:8080/health | jq .
	@curl -s http://localhost:8080/hello | jq .
	@echo "Metrics available at: http://localhost:9090/metrics"

mirror-pull: ## Connected zone: pull the images, charts and files of mirror.yaml into 01-connected-zone/artifacts
	./scripts/mirror.py pull

stop-local: ## Stop local docker-compose
	cd 01-connected-zone && docker-compose down

# Transit Zone
setup-transit: ## Setup transit zone (registry + file server)
	@echo "$(YELLOW)[Transit Zone]$(NC) Setting up..."
	cd 02-transit-zone && ./setup.sh

transit-status: ## Check transit zone status
	@echo "$(YELLOW)[Transit Zone]$(NC) Status:"
	@docker-compose -f 02-transit-zone/docker-compose.yml ps
	@echo ""
	@echo "Registry catalog:"
	@curl -s http://localhost:5000/v2/_catalog | jq .

mirror-push: ## Push the pulled images to the airgap registry (REGISTRY=host:port to override)
	./scripts/mirror.py push $(if $(REGISTRY),--registry $(REGISTRY))

mirror-verify: ## Check that the airgap registry holds every pulled image, same digest
	./scripts/mirror.py verify $(if $(REGISTRY),--registry $(REGISTRY))

stop-transit: ## Stop transit zone
	cd 02-transit-zone && docker-compose down

# Airgap Zone
setup-airgap: ## Setup airgap zone (K3s + containerd config)
	@echo "$(YELLOW)[Airgap Zone]$(NC) Setting up..."
	@echo "$(RED)Note: Requires sudo for iptables and K3s setup$(NC)"
	cd 03-airgap-zone/scripts && sudo ./setup-k3s.sh

test-airgap: ## Verify airgap isolation
	@echo "$(YELLOW)[Airgap Zone]$(NC) Testing isolation..."
	@echo "Testing internet (should fail):"
	@timeout 2 curl -s google.com && echo "$(RED)FAIL: Internet accessible$(NC)" || echo "$(GREEN)PASS: No internet$(NC)"
	@echo ""
	@echo "Testing internal registry (should work):"
	@curl -s http://localhost:5000/v2/ && echo "$(GREEN)PASS: Registry accessible$(NC)" || echo "$(RED)FAIL: Registry not accessible$(NC)"

# Kubernetes Deployments
deploy: deploy-app deploy-monitoring ## Deploy everything to Kubernetes
	@echo "$(GREEN)✓ All deployments complete!$(NC)"

deploy-app: ## Deploy application (API + Redis)
	@echo "$(YELLOW)[K8s]$(NC) Deploying application..."
	kubectl apply -f 03-airgap-zone/manifests/app/

deploy-network-policies: ## Apply NetworkPolicies
	@echo "$(YELLOW)[K8s]$(NC) Applying NetworkPolicies..."
	kubectl apply -f 03-airgap-zone/manifests/network-policies/

deploy-monitoring: ## Deploy monitoring stack (managed by ArgoCD)
	@echo "$(YELLOW)[K8s]$(NC) Monitoring is managed by ArgoCD (kube-prometheus-stack + loki + alloy + tempo)"
	@echo "  Check status: multipass exec node-1 -- kubectl get apps -n argocd"

# Testing
test: test-k8s-connectivity test-api-k8s test-network-policies ## Run all tests
	@echo "$(GREEN)✓ All tests passed!$(NC)"

test-k8s-connectivity: ## Test Kubernetes connectivity
	@echo "$(YELLOW)[Test]$(NC) Kubernetes connectivity..."
	kubectl get nodes
	kubectl get pods -A

test-api-k8s: ## Test API endpoints in Kubernetes
	@echo "$(YELLOW)[Test]$(NC) API endpoints..."
	@POD=$$(kubectl get pod -n lumen -l app=lumen-api -o jsonpath='{.items[0].metadata.name}'); \
	kubectl exec -n lumen $$POD -- wget -qO- http://localhost:8080/health

test-network-policies: ## Test NetworkPolicy enforcement
	@echo "$(YELLOW)[Test]$(NC) NetworkPolicy enforcement..."
	@echo "Testing allowed: lumen-api -> redis (should work)"
	@POD=$$(kubectl get pod -n lumen -l app=lumen-api -o jsonpath='{.items[0].metadata.name}'); \
	kubectl exec -n lumen $$POD -- timeout 2 nc -zv redis 6379 && echo "$(GREEN)PASS$(NC)" || echo "$(RED)FAIL$(NC)"


# Port forwarding
forward-api: ## Port-forward to API (localhost:8080)
	@echo "$(GREEN)Forwarding API to localhost:8080$(NC)"
	kubectl port-forward -n lumen svc/lumen-api 8080:8080

forward-grafana: ## Port-forward to Grafana (localhost:3000)
	@echo "$(GREEN)Forwarding Grafana to localhost:3000$(NC)"
	@echo "Login: admin/admin"
	kubectl port-forward -n monitoring svc/grafana 3000:3000

forward-prometheus: ## Port-forward to Prometheus (localhost:9090)
	@echo "$(GREEN)Forwarding Prometheus to localhost:9090$(NC)"
	kubectl port-forward -n monitoring svc/prometheus 9090:9090

# Observability
logs-api: ## Tail API logs
	kubectl logs -n lumen -l app=lumen-api -f

logs-redis: ## Tail Redis logs
	kubectl logs -n lumen -l app=redis -f

status: ## Show status of all components
	@echo "$(YELLOW)=== Kubernetes Status ===$(NC)"
	kubectl get nodes
	@echo ""
	@echo "$(YELLOW)=== Lumen Namespace ===$(NC)"
	kubectl get all -n lumen
	@echo ""
	@echo "$(YELLOW)=== Monitoring Namespace ===$(NC)"
	kubectl get all -n monitoring
	@echo ""
	@echo "$(YELLOW)=== NetworkPolicies ===$(NC)"
	kubectl get networkpolicies -n lumen

# Cleanup
clean-k8s: ## Delete all Kubernetes resources
	@echo "$(RED)Cleaning Kubernetes resources...$(NC)"
	kubectl delete namespace lumen --ignore-not-found=true
	kubectl delete namespace monitoring --ignore-not-found=true

clean-docker: ## Clean Docker images and containers
	@echo "$(RED)Cleaning Docker resources...$(NC)"
	cd 01-connected-zone && docker-compose down -v || true
	cd 02-transit-zone && docker-compose down -v || true
	docker system prune -f

clean: clean-k8s clean-docker ## Clean everything
	@echo "$(RED)Cleaning artifacts...$(NC)"
	rm -rf artifacts/
	@echo "$(GREEN)✓ Cleanup complete$(NC)"

# SLO
slo-generate: ## Regenerate SLO PrometheusRules from Sloth specs (03-airgap-zone/slo/)
	@echo "$(YELLOW)Generating SLO rules with Sloth...$(NC)"
	docker run --rm -v $(PWD)/03-airgap-zone:/work ghcr.io/slok/sloth:v0.11.0 generate \
		-i /work/slo/lumen-api.yaml \
		-o /work/manifests/kube-prometheus-stack/lumen-api-slo-rules.yaml
	@echo "$(GREEN)✓ Rules generated — commit both the spec and the generated file$(NC)"

scan-secrets: ## Scan the full git history for secrets (gitleaks, same as CI)
	docker run --rm -v $(PWD):/repo ghcr.io/gitleaks/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f git /repo \
		--config /repo/.gitleaks.toml --gitleaks-ignore-path /repo/.gitleaksignore --redact --no-banner

# Quality gates (issue #15), the same as the GitHub workflow .github/workflows/checks.yml.
# Pinned images: scripts/check/images.sh
check: check-go check-manifests check-rules check-policies check-misconfig check-image-list check-shell check-terraform check-ansible ## Run every quality gate

check-go: ## Go: golangci-lint, vet, tests with -race against PostgreSQL and Redis, coverage floor
	./scripts/check/go.sh

check-manifests: ## Render ArgoCD apps and charts, validate every object with kubeconform (strict)
	./scripts/check/manifests.sh

check-rules: check-manifests ## promtool check/test on the PrometheusRules, SLO rules up to date
	./scripts/check/rules.sh

check-policies: ## kyverno test on the lumen-* policies, offline (03-airgap-zone/tests/kyverno/cli)
	./scripts/check/policies.sh

check-misconfig: check-manifests ## trivy config: HIGH/CRITICAL fail on this repository's sources, reported on Helm charts
	./scripts/check/misconfig.sh

check-image-list: check-manifests ## Every image of the rendered manifests is in mirror.yaml, every entry is used
	./scripts/check/image-list.sh

check-shell: ## shellcheck on every tracked shell script
	./scripts/check/shell.sh

check-terraform: ## terraform fmt and validate
	./scripts/check/terraform.sh

check-ansible: ## ansible-lint (production profile)
	./scripts/check/ansible.sh

test-policies: ## Admission tests for the Kyverno lumen-* policies (server-side dry run, current context)
	./03-airgap-zone/tests/kyverno/admission-tests.sh

test-pss-levels: check-manifests ## Pod Security level of each namespace against its workloads (server-side dry run, current context)
	python3 03-airgap-zone/tests/manifests/pss-levels.py .cache/rendered 03-airgap-zone/manifests/argocd

test-alert-rules: ## Unit-test PrometheusRules with promtool (03-airgap-zone/tests/prometheus/)
	@mkdir -p 03-airgap-zone/tests/prometheus/.rules
	for r in cnpg-backup-rules postgres-rules redis-rules certificate-rules argocd-rules vault-rules kafka-rules vso-rules kyverno-rules node-disk-rules blackbox-rules falco-rules; do \
		python3 -c 'import sys,yaml; d=yaml.safe_load(open(sys.argv[1])); yaml.safe_dump({"groups": d["spec"]["groups"]}, open(sys.argv[2], "w"))' \
			03-airgap-zone/manifests/kube-prometheus-stack/$$r.yaml \
			03-airgap-zone/tests/prometheus/.rules/$$r.yml; \
	done
	docker run --rm -v $(PWD)/03-airgap-zone/tests/prometheus:/w -w /w --entrypoint promtool \
		prom/prometheus:v3.1.0 test rules cnpg-backup-rules.test.yml postgres-rules.test.yml redis-rules.test.yml certificate-rules.test.yml argocd-rules.test.yml vault-rules.test.yml kafka-rules.test.yml vso-rules.test.yml kyverno-rules.test.yml node-disk-rules.test.yml blackbox-rules.test.yml falco-rules.test.yml

# Documentation
docs: ## Show available documentation
	@echo "$(YELLOW)Documentation available:$(NC)"
	@echo "  README.md              - Project overview"
	@echo "  docs/AIRGAP-MULTIPASS.md - Phase 16 Multipass setup guide"

# Quick commands
quick-start: build-connected setup-transit ## Quick start (skip airgap setup)
	@echo "$(GREEN)Quick start complete!$(NC)"
	@echo "Next: Run 'make setup-airgap' (requires sudo)"
