# Terraform: the AWS environment

A highly available platform foundation in `us-east-1`, zones `a`, `b` and `c`:

- **Network:** one VPC (10.0.0.0/16), per zone one public and one private /24 subnet and one NAT gateway, and a gateway endpoint for S3.
  Only the load balancer (and the NAT gateways) sit in the public subnets.
- **Cluster:** EKS 1.36 with Cilium as an overlay network (no AWS VPC CNI, no kube-proxy), three Spot node pools (prod 3 nodes, nonprod 2, platform 2),
  CoreDNS and the EBS CSI driver.
- **Databases:** RDS for PostgreSQL in the private subnets for Backstage and dev; stage and prod are switched on later (Backstage and prod Multi-AZ); each password is kept (and rotated) by RDS in Secrets Manager.
- **Caches:** one ElastiCache Serverless (Valkey) cache for dev (stage and prod later), with its own user. Databases and caches admit only the node pool that uses them.
- **Front door:** an ALB, owned by Terraform, serving HTTPS for `platform-demo.click` (free ACM certificate, DNS records for each UI) and forwarding to the node ports of the two Istio gateways (prod shop, everything else).

Everything in AWS is a Terraform resource, so `terraform destroy` leaves nothing behind that you would have to delete in the console.
The pages: [Architecture](architecture.md), [The ALB and the Gateway](alb-and-gateway.md), [Secrets and the database](secrets.md), [The pipeline](pipeline.md), [Operations](operations.md).
