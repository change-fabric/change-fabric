variable "name_prefix" {
  type = string
}

variable "project_tag" {
  description = "Project tag value the cap budget filters on and the invoker role may launch."
  type        = string
}

variable "planned_limits_usd" {
  description = "Cap per month, keyed by the month's first day (YYYY-MM-DD)."
  type        = map(number)
}

variable "target_usd" {
  type = number
}

variable "operating_daily_usd" {
  type = number
}

variable "operating_monthly_usd" {
  type = number
}

variable "alert_email" {
  type = string
}
