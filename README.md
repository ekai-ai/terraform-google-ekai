# terraform-google-ekai

Deploy Ekai into **your own GCP project**. One script provisions the VPC, a
GKE cluster, Cloud SQL (PostgreSQL), in-cluster Redis/Neo4j, ArgoCD,
and the `ekai-saas` Helm chart — everything needed for a working Ekai install.

For how this repo is structured internally (why there are 2 Terraform
applies, the module layout), see [ARCHITECTURE.md](https://github.com/ekai-ai/terraform-google-ekai/blob/main/ARCHITECTURE.md). This
doc only covers deploying it. Prefer consuming it directly as a module
instead of `self-deploy.sh`? See
[Using this as a Terraform Registry module](#using-this-as-a-terraform-registry-module)
below.

## Prerequisites

- [gcloud CLI](https://cloud.google.com/sdk/docs/install), authenticated
  (`gcloud auth login`) — see [PERMISSIONS.md](https://github.com/ekai-ai/terraform-google-ekai/blob/main/PERMISSIONS.md) for exactly
  what this identity needs
- [Terraform](https://developer.hashicorp.com/terraform/install) >= 1.9
- `kubectl`, `jq`, `curl`, `dig`
- A domain you can either delegate a subdomain of to Cloud DNS, or that
  already has a Cloud DNS managed zone

## Network Requirements

Only relevant if your GCP project sits behind a restrictive egress firewall (a
Shared VPC / hub-and-spoke setup, or an upstream corporate firewall). Give this
list to whoever manages that firewall before deploying — otherwise the GKE
nodes never finish joining, or Helm releases hang until Terraform times out.
Running `self-deploy.sh` from a VM *inside* that same restricted network? Then
both lists apply to that one firewall, not just the cluster's.

**Machine running `self-deploy.sh`:** `*.googleapis.com`, `github.com`,
`raw.githubusercontent.com`, `codeload.github.com`, `registry.terraform.io`,
`releases.hashicorp.com`, `licensing.ekai.ai`, plus the Helm chart repos:
`argoproj.github.io`, `charts.jetstack.io`, `charts.external-secrets.io`,
`kubernetes.github.io`, `kedacore.github.io`, `stakater.github.io`,
`emberstack.github.io`, `helm.neo4j.com`, `registry-1.docker.io`.

**The GKE cluster (nodes + pods):**

| Destination | Port | Why |
| --- | --- | --- |
| The GKE control plane endpoint (the IP printed after cluster creation) | HTTPS 443, TCP 8132 (Konnectivity proxy, if used) | Google's documented minimum for any GKE cluster ([source](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/firewall-rules)) |
| `*.googleapis.com` (or the `restricted.googleapis.com` VIP, `199.36.153.4/30`) | HTTPS 443 | Private Google Access — nodes have no external IP, so this is how they reach Secret Manager, Cloud DNS and Cloud Logging/Monitoring ([source](https://docs.cloud.google.com/vpc/docs/configure-private-google-access)) |
| `quay.io`, `ghcr.io`, `registry.k8s.io`, `docker.io` | HTTPS 443 | Container images for ArgoCD/cert-manager, External Secrets/Reloader/KEDA, nginx-ingress, and Redis/Neo4j/Reflector respectively |
| `public.ecr.aws` | HTTPS 443 | The `ekai-saas` Helm chart + every app image |
| `licensing.ekai.ai` | HTTPS 443 | Backend pod's own runtime license checks (not just the installer) |
| `acme-v02.api.letsencrypt.org` | HTTPS 443 | cert-manager's wildcard cert issuance (`tls.source = "letsencrypt"` only) |
| `api.github.com` | HTTPS 443 | GitHub code sync |

Only if you fill in the optional AWS-SES placeholders in the customer
secret: `email.<region>.amazonaws.com` (your own SES credentials) — skip
if you leave those `REPLACE_ME`.

## Network

By default Terraform creates the VPC: a subnet with secondary ranges for pods
and services (`subnet_cidr`, `pods_cidr`, `services_cidr`), a Cloud Router
with Cloud NAT, and Cloud SQL's private services access connection.

To use a VPC you already have instead, set `network` and leave the three
CIDRs unset:

```hcl
network = {
  project_id          = "corp-host"     # optional: the VPC's project; another project makes it a Shared VPC
  network             = "corp-vpc"
  subnetwork          = "gke-us-east1"  # in `region`
  pods_range_name     = "gke-pods"      # the subnet's secondary ranges
  services_range_name = "gke-services"
  psa_range_name      = "google-managed-services-corp-vpc" # optional
}
master_ipv4_cidr_block = "172.16.8.0/28" # has to be free in the VPC and what it peers with
```

Nothing in the network is created or changed. It has to have:

- the subnet in `region`, with both secondary ranges. Each node takes a /24 of
  the pods range: with `max_nodes` per zone in 3 zones plus one upgrade surge
  node per zone, that's `(max_nodes + 1) * 3` /24s (a /19 for the default 5).
- a private services access connection (Cloud SQL and Filestore go in its
  ranges; `psa_range_name` picks one). If there isn't one yet:
  `gcloud compute addresses create google-managed-services-corp-vpc --global --purpose=VPC_PEERING --prefix-length=20 --network=corp-vpc --project=corp-host`, then
  `gcloud services vpc-peerings connect --service=servicenetworking.googleapis.com --ranges=google-managed-services-corp-vpc --network=corp-vpc --project=corp-host`.
- a way out for the nodes, which have no public addresses: normally Cloud NAT
  for the subnet's region.
- a `master_ipv4_cidr_block` no other cluster or range in it uses. The default,
  172.16.0.0/28, is often taken in a VPC that already has a GKE cluster.

`self-deploy.sh` gives the deployer SA `roles/compute.networkUser` on that one
subnet (it doesn't get the network-creating roles at all), and
`scripts/preflight.sh` checks all of the above before anything is created.
These settings are for a new install: changing them on an existing one
recreates the cluster and the database.

### Shared VPC

With `network.project_id` set to a host project, a Shared VPC Admin of the
host project has to have:

- enabled it as a host project and attached this project to it
  (`gcloud compute shared-vpc enable corp-host`,
  `gcloud compute shared-vpc associated-projects add <project_id> --host-project=corp-host`)
- enabled `container.googleapis.com`, `compute.googleapis.com` and
  `servicenetworking.googleapis.com` in the host project
- created the private services access connection above in the host project
  (needs `roles/compute.networkAdmin` there, or Owner/Editor)
- decided how GKE gets firewall rules for load balancers (nginx ingress is
  one). GKE creates them in the host project only if its service agent is
  allowed to; otherwise it reports the rules it needs as events
  (`kubectl get events -A | grep -i firewall`) and an admin creates them. To
  allow it, a custom role as Google's guide suggests (preflight prints these
  commands with your project number filled in):

  ```
  gcloud iam roles create ekaiGkeFirewall --project=corp-host --title='GKE firewall rules' \
    --permissions=compute.firewalls.create,compute.firewalls.delete,compute.firewalls.get,compute.firewalls.list,compute.firewalls.update,compute.networks.updatePolicy
  gcloud projects add-iam-policy-binding corp-host --condition=None --role=projects/corp-host/roles/ekaiGkeFirewall \
    --member=serviceAccount:service-<project_number>@container-engine-robot.iam.gserviceaccount.com
  ```

`self-deploy.sh` then makes the grants Google's guide lists, as your account:
`roles/compute.networkUser` on the subnet for the deployer SA, GKE's service
agent and the Google APIs service agent, and
`roles/container.hostServiceAgentUser` on the host project for GKE's service
agent. If your account can't, it prints the commands for the network's admin
and stops. `self-deploy-destroy.sh` removes the deployer SA's grant along
with the SA, but never the service agents' grants: they belong to the
project, and every cluster in it on this network needs them. When no other
cluster in the project uses the network, it prints the commands for the
network's admin to remove the ones `self-deploy.sh` made.

Google's guides: [GKE with Shared VPC](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/cluster-shared-vpc),
[Cloud SQL private services access](https://docs.cloud.google.com/sql/docs/postgres/configure-private-services-access),
[Filestore CSI driver with Shared VPC](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/persistent-volumes/filestore-csi-driver).

## Deploy

```bash
git clone https://github.com/ekai-ai/terraform-google-ekai.git
cd terraform-google-ekai
cp env/customer.tfvars env/<name>.tfvars
```

`<name>` is your choice (e.g. client name) — it's both the filename and the
argument to `self-deploy.sh` below. Set `env` inside the file to the same
value. Don't edit `env/customer.tfvars` directly — it's the shared template.

Prefer JSON? `env/<name>.tfvars.json` works too — same keys, Terraform's
[JSON variables format](https://developer.hashicorp.com/terraform/language/values/variables#variable-definitions-tfvars-files)
(`{"project_id": "my-project", "manage_dns_zone": true, ...}`). The scripts
read whichever of the two exists; don't keep both. They read it through
Terraform itself, so defaults and validation are exactly what the apply
sees.

**Required:** edit `env/<name>.tfvars` and set at minimum `project_id`,
`region`, `env`, `dns_zone`, and `acme_email` unless you bring your own
certificate (see [TLS certificate](#tls-certificate)). `self-deploy.sh`
stops on placeholder values before it creates anything.
Every variable has an inline comment; worth a second look before your first
deploy:

| Variable | What it controls |
|---|---|
| `project_id` | GCP project everything is created in |
| `region` | GCP region everything is created in |
| `env` | Unique name embedded in every resource this creates — must be unique per deployment |
| `dns_zone` | Domain this deploys under (`portal.<dns_zone>`, `argocd.<dns_zone>`, ...) |
| `acme_email` | Email for Let's Encrypt certificate notifications — cert-manager's ACME account registration fails without a real one |
| `tls` | Where the wildcard certificate comes from — Let's Encrypt (default), GCP Secret Manager, or PEM files. See [TLS certificate](#tls-certificate) |

Full reference (every variable, every default): [ARCHITECTURE.md](https://github.com/ekai-ai/terraform-google-ekai/blob/main/ARCHITECTURE.md),
`variables.tf` and `cicd/variables.tf` — or the Terraform Registry's
auto-generated Inputs page, once this is published there (see
[below](#using-this-as-a-terraform-registry-module) — not done yet).

```bash
./scripts/self-deploy.sh <name>
```

The argument to `self-deploy.sh` must match the settings filename in `env/`
(without `.tfvars`/`.tfvars.json`) — i.e. whatever you named the copy
above. Use a real, unique `env` value if you're deploying more than once — every GCP resource
this creates embeds `env` in its name, so re-running with the same value
modifies the *same* infrastructure rather than creating a second one.

`self-deploy.sh` first runs `./scripts/preflight.sh <name>` and stops if it
fails. Preflight changes nothing: it checks the settings (every Terraform
validation, no `REPLACE_ME` left), the tools and Terraform version, that
gcloud is logged in with access to `project_id`, that `region` exists, and
lists the APIs that still need enabling. Run it on its own any time.

After that, it enables the required GCP APIs, creates the scoped deployer
Service Account Terraform needs, then runs both `terraform apply`s for you
after one confirmation (it creates real, billable GCP resources).

## TLS certificate

ArgoCD and the app are served over HTTPS with one wildcard certificate for
`*.<dns_zone>`. By default cert-manager gets it from Let's Encrypt and renews
it (needs `acme_email` and the DNS delegation below). To use your own
certificate instead, set `tls` in your settings; cert-manager isn't installed
then and `acme_email` isn't needed.

The certificate must cover `*.<dns_zone>`, or every hostname this serves:
`portal`, `backend`, `erd` and `argocd` under `dns_zone` (plus
`argocd_ingress_host` if you changed it). Preflight checks that, the expiry,
that the key matches and is unencrypted, and the intermediate chain, without
printing the key.

**From GCP Secret Manager** — one secret holding the certificate, its
intermediates and the unencrypted private key, in PEM:

```bash
cat server.crt intermediate.crt server.key | gcloud secrets create ekai-wildcard-tls --data-file=- --project=<project>
```

```hcl
tls = {
  source = "secret_manager"
  secret = "ekai-wildcard-tls"
  # key_secret     = "ekai-wildcard-tls-key" # the key in a secret of its own instead
  # secret_project = "my-certs-project"      # secrets in another project
}
```

The External Secrets Operator copies it into the cluster and re-reads it every
hour, so renewing is adding a new secret version. In `project_id` ESO can
already read it. In another project, Terraform grants ESO
`secretmanager.secretAccessor` on just those secrets; for that,
`self-deploy.sh` gives the deployer `secretmanager.admin` on those secrets
only (your account needs to be able to set IAM policy on them), and
`self-deploy-destroy.sh` removes it again.

**From files** — paths relative to the repo root (`env/*.crt`, `env/*.key`
and `env/*.pem` are gitignored):

```hcl
tls = {
  source    = "file"
  cert_file = "env/<name>.crt" # certificate, then intermediate(s)
  key_file  = "env/<name>.key" # unencrypted private key
}
```

Terraform writes the secret itself, so the private key also ends up in the
Terraform state (in the state bucket). Nothing renews it: replace the files
and re-run `self-deploy.sh`. The plan warns when it expires within 30 days.

Have a `.pfx`/`.p12`? Convert it first:

```bash
openssl pkcs12 -in cert.pfx -nokeys -out server.crt   # certificate + chain
openssl pkcs12 -in cert.pfx -nocerts -nodes -out server.key
```

**Switching an existing install from Let's Encrypt** to your own certificate:
the apply removes cert-manager, but not the certificate it issued (the
`tls_secret_name` Secret in the `cert-manager` namespace), which reflector
would keep copying. `self-deploy.sh` deletes it once your certificate is in
the cluster. Applying the module yourself? Delete it by hand after the apply:
`kubectl delete secret <tls_secret_name> -n cert-manager`.

`enable_cert_manager` is deprecated. Leave it unset. `false` still means no
cert-manager and a TLS secret named `tls_secret_name` that you create
yourself in `argocd`, `ekai-saas` and `ingress-nginx`.

## After a successful deploy

Check the ArgoCD URL/password, Cloud DNS nameservers, portal URL, and app
secret's name:

```bash
terraform output -C examples/self-deploy/root
terraform output -C examples/self-deploy/cicd
```

## Upgrading an install that still has MinIO

Earlier versions deployed MinIO for file storage; it's gone now. Re-running
`./scripts/self-deploy.sh <name>` on such an install **deletes the `minio`
namespace, its PVCs and their disks** — files stored in MinIO are lost, by
design. The same run also removes the leftover `USE_MINIO=true`, `MINIO_*` and
`EKAI_BUCKET` settings from the app's Secret Manager secret (it's created once
and never overwritten, so they'd otherwise keep pointing at the deleted
service).

Consuming this as a Terraform module instead of running `self-deploy.sh`? Do
that last part by hand: add a new version of the secret named by the
`app_secret_name` output, without `MINIO_ENDPOINT_URL`, `MINIO_ACCESS_KEY`,
`MINIO_SECRET_ACCESS_KEY` and `EKAI_BUCKET`, and with `USE_MINIO` set to
`"false"`.

## Tearing down

```bash
./scripts/self-deploy-destroy.sh <name>
```

Destroys everything this created, with confirmation prompts at each
destructive stage. Safe to re-run if it fails partway.

**Lost `env/`?** `init-state-backend.sh` (run by `self-deploy.sh`) copies
the settings file, and a `tls.source = "file"` certificate, into the state
bucket under `<env>/settings/` on every run. When `env/<name>.tfvars(.json)`
is missing, `self-deploy-destroy.sh` asks for the project ID, finds the state
bucket (`ekai-terraform-state-<env>-<project_id>`, or the only one in the
project with a settings copy; it asks when it can't tell, e.g. with
`state_bucket_name` set), then restores the settings, the certificate and
both backend files from there before continuing. The copy is as current as the
last `self-deploy.sh` run: re-run it after editing the settings by hand.

## Troubleshooting

**`invalid_grant` / `reauth related error` from gcloud/Terraform** — your
*base* gcloud credentials need re-authentication, before the script even
gets to creating anything. Run `gcloud auth login` again (or
`gcloud auth application-default login` if the error is specifically about
Application Default Credentials), then re-run `self-deploy.sh`.

**`iam.disableServiceAccountKeyCreation` policy error when creating the
deployer key** — your GCP organization has an org policy blocking
downloadable Service Account keys entirely. This script's auth approach
needs that constraint disabled for the target project (or ask your GCP org
admin to grant an exception) — Workload Identity Federation would be the
alternative, but isn't supported by this script.

**ArgoCD `terraform apply` in `examples/self-deploy/cicd` can't connect**
— the ArgoCD Terraform provider connects via
`kubectl port-forward svc/argocd-server -n argocd 8080:80`, which
`self-deploy.sh` starts and tears down automatically. If you're running the
`cicd` apply manually (not via the script), start that port-forward
yourself first.

**`Error acquiring the state lock`** — a previous apply/destroy crashed or
got interrupted after taking the lock but before releasing it (the state
file itself may already be fully up to date). Confirm nothing is actually
still running, then `terraform force-unlock <lock ID>` (the ID is printed
in the error) from whichever directory the error came from.

**`deployer service account ... not found` from `self-deploy-destroy.sh`,
even though `self-deploy.sh` was run for that env** — your active `gcloud`
identity is probably stuck as the deployer SA itself, left over from an
interrupted prior run (it can't describe itself). Check with
`gcloud config get-value account`; if it shows
`ekai-terraform-<env>@...` instead of your own account, run
`gcloud config set account <your-account>` and retry.

**Lost `env/<name>.tfvars`** — see "Lost `env/`?" under
[Tearing down](#tearing-down).

## Using this as a Terraform Registry module

**Not published yet** — connecting a repo to the Terraform Registry for
the first time is a one-time manual step (sign in to
[registry.terraform.io](https://registry.terraform.io) with the `ekai-ai`
org's GitHub account, then publish this repo through the UI) that hasn't
been done. Nothing below works until it has. Once it is, publishing a new
version just needs a semver tag pushed (`git tag vX.Y.Z && git push origin
vX.Y.Z`) — no further manual registry step after the first one.

```hcl
module "infra" {
  source  = "registry.terraform.io/ekai-ai/ekai/google"
  version = "~> 0.1"

  region = "us-east1"
  env    = "acme"
  # ...every variable in variables.tf
}

module "cicd" {
  source  = "registry.terraform.io/ekai-ai/ekai/google//cicd"
  version = "~> 0.1"
  # ...every variable in cicd/variables.tf, plus the values module.infra
  # exports that cicd needs (see examples/self-deploy/cicd/main.tf for
  # exactly which — with a registry module you'd normally wire these with
  # module.infra.X directly if both modules live in the same config, instead
  # of examples/self-deploy's terraform_remote_state indirection, which only
  # exists because self-deploy.sh's 2-apply split needs an actual state
  # boundary between them)
}
```

See [ARCHITECTURE.md](https://github.com/ekai-ai/terraform-google-ekai/blob/main/ARCHITECTURE.md) for why this is 2 separate applies
and the full module layout.
