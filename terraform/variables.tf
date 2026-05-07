variable "region" {
  type    = string
  default = "cn-northwest-1"
}

variable "profile" {
  type    = string
  default = "cn-nx"
}

variable "project_name" {
  type    = string
  default = "emr-sn-encrypt"
}

variable "vpc_cidr" {
  type    = string
  default = "10.60.0.0/16"
}

variable "private_subnet_cidrs" {
  type    = list(string)
  default = ["10.60.1.0/24", "10.60.2.0/24"]
}

variable "emr_release_label" {
  type    = string
  default = "emr-7.1.0" # Spark 3.5.0 / Python 3.9; 如 China 区域不可用可回落 emr-6.15.0
}
