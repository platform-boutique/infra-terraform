region      = "us-east-1"
domain_name = "platform-demo.click"
name        = "platform-demo"

# Observability storage (INFRA-PLAN OB-8): stage and prod each have their own buckets, per backend. The backends keep 7 days; the buckets
# expire objects after 14 as a safety net while the cluster is off.
observability_stacks      = ["stage", "prod"]
observability_backends    = ["mimir-blocks", "mimir-ruler", "mimir-alertmanager", "loki", "tempo", "pyroscope"]
observability_expiry_days = 14
