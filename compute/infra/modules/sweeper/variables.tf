variable "name" {
  type = string
}

variable "project_tag" {
  description = "Only resources with this Project tag are stopped, terminated or scaled to zero."
  type        = string
}

variable "channels" {
  description = "Channels this sweeper serves. Informational: it sweeps every channel under the project tag."
  type        = list(string)
}

variable "schedule_expression" {
  type = string
}

variable "schedule_timezone" {
  type = string
}

variable "invoker_role_name" {
  type = string
}

variable "invoker_role_arn" {
  type = string
}

variable "deny_policy_arn" {
  type = string
}

variable "stop_topic_arn" {
  description = "Budget alerts on this topic make the sweeper engage the kill switch before it tears down."
  type        = string
}

variable "metric_namespace" {
  type    = string
  default = "ChangeFabric/Compute"
}
