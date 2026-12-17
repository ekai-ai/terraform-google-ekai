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
