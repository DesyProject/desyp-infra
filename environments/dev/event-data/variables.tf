variable "memorydb_node_type" {
  type        = string
  description = "MemoryDB node type used by the primary and replica"
  default     = "db.t4g.small"
}

variable "memorydb_username" {
  type        = string
  description = "MemoryDB application user name"
  default     = "event-app"
}

variable "memorydb_snapshot_retention_limit" {
  type        = number
  description = "Days to retain automatic MemoryDB snapshots"
  default     = 0

  validation {
    condition     = var.memorydb_snapshot_retention_limit >= 0 && var.memorydb_snapshot_retention_limit <= 35
    error_message = "MemoryDB snapshot retention must be between 0 and 35 days."
  }
}

variable "dynamodb_point_in_time_recovery_enabled" {
  type        = bool
  description = "Enable DynamoDB point-in-time recovery"
  default     = false
}

variable "dynamodb_deletion_protection_enabled" {
  type        = bool
  description = "Prevent accidental DynamoDB table deletion"
  default     = false
}

variable "secret_recovery_window_in_days" {
  type        = number
  description = "Secrets Manager recovery window; zero deletes immediately in dev"
  default     = 0

  validation {
    condition = (
      var.secret_recovery_window_in_days == 0 ||
      (var.secret_recovery_window_in_days >= 7 && var.secret_recovery_window_in_days <= 30)
    )
    error_message = "Secret recovery window must be 0 or between 7 and 30 days."
  }
}
