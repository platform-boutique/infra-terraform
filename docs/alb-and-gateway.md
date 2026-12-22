# The ALB and the Gateway

The requirement: every AWS resource must be managed by Terraform, so nobody has to clean up load balancers in the console. A Gateway API
`Gateway` on EKS normally makes a *controller* create a load balancer. Here it does not, by design:

```text
Terraform:   ALB :443 (TLS ends here, ACM certificate; :80 redirects)
               |- host shop.platform-demo.click  ->  target group platform-demo-gw-prod   (instances, :30080)
               |- every other request            ->  target group platform-demo-gw-other  (instances, :30081)
Kubernetes:  two Istio gateways (Service type NodePort: prod 30080, other 30081)  ->  Gateway / HTTPRoute  ->  Services
             AWS Load Balancer Controller: TargetGroupBinding registers the nodes of the gateway's pool in its target group
```

- Cilium's own Gateway API support is off. The Istio gateways are reached on fixed node ports and their Services are never of type
  `LoadBalancer`.
- The ALB, its listeners and host rule, both target groups and every security group rule are in `modules/alb`. The Load Balancer
  Controller (Helm repository) only registers and deregisters nodes: it finds a target group by its name and creates nothing.
- Targets are **instances**, not pods: with Cilium as an overlay, pod addresses are not routable in the VPC.

## What the Helm repository must match

Names, node ports and hosts are `gateways` in `stacks/platform/platform.auto.tfvars`; `platform-gateway` must use the same.

| Gateway | Target group | Node port | Hosts | Targets |
|---|---|---|---|---|
| `prod` | `platform-demo-gw-prod` | 30080 | `shop.platform-demo.click` | nodes of the `prod` pool |
| `other` | `platform-demo-gw-other` | 30081 | every other host | nodes of the `platform` pool |

The Load Balancer Controller runs as `kube-system/aws-load-balancer-controller` with the role of the output
`load_balancer_controller_role_arn` (`platform-demo-load-balancer-controller`): describe calls, and registering targets in these two target
groups. It runs on the node network and cannot reach the instance metadata service, so it gets the region and finds the VPC by its tag
`Name=platform-demo`. The control plane reaches its webhooks on TCP 9444, and istiod's on TCP 15017 (node security group rules,
`modules/eks-cluster`).

The health check of each target group asks `/` on the node port and accepts any answer below 500 (a gateway answers 404 where no route
matches). Until the gateways exist and the controller has registered nodes, the ALB answers `503`.

## Domain and TLS

- The ALB serves **HTTPS** on 443 with the ACM certificate for `platform-demo.click`, `*.platform-demo.click` and `*.shop.platform-demo.click` (`stacks/foundation`; a wildcard covers one label, so the second name does not cover `dev.shop.`); port 80 only
  redirects to HTTPS. Both ports admit only `alb_allowed_cidrs`. TLS ends at the ALB; from there to the nodes it is plain HTTP inside the VPC,
  so the Istio gateways need only an **HTTP** listener (no certificate Secret in the cluster).
- Every UI and every shop has a host name (`argocd.`, `backstage.`, `grafana.`, `dex.`, `shop.` for prod, `dev.shop.`, `stage.shop.platform-demo.click`):
  an alias record in the domain's hosted zone pointing at the ALB (`modules/dns`). The platform's routes are host-based, so they match.
- The hosted zone and the certificate are looked up, never created by the platform stack, so `terraform destroy` of the platform leaves
  the domain, the zone ($0.50 a month) and the certificate (free) alone.

## Guarding against load balancers made behind Terraform's back

Anyone can still create a Service of type `LoadBalancer` in the cluster, and EKS would then create a Classic Load Balancer for it, which
Terraform does not know about and which blocks `terraform destroy` of the VPC. A Kyverno policy that denies Services of type
`LoadBalancer` in every namespace closes this; see the Helm repository's policies.

## Pods reach the platform's own host names through the ALB

Argo CD and Backstage talk to Dex at its public address, `https://dex.<domain>`. From a pod that goes out through a NAT gateway and back in through the ALB, so the ALB's security group also admits the NAT gateways' public addresses on port 443 (`internal_cidrs` of `modules/alb`, filled from `module.network.nat_public_ips`), not only your own address. Without that, single sign-on cannot work.
