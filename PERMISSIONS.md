# Permissions

`self-deploy.sh` / `self-deploy-destroy.sh` run as two identities.

## 1. Bootstrapping identity (you — `gcloud auth login`, or a service account)

Enables APIs, creates the deployer SA, grants it project roles, sets up the
Terraform state bucket. Never runs `terraform apply`. Grant it:

```
roles/serviceusage.serviceUsageAdmin      # enable required APIs
roles/iam.serviceAccountAdmin             # create/delete the deployer SA
roles/iam.serviceAccountKeyAdmin          # create/delete its keys (serviceAccountAdmin doesn't cover keys)
roles/resourcemanager.projectIamAdmin     # grant the deployer SA its project roles
roles/storage.admin                       # create/manage the state bucket
```

`resourcemanager.projectIamAdmin` is project-wide. An IAM condition
(`modifiedGrantsByRole`) can limit which roles it grants, but that doesn't
help here: the deployer SA itself gets Project IAM Admin, so it can still
grant any role.

With `tls.source = "secret_manager"` and the secret(s) in another project
(`tls.secret_project`), it also has to be able to set IAM policy on those
secrets: `self-deploy.sh` grants the deployer `roles/secretmanager.admin` on
them (or prints the `gcloud secrets add-iam-policy-binding` commands for
someone who can).

## 2. Deployer SA (`ekai-terraform-<env>@<project>.iam.gserviceaccount.com`)

Created by the bootstrapping identity; runs Terraform for everything else.
Auto-granted by `self-deploy.sh` (`PROJECT_ROLES`) — nothing to configure,
reference only:

```
roles/compute.networkAdmin
roles/servicenetworking.networksAdmin
roles/container.admin
roles/cloudsql.admin
roles/dns.admin
roles/secretmanager.admin
roles/artifactregistry.admin
roles/iam.serviceAccountAdmin
roles/iam.serviceAccountUser
roles/resourcemanager.projectIamAdmin
```

Only for `tls.source = "secret_manager"` with the secret(s) in another
project: `roles/secretmanager.admin` on those secrets only, nothing else in
that project. Terraform needs it to grant ESO's service account
`roles/secretmanager.secretAccessor` on them. No predefined role is narrower
for setting a secret's IAM policy, and on a single secret admin allows
nothing that permission doesn't already (it can grant any role on the
secret). `self-deploy-destroy.sh` removes it after the destroy.

Also `roles/storage.admin` on the state bucket only (`self-deploy-destroy.sh`
deletes the bucket itself). Besides the Terraform state, that bucket holds the
copy of the settings `init-state-backend.sh` (run by `self-deploy.sh`) keeps
under `<env>/settings/`: the whole settings file, with whatever secrets it has
(`argocd_admin_password_hashed`, if set), and with `tls.source = "file"` the
certificate and its private key. Anyone who can read the bucket can read
those (the state already holds the same values), so keep its access to the
deployer SA and the people who deploy.

With your own VPC (`network.network`), the first two aren't granted: nothing
in the network is created. Instead the deployer SA gets
`roles/compute.networkUser` on your subnet only, which also covers reading it.

## 3. Your own VPC or Shared VPC (`network`)

Made by `self-deploy.sh` as the bootstrapping identity, on the network's
project (the host project for a Shared VPC):

| Member | Role | Where | When |
|---|---|---|---|
| deployer SA | `roles/compute.networkUser` | the subnet | always |
| `service-<project_number>@container-engine-robot.iam.gserviceaccount.com` | `roles/compute.networkUser` | the subnet | Shared VPC |
| `<project_number>@cloudservices.gserviceaccount.com` | `roles/compute.networkUser` | the subnet | Shared VPC |
| `service-<project_number>@container-engine-robot.iam.gserviceaccount.com` | `roles/container.hostServiceAgentUser` | host project | Shared VPC |

So the bootstrapping identity also needs to set IAM on the subnet
(`compute.subnetworks.setIamPolicy`, e.g. Compute Network Admin or Shared VPC
Admin) and, for a Shared VPC, on the host project (Project IAM Admin). Without
it, `self-deploy.sh` prints the commands for whoever has it. The firewall role
for GKE in a Shared VPC is the host project admin's call -- see "Shared VPC"
in README.md.

`self-deploy-destroy.sh` removes only the deployer SA's grant, along with the
SA. The service agents' grants are shared by every cluster in the project on
that network, so it never removes them; when no other cluster uses the
network, it prints the commands to remove the ones `self-deploy.sh` made.

## 4. Workload identities the deploy creates (TLS-related)

- cert-manager (`cert-manager-<env>`): `roles/dns.admin` on the project, for
  DNS-01. Only with `tls.source = "letsencrypt"`.
- ESO (`eso-<env>`): `roles/secretmanager.secretAccessor` on the project (it
  reads the app secret, and a TLS secret in `project_id`). For a TLS secret in
  another project, `secretAccessor` on those secrets only.
