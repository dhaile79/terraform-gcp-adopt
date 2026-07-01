.PHONY: init validate plan apply import drift adopt backup-state rollback destroy \
        build-detector run-detector help

# ── PROJECT is required for every target ─────────────────────────────────────

ifndef PROJECT
$(error Usage: make <target> PROJECT=<project-name>  e.g.  make plan PROJECT=my-gcp-project)
endif

TF_DIR        := projects/$(PROJECT)
STATE_BUCKET  := as-$(PROJECT)-tfstate
TIMESTAMP     := $(shell date +%Y%m%d-%H%M%S)
REGION        ?= europe-west2
REGISTRY      := $(REGION)-docker.pkg.dev/$(PROJECT)/drift-detector/drift-detector

# Pick up terraform.tfvars.local if it exists (gitignored — holds sensitive values like Mailgun key)
LOCAL_VARS    := $(wildcard $(TF_DIR)/terraform.tfvars.local)
VAR_FILES     := -var-file=terraform.tfvars $(if $(LOCAL_VARS),-var-file=terraform.tfvars.local,)

# ── Helpers ───────────────────────────────────────────────────────────────────

backup-state:
	@echo "→ Backing up state before operation..."
	@if gsutil ls gs://$(STATE_BUCKET)/terraform/state/default.tfstate 2>/dev/null; then \
	  gsutil cp \
	    gs://$(STATE_BUCKET)/terraform/state/default.tfstate \
	    gs://$(STATE_BUCKET)/backups/$(TIMESTAMP).tfstate && \
	  echo "   ✓ Backup saved: gs://$(STATE_BUCKET)/backups/$(TIMESTAMP).tfstate"; \
	else \
	  echo "   ℹ  No existing state to back up (first run)"; \
	fi

# ── Terraform targets ─────────────────────────────────────────────────────────

init:
	@echo "→ Initialising $(PROJECT)"
	cd $(TF_DIR) && terraform init

validate:
	cd $(TF_DIR) && terraform validate

plan: backup-state
	@echo "→ Planning $(PROJECT)"
	cd $(TF_DIR) && terraform plan $(VAR_FILES) -out=tfplan.bin -compact-warnings
	@echo "→ Checking plan for destroy actions..."
	cd $(TF_DIR) && terraform show -json tfplan.bin | python3 ../../scripts/check-no-destroy.py

apply: backup-state
	@echo "→ Planning $(PROJECT) for apply..."
	cd $(TF_DIR) && terraform plan $(VAR_FILES) -out=tfplan.bin -compact-warnings
	@echo "→ Safety check — scanning for destroy actions..."
	cd $(TF_DIR) && terraform show -json tfplan.bin | python3 ../../scripts/check-no-destroy.py
	@echo "→ Applying $(PROJECT)..."
	cd $(TF_DIR) && terraform apply tfplan.bin
	@rm -f $(TF_DIR)/tfplan.bin
	@echo "✅  Apply complete. Run 'make plan PROJECT=$(PROJECT)' to verify clean state."

import: backup-state
	@test -n "$(RESOURCE)" || (echo "❌  RESOURCE is required" && \
	  echo "    Usage: make import PROJECT=$(PROJECT) RESOURCE=<tf-address> ID=<gcp-id>" && exit 1)
	@test -n "$(ID)"       || (echo "❌  ID is required" && \
	  echo "    Usage: make import PROJECT=$(PROJECT) RESOURCE=<tf-address> ID=<gcp-id>" && exit 1)
	@echo "→ Importing $(RESOURCE) into $(PROJECT)"
	cd $(TF_DIR) && terraform import "$(RESOURCE)" "$(ID)"
	@echo "→ Verifying plan is clean after import..."
	cd $(TF_DIR) && terraform plan -out=tfplan.bin -compact-warnings
	cd $(TF_DIR) && terraform show -json tfplan.bin | python3 ../../scripts/check-no-destroy.py
	@rm -f $(TF_DIR)/tfplan.bin

drift:
	@echo "→ Drift check: $(PROJECT)"
	@cd $(TF_DIR) && terraform plan -detailed-exitcode -compact-warnings; \
	  EXIT=$$?; \
	  if [ $$EXIT -eq 0 ]; then echo "✓  Clean — no drift in $(PROJECT)"; fi; \
	  if [ $$EXIT -eq 2 ]; then echo "⚠   Drift detected in $(PROJECT) — review plan above"; fi; \
	  exit $$EXIT

