variable "project" {
  description = "Enter project name"
  type        = string
}

variable "env" {
  description = "Specify the environment (dev,qa,prod)"
  type        = string
}

variable "repositories" {
  description = "List of ECR repository names to create"
  type        = list(string)
}
