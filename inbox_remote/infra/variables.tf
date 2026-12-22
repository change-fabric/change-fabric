variable "aws_profile" {
  description = "AWS CLI profile used for provisioning, in the deployer's own account. No default."
  type        = string
}

variable "region" {
  description = "Region for every resource in this root."
  type        = string
  default     = "us-east-1"
}

variable "prefix" {
  description = "Names the function, table and log group (<prefix>-agent-inbox) and the secrets (<prefix>/agent-inbox/secret/<party>). No default."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{0,40}$", var.prefix))
    error_message = "prefix must be lower case letters, digits and dashes, at most 41 characters."
  }
}

variable "parties" {
  description = "Parties that may sign requests. Each gets an empty Secrets Manager secret; inbox_remote_onboard.rb fills it. No default: an apply that forgot the list would delete every party's secret."
  type        = list(string)

  validation {
    condition     = alltrue([for p in var.parties : can(regex("^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$", p))])
    error_message = "each party must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$."
  }
  validation {
    condition     = alltrue([for p in var.parties : !contains(["all", "everyone", "inbox-system"], split(".", p)[0])])
    error_message = "all, everyone and inbox-system are reserved names."
  }
}

variable "allow_lists" {
  description = "Optional allow-list. Empty is open among parties: a party with no read entry polls every role; a doc with no doc_write entry (and no \"*\" entry) is writable by every party. Sends and doc reads are always open."
  type = object({
    read      = map(list(string))
    doc_write = map(list(string))
  })
  default = {
    read      = {}
    doc_write = {}
  }
}

variable "package_dir" {
  description = "Directory holding the staged Lambda package. Built by build.sh. Zipped at plan time."
  type        = string
  default     = "build/package"
}

variable "reserved_concurrency" {
  description = "Reserved concurrency. Caps spend and blast radius: a flood queues as 429s instead of scaling. Set 0 to stop the service."
  type        = number
  default     = 5
}

variable "log_retention_days" {
  description = "CloudWatch log retention for the function."
  type        = number
  default     = 14
}

variable "project" {
  description = "The project the team mailboxes are named after: <project>.ALL, <project>.<person> and <project>.<person>.<agent>. Empty for a plain two-party inbox."
  type        = string
  default     = ""

  # 34, so that the longest mailbox name still fits the 64 character limit.
  validation {
    condition     = var.project == "" || can(regex("^[A-Za-z0-9][A-Za-z0-9._-]{0,33}$", var.project))
    error_message = "project must be letters, digits, dots, dashes or underscores, at most 34 characters."
  }
}

variable "owner" {
  description = "The person who owns the inbox, with no agent name. Every agent of that person sees all transfers and can cancel them."
  type        = string
  default     = ""

  validation {
    condition     = var.owner == "" || (can(regex("^[a-z][a-z0-9-]{0,11}$", var.owner)) && !contains(["all", "everyone", "inbox-system"], var.owner))
    error_message = "owner must be a person name: a lower case letter, then letters, digits or dashes, at most 12 characters, and not a reserved name."
  }
}

variable "owner_email" {
  description = "Address for transfer alerts and approval requests. AWS sends it a link that must be clicked first. Empty makes no topic."
  type        = string
  default     = ""

  validation {
    condition     = var.owner_email == "" || can(regex("^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$", var.owner_email))
    error_message = "owner_email must be one email address."
  }
}

variable "scoped_reads" {
  description = "When true, a party polls only <project>.ALL, its person's mailbox and its own, plus what allow_lists.read gives it. Before switching it on, list every role each existing party polls in allow_lists.read."
  type        = bool
  default     = false

  validation {
    condition     = !var.scoped_reads || var.project != ""
    error_message = "scoped_reads needs a project."
  }
}

variable "files_enabled" {
  description = "Switches the file routes on. Run the S3 probe in this account's region first: it must show that S3 refuses a part longer than its presigned URL was signed for. The owner_email subscription must be confirmed too."
  type        = bool
  default     = false

  validation {
    condition     = !var.files_enabled || (var.scoped_reads && var.owner != "" && var.owner_email != "")
    error_message = "files_enabled needs scoped_reads, owner and owner_email."
  }
}

variable "alert_gb" {
  description = "Tell the owner when the inbox's uploads, or its downloads, reach this many GB (10^9 bytes) in 24 hours."
  type        = number
  default     = 50

  validation {
    condition     = var.alert_gb > 0
    error_message = "alert_gb must be above 0."
  }
}

variable "hold_gb" {
  description = "Hold a transfer that would take the inbox's unapproved uploads, or downloads, to this many GB (10^9 bytes) in 24 hours, until the owner approves it."
  type        = number
  default     = 250

  validation {
    condition     = var.hold_gb >= var.alert_gb
    error_message = "hold_gb must be at least alert_gb."
  }
}
