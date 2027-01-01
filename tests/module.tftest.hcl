mock_provider "aws" {
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111122223333:role/mock" }
  }
  mock_resource "aws_iam_instance_profile" {
    defaults = { arn = "arn:aws:iam::111122223333:instance-profile/mock" }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-00000000000000001", latest_version = 1 }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "111122223333" }
  }
  mock_data "aws_region" {
    defaults = { region = "eu-west-2" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
}

variables {
  name_prefix                     = "test-runner"
  vpc_id                          = "vpc-00000000000000000"
  subnet_ids                      = ["subnet-00000000000000001", "subnet-00000000000000002"]
  runner_token_ssm_parameter_name = "/test/runner-token"
  max_instances                   = 7
}

run "instances_require_imdsv2" {
  assert {
    condition = alltrue([
      for template in [aws_launch_template.manager, aws_launch_template.worker] :
      template.metadata_options[0].http_tokens == "required" && template.metadata_options[0].http_put_response_hop_limit == 1
    ])
    error_message = "Both launch templates must require IMDSv2 with a hop limit of 1."
  }
}

run "network_access_is_minimal" {
  assert {
    condition     = length(aws_security_group.manager.ingress) == 0
    error_message = "Nothing may connect to the manager."
  }

  assert {
    condition = alltrue([
      for rule in aws_security_group.worker.ingress :
      rule.from_port == 22 && rule.to_port == 22 && length(concat(coalesce(rule.cidr_blocks, []), coalesce(rule.ipv6_cidr_blocks, []), coalesce(rule.prefix_list_ids, []))) == 0 && rule.security_groups == toset([aws_security_group.manager.id])
    ]) && length(aws_security_group.worker.ingress) == 1
    error_message = "Workers must accept SSH from the manager and nothing else."
  }

  assert {
    condition = alltrue([
      for rule in aws_security_group.efs[0].ingress :
      rule.from_port == 2049 && rule.to_port == 2049 && length(concat(coalesce(rule.cidr_blocks, []), coalesce(rule.ipv6_cidr_blocks, []), coalesce(rule.prefix_list_ids, []))) == 0 && rule.security_groups == toset([aws_security_group.worker.id])
    ]) && length(aws_security_group.efs[0].ingress) == 1
    error_message = "The cache file system must accept NFS from workers and nothing else."
  }
}

run "max_instances_caps_every_layer" {
  assert {
    condition     = aws_autoscaling_group.worker.max_size == 7
    error_message = "max_instances must cap the worker group."
  }

  assert {
    condition = alltrue([
      for setting in ["concurrent", "  limit", "    max_instances"] :
      can(regex("(?m)^${setting} = 7$", local.config_toml))
    ])
    error_message = "max_instances must cap concurrent, limit and the autoscaler in config.toml."
  }
}

run "config_names_the_fleet" {
  assert {
    condition     = strcontains(local.config_toml, "name = \"${aws_autoscaling_group.worker.name}\"")
    error_message = "The autoscaler must manage the worker group."
  }

  assert {
    condition     = strcontains(local.config_toml, "BucketName = \"${aws_s3_bucket.cache[0].bucket}\"")
    error_message = "The runner must use the cache bucket the module creates."
  }

  assert {
    condition     = strcontains(local.config_toml, "token = \"__RUNNER_TOKEN__\"")
    error_message = "The rendered config must carry the placeholder, never a token."
  }
}

run "without_an_s3_cache" {
  variables {
    enable_s3_cache = false
  }

  assert {
    condition     = !strcontains(local.config_toml, "[runners.cache]") && length(aws_s3_bucket.cache) == 0
    error_message = "Turning the S3 cache off must remove both the bucket and its config."
  }
}

run "the_cache_bucket_can_be_destroyed_with_objects_in_it" {
  assert {
    condition     = aws_s3_bucket.cache[0].force_destroy
    error_message = "Destroying the fleet must not fail on leftover cache objects."
  }
}

run "the_manager_image_can_be_pinned" {
  variables {
    manager_ami_id = "ami-0123456789abcdef0"
  }

  assert {
    condition     = aws_launch_template.manager.image_id == "ami-0123456789abcdef0" && length(data.aws_ami.manager) == 0
    error_message = "A pinned image must be used as given, without looking up the newest."
  }
}

run "aws_launches_no_workers_of_its_own" {
  assert {
    condition     = contains(aws_autoscaling_group.worker.suspended_processes, "AZRebalance")
    error_message = "Rebalancing between zones must stay off."
  }
}

run "the_manager_role_is_limited_to_the_fleet" {
  assert {
    condition = alltrue([
      for statement in concat(data.aws_iam_policy_document.manager.statement, data.aws_iam_policy_document.manager_ssm.statement) :
      !contains(statement.resources, "*") if anytrue([
        for action in statement.actions :
        startswith(action, "ssm:GetParameter") || startswith(action, "kms:") || startswith(action, "ec2-instance-connect:") || startswith(action, "autoscaling:Set") || startswith(action, "autoscaling:Terminate")
      ])
    ])
    error_message = "Scaling, connecting, and reading parameters must name their resources."
  }

  assert {
    condition = alltrue([
      for statement in data.aws_iam_policy_document.manager.statement :
      { for condition in statement.condition : condition.variable => tolist(condition.values)[0] } == {
        "aws:ResourceTag/aws:autoscaling:groupName" = "test-runner-asg"
        "ec2:osuser"                                = "ubuntu"
      } if contains(statement.actions, "ec2-instance-connect:SendSSHPublicKey")
    ])
    error_message = "The manager must connect only to its own workers, as the worker user."
  }

  assert {
    condition     = !anytrue([for statement in data.aws_iam_policy_document.manager.statement : contains(statement.actions, "kms:Decrypt")])
    error_message = "The AWS-managed key needs no decrypt grant."
  }
}

run "a_customer_key_for_the_token_is_granted" {
  variables {
    runner_token_kms_key_arn = "arn:aws:kms:eu-west-2:111122223333:key/00000000-0000-0000-0000-000000000000"
  }

  assert {
    condition = anytrue([
      for statement in data.aws_iam_policy_document.manager.statement :
      contains(statement.actions, "kms:Decrypt") && contains(statement.resources, var.runner_token_kms_key_arn)
    ])
    error_message = "A caller's own key must be granted by its ARN."
  }
}

run "the_boot_script_is_quiet_and_pinned" {
  assert {
    condition     = !can(regex("(?m)^\\s*set\\s+(-[a-wyz]*x|-o\\s+xtrace)", base64decode(local.manager_user_data)))
    error_message = "The boot script must not trace: it handles the runner token."
  }

  assert {
    condition     = !can(regex("\\|\\s*(sudo\\s+)?(ba)?sh\\b", base64decode(local.manager_user_data)))
    error_message = "The boot script must not pipe a download into a shell."
  }

  assert {
    condition     = can(regex("(?m)^\\s*plugin = \"aws:[0-9]+\\.[0-9]+\\.[0-9]+\"$", local.config_toml))
    error_message = "config.toml must name an exact plugin version."
  }
}

run "a_manager_that_never_starts_is_not_kept" {
  assert {
    condition = alltrue([
      for hook in aws_autoscaling_group.manager.initial_lifecycle_hook :
      hook.default_result == "ABANDON" && hook.lifecycle_transition == "autoscaling:EC2_INSTANCE_LAUNCHING" && strcontains(base64decode(local.manager_user_data), "--lifecycle-hook-name '${hook.name}'")
    ]) && length(aws_autoscaling_group.manager.initial_lifecycle_hook) == 1
    error_message = "A launch hook the boot script completes must hold back a manager that hasn't started."
  }

  # `verify` exits 0 when it can't reach GitLab, and a certificate error says "is valid for".
  # The last line is the runner's own (19.7.0), for a certificate that names another host.
  assert {
    condition = [
      for line in [
        "Verifying runner... is valid                        correlation_id=1 runner=a",
        "Verifying runner... is alive                        correlation_id=1 runner=a",
        "Verifying runner... is not valid                    correlation_id=1 runner=a",
        "ERROR: Verifying runner... failed                   correlation_id=1 runner=a",
        "ERROR: Verifying runner... failed                   correlation_id=e40dc0e745054e6290b2540d91333a1f runner=aaaaaaaaa runner_name=t status=execute JSON request: execute request: couldn't execute POST against https://localhost:18503/api/v4/runners/verify: Post \"https://localhost:18503/api/v4/runners/verify\": tls: failed to verify certificate: x509: certificate is valid for example.com, *.example.com, not localhost",
      ] : can(regex(regex("(?m)^until .*gitlab-runner verify 2>&1 \\| .*grep -E '([^']+)'", base64decode(local.manager_user_data))[0], line))
    ] == [true, true, false, false, false]
    error_message = "The boot script must keep the manager only on the line that says GitLab accepted the token."
  }

  assert {
    condition     = length(aws_cloudwatch_metric_alarm.manager_missing) == 0 && length(aws_cloudwatch_metric_alarm.workers_never_idle) == 0
    error_message = "No alarms without somewhere to send them."
  }
}

run "alarms_watch_both_groups" {
  variables {
    alarm_actions = ["arn:aws:sns:eu-west-2:111122223333:alerts"]
  }

  assert {
    condition = (
      aws_cloudwatch_metric_alarm.manager_missing[0].dimensions.AutoScalingGroupName == aws_autoscaling_group.manager.name &&
      aws_cloudwatch_metric_alarm.workers_never_idle[0].dimensions.AutoScalingGroupName == aws_autoscaling_group.worker.name
    )
    error_message = "Each alarm must watch its own group."
  }
}

run "a_floating_plugin_version_is_refused" {
  command = plan

  variables {
    fleeting_plugin_version = "latest"
  }

  expect_failures = [var.fleeting_plugin_version]
}

run "a_worker_can_be_limited_to_one_job" {
  variables {
    worker_max_jobs = 1
  }

  assert {
    condition     = can(regex("(?m)^\\s*max_use_count = 1$", local.config_toml)) && can(regex("(?m)^\\s*capacity_per_instance = 1$", local.config_toml))
    error_message = "worker_max_jobs must reach max_use_count, and one job at a time must stay the default."
  }
}