rollback:
	@test -n "$(BACKUP)" || (echo "❌  BACKUP is required" && \
	  echo "    Usage: make rollback PROJECT=$(PROJECT) BACKUP=<timestamp>" && \
	  echo "    List backups: gsutil ls gs://$(STATE_BUCKET)/backups/" && exit 1)
	@echo "⚠️  About to restore state from backup: $(BACKUP)"
	@echo "   Current state will be overwritten. Type 'yes' to confirm: " && read ANS && [ "$$ANS" = "yes" ]
	gsutil cp \
	  gs://$(STATE_BUCKET)/backups/$(BACKUP).tfstate \
	  /tmp/rollback-$(PROJECT)-$(BACKUP).tfstate
	cd $(TF_DIR) && terraform state push /tmp/rollback-$(PROJECT)-$(BACKUP).tfstate
	@rm -f /tmp/rollback-$(PROJECT)-$(BACKUP).tfstate
	@echo "✅  State restored from $(BACKUP). Run 'make plan PROJECT=$(PROJECT)' to verify."

# ── Adoption workflow ─────────────────────────────────────────────────────────

adopt:
	@echo "=== Adopting $(PROJECT) into Terraform ==="
	@echo ""
	@echo "Step 1: Bootstrap GCP prerequisites..."
	bash scripts/bootstrap-project.sh $(PROJECT)
	@echo ""
	@echo "Step 2: Terraform init..."
	$(MAKE) init PROJECT=$(PROJECT)
	@echo ""
	@echo "Step 3: Generate import blocks..."
	python3 scripts/generate-imports.py $(PROJECT)
	@echo ""
	@echo "Step 4: Generate HCL config from import blocks:"
	@echo "   cd projects/$(PROJECT)"
	@echo "   terraform plan -generate-config-out=generated_imports.tf"
	@echo "   terraform plan -generate-config-out=generated_firewalls.tf"
	@echo ""
	@echo "Step 5: Add lifecycle guards:"
	@echo "   python3 ../../scripts/post-process-imports.py generated_imports.tf"
	@echo "   python3 ../../scripts/post-process-imports.py generated_firewalls.tf"
	@echo ""
	@echo "Step 6: Remove import files and apply:"
	@echo "   rm imports.tf imports-firewalls.tf && cd ../.."
	@echo "   make plan PROJECT=$(PROJECT)"
	@echo "   make apply PROJECT=$(PROJECT)"

# ── Drift detector ────────────────────────────────────────────────────────────

build-detector:
	@echo "→ Authenticating Docker with Artifact Registry..."
	gcloud auth configure-docker $(REGION)-docker.pkg.dev --quiet
	@echo "→ Building drift-detector image (context = repo root)..."
	docker build \
	  -f scripts/drift-detector/Dockerfile \
	  --build-arg PROJECT_ID=$(PROJECT) \
	  -t $(REGISTRY):latest \
	  .
	@echo "→ Pushing to Artifact Registry..."
	docker push $(REGISTRY):latest
	@echo "✓  Pushed: $(REGISTRY):latest"

run-detector:
	@echo "→ Manually triggering drift detector for $(PROJECT)..."
	gcloud run jobs execute terraform-drift-detector \
	  --project=$(PROJECT) \
	  --region=$(REGION) \
	  --wait
	@echo "✓  Job complete — check email for results"

# ── Safety: destroy is disabled ──────────────────────────────────────────────

destroy:
	@echo ""
	@echo "❌  make destroy is DISABLED in this repo."
	@echo ""
	@echo "   To delete a resource intentionally:"
	@echo "   1. Remove 'prevent_destroy = true' from the resource lifecycle block"
	@echo "   2. Open a PR and get it reviewed + approved"
	@echo "   3. After merge: make apply PROJECT=$(PROJECT)"
	@echo "      (check-no-destroy.py will still block if the plan has deletes)"
	@echo "   4. Open a second PR to remove the resource block from .tf files"
	@echo ""
	@exit 1

# ── Help ─────────────────────────────────────────────────────────────────────

help:
	@echo ""
	@echo "Usage: make <target> PROJECT=<project-name>"
	@echo ""
	@echo "Targets:"
	@echo "  init             Initialise Terraform backend"
	@echo "  validate         Validate .tf syntax"
	@echo "  plan             Backup state, plan, check for destroys"
	@echo "  apply            Backup state, plan, safety check, apply"
	@echo "  import           Backup state, import resource, verify clean plan"
	@echo "  drift            Check for configuration drift (exit 2 = drift found)"
	@echo "  rollback         Restore state from a backup timestamp"
	@echo "  adopt            Full onboarding walkthrough for a new project"
	@echo "  build-detector   Build + push drift detector image to Artifact Registry"
	@echo "  run-detector     Manually trigger drift detector Cloud Run Job"
	@echo "  destroy          DISABLED — see instructions inside"
	@echo ""
	@echo "Examples:"
	@echo "  make plan    PROJECT=my-gcp-project"
	@echo "  make import  PROJECT=my-gcp-project RESOURCE=google_storage_bucket.my_bucket ID=my-bucket-name"
	@echo "  make rollback PROJECT=my-gcp-project BACKUP=20260619-143022"
	@echo ""
