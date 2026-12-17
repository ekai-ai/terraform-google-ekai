# Installs from before network.network existed have the VPC module without
# count. Without this, Terraform would destroy and recreate the VPC -- and
# with it the cluster and the database.
moved {
  from = module.vpc
  to   = module.vpc[0]
}
