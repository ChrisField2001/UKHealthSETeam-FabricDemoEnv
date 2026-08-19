terraform {
  required_version = ">= 1.11.0, < 2.0.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "5.1.0"
    }

    fabric = {
      source  = "microsoft/fabric"
      version = "1.12.1"
    }
  }
}