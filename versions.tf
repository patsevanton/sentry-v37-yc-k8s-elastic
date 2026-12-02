terraform {
  required_providers {
    yandex = {
      source  = "yandex-cloud/yandex"
      version = "0.258.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "3.3.0"
    }
    time = {
      source  = "hashicorp/time"
      version = "0.14.2"
    }
    null = {
      source  = "hashicorp/null"
      version = "3.3.2"
    }
    local = {
      source  = "hashicorp/local"
      version = "2.9.1"
    }
    random = {
      source  = "hashicorp/random"
      version = "3.9.1"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
  }
  required_version = ">= 1.5"
}
