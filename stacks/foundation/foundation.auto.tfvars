region      = "us-east-1"
domain_name = "platform-demo.click"
name        = "platform-demo"

# Observability storage (INFRA-PLAN OB-8): stage and prod each have their own buckets, per backend. The backends keep 3 days; the buckets
# expire objects after 5 as a safety net while the cluster is off.
# Bucket names are <name>-obs-<stack>-<backend>-<suffix>. Keep equal in stacks/platform and in the Helm repository.
observability_bucket_suffix = "7211f98b"

observability_stacks      = ["stage", "prod"]
observability_backends    = ["mimir-blocks", "mimir-ruler", "mimir-alertmanager", "loki", "tempo", "pyroscope"]
observability_expiry_days = 5
