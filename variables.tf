variable "project_id" {
  description = "GCP Project ID"
  type        = string
  default     = "ccc-g12"
}

variable "region" {
  description = "GCP Region"
  type        = string
  default     = "europe-west1"
}

variable "db_instance_name" {
  description = "Database instance name"
  type = string
  default = "three-data-db"
}

variable "db_password" {
  description = "Database password"
  type        = string
  sensitive   = true
  default     = "Qyy49akg"
}

variable "db_username" {
  description = "Database username"
  type = string
  default = "appuser"
}

variable "subnet_range" {
  description = "Subnet cidr range"
  type = string
  default = "172.16.0.0/12"
}

variable "subnet_range_new" {
  description = "Subnet cidr range"
  type = string
  default = "13.2.10.0/28"
}

