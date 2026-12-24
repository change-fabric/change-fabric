variable "account_id" {
  description = "The change-fabric account. The provider refuses any other."
  type        = string
  default     = "554340864373"
}

variable "alert_email" {
  description = "Address that receives budget, kill-switch and sweeper mail. Passed by scripts/gate_infra_plan.sh from CF_GATE_ALERT_EMAIL. Confirm the SNS subscription mail after the first apply."
  type        = string
}

variable "planned_limits_usd" {
  description = "Hard cap per month for all compute channels, keyed by the month's first day. December 2026 is the exploration month; every later month is capped at 30."
  type        = map(number)
  default = {
    "2026-12-01" = 100
    "2027-01-01" = 30
    "2027-02-01" = 30
    "2027-03-01" = 30
    "2027-04-01" = 30
    "2027-05-01" = 30
    "2027-06-01" = 30
    "2027-07-01" = 30
    "2027-08-01" = 30
    "2027-09-01" = 30
    "2027-10-01" = 30
    "2027-11-01" = 30
  }
}

variable "target_usd" {
  description = "Monthly spend target. Crossing it mails a notice and stops nothing."
  type        = number
  default     = 10
}

variable "operating_daily_usd" {
  description = "Account-wide spend in one day that stops every runner and mails a notice."
  type        = number
  default     = 10
}

variable "operating_monthly_usd" {
  description = "Account-wide spend in one month that stops every runner and mails a notice. Stricter than the cap while the cap is above it."
  type        = number
  default     = 50
}
