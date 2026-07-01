# Stage 1: grab terraform binary from the official image
FROM hashicorp/terraform:1.9 AS terraform-bin

# Stage 2: runtime image
FROM python:3.12-slim

# Terraform binary
COPY --from=terraform-bin /bin/terraform /usr/local/bin/terraform

WORKDIR /app

# Python deps
COPY scripts/drift-detector/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# Detector script
COPY scripts/drift-detector/detect.py .

# Mirror repo structure so relative module paths (../../modules/) resolve correctly.
# Replace PROJECT_ID with your actual GCP project folder name.
# No terraform.tfvars — all vars passed as TF_VAR_* env vars by Cloud Run.
# No credentials/ — Cloud Run SA uses ADC.
ARG PROJECT_ID=my-gcp-project
COPY projects/${PROJECT_ID}/backend.tf          ./projects/${PROJECT_ID}/backend.tf
COPY projects/${PROJECT_ID}/main.tf             ./projects/${PROJECT_ID}/main.tf
COPY projects/${PROJECT_ID}/variables.tf        ./projects/${PROJECT_ID}/variables.tf
COPY projects/${PROJECT_ID}/outputs.tf          ./projects/${PROJECT_ID}/outputs.tf
COPY projects/${PROJECT_ID}/generated_imports.tf  ./projects/${PROJECT_ID}/generated_imports.tf
COPY projects/${PROJECT_ID}/generated_firewalls.tf ./projects/${PROJECT_ID}/generated_firewalls.tf
COPY modules/                                      ./modules/

ENV PYTHONUNBUFFERED=1

CMD ["python", "detect.py"]
