# terraform-aws-gitlab-runner-fleet

A lean OpenTofu module for a **GitLab Runner fleeting fleet** on AWS: one
always-on manager plus **scale-to-zero spot workers** (the
`docker-autoscaler` executor with `fleeting-plugin-aws`). Purpose-built for the
phpboyscout ops account to replace `cattle-ops/gitlab-runner`, giving full
control over the levers that module hid: spot allocation strategy (no forced
`spot_instance_pools`), the workers' Docker install and disk size, an EFS and S3
cache layer, and no plan-time Lambda (so CI can plan and apply in separate jobs).

The design is spec 0015, *A hand-rolled terraform-aws-gitlab-runner-fleet
module*, in the `phpboyscout/infra` wiki. That project is private, so it is
named here rather than linked.

## Before you start

You need:

- **OpenTofu 1.11 or later** for the example below, which keeps the token out of
  the state. The module itself supports older versions.
- **A VPC with DNS resolution and DNS hostnames switched on.** Workers need both
  to mount the EFS cache.
- **Subnets with a way out to the internet**, at most one per availability zone.
  The manager and the workers get no public address of their own, so use public
  subnets that assign one automatically, or private subnets behind a NAT gateway.
- **A runner token from GitLab.** In your group, open **Build > Runners**, choose
  **Create group runner**, and decide there which jobs it takes: by tag, or
  untagged ones too. Copy the token, which starts `glrt-`. GitLab shows it only
  for a short time.

## Usage

Save this as `main.tf`:

```hcl
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = "eu-west-2"
}

variable "vpc_id" {
  type = string
}

variable "subnet_ids" {
  type = list(string)
}

variable "runner_token" {
  type      = string
  ephemeral = true # keeps the token out of the state and plan files
}

resource "aws_ssm_parameter" "runner_token" {
  name             = "/ci/gitlab-runner-token" # must start with a slash
  type             = "SecureString"
  value_wo         = var.runner_token
  value_wo_version = 1 # raise this to store a new token
}

module "runner_fleet" {
  source  = "gitlab.com/phpboyscout/gitlab-runner-fleet/aws"
  version = "~> 0.4.0" # pre-1.0, a minor release may break: take patches only

  name_prefix                     = "ci-runner"
  vpc_id                          = var.vpc_id
  subnet_ids                      = var.subnet_ids
  runner_token_ssm_parameter_name = aws_ssm_parameter.runner_token.name

  max_instances = 4 # the most workers, and the most jobs, at once
}
```

Set the token in your shell rather than in a file, then plan:

```sh
export TF_VAR_runner_token='glrt-...'
export TF_VAR_vpc_id='vpc-...'
export TF_VAR_subnet_ids='["subnet-...", "subnet-..."]'
tofu init
tofu plan
```

Once you apply it, you pay for the manager all the time, along with its disk and
whatever the caches hold. You pay for workers only while they exist.

### If your account encrypts disks with its own key

Set `ebs_kms_key_arn` to that key's ARN. Without it, AWS stops the instances as
they launch, with `Client.InvalidKMSKey.InvalidState`. The module gives the key to
Auto Scaling's own role, which AWS creates with an account's first Auto Scaling
group. In an account that has never had one, create the role first:

```sh
aws iam create-service-linked-role --aws-service-name autoscaling.amazonaws.com
```

## Check that it works

- The runner shows as online under **Build > Runners** in your group.
- A job that the runner accepts starts a worker. The first job waits while the
  worker boots.
- Ten minutes after its last job, the worker is removed. `idle_time` changes that.

If the runner never comes online, open a Session Manager session on the manager
and read `/var/log/cloud-init-output.log`.

To use a new token, store it in the parameter and then replace the manager
instance, which reads the token only when it boots.

## Inputs and outputs

Every input and output, with its default, is in the generated tables in the
[README](https://gitlab.com/phpboyscout/iac/terraform-aws-gitlab-runner-fleet/-/blob/main/README.md#inputs).

## Jobs share a worker

By default a worker runs up to 100 jobs, one after another, from any project the
runner serves. Job containers are privileged, so a job can take over its worker
and read the secrets of the jobs that run there after it. Use the default only
if you trust every project that can use the runner.

To give every job its own worker, set both of these:

```hcl
worker_max_jobs       = 1
capacity_per_instance = 1
```

Each job then waits for a new worker to start, and starts without the images and
Rust cache that earlier jobs left on the disk. Jobs still share the S3
and EFS caches, which are on by default.

## Further reading

The blog carries a curated route through this subject: **[Infrastructure with AWS and OpenTofu](https://phpboyscout.uk/topics/infrastructure/)** collects
everything written about it, ordered so you can start at the beginning rather
than newest-first.

!!! tip "Ask phpbotscout"

    ![phpbotscout](https://phpboyscout.uk/images/projects/logo-phpbotscout.png){ width="84" align=left style="border-radius:10px;margin-right:1rem" }

    He answers questions about the projects over on the Discord, citing the docs
    where they already cover it, and offering to raise an issue where they don't.
    Bring a bug, an idea, or a questionable engineering decision.

    [Join the Discord](https://discord.gg/mQzGbmGyzZ){ .md-button .md-button--primary }
