# Copyright IBM Corp. 2024, 2026
# SPDX-License-Identifier: MPL-2.0

terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.101"
    }
  }
}

provider "azurerm" {
  features {}
}

module "default_example" {
  source = "../.."

  #------------------------------------------------------------------------------
  # Common
  #------------------------------------------------------------------------------
  friendly_name_prefix  = var.friendly_name_prefix
  location              = var.location
  create_resource_group = var.create_resource_group
  resource_group_name   = var.resource_group_name
  vault_fqdn            = var.vault_fqdn
  vault_version         = var.vault_version

  #------------------------------------------------------------------------------
  # Networking
  #------------------------------------------------------------------------------
  vnet_id         = var.vnet_id
  vault_subnet_id = var.vault_subnet_id

  #------------------------------------------------------------------------------
  # Azure Key Vault installation secrets and unseal key
  #------------------------------------------------------------------------------
  prereqs_keyvault_rg_name               = var.prereqs_keyvault_rg_name
  prereqs_keyvault_name                  = var.prereqs_keyvault_name
  use_key_vault_rbac                     = var.use_key_vault_rbac
  vault_license_keyvault_secret_id       = var.vault_license_keyvault_secret_id
  vault_tls_cert_keyvault_secret_id      = var.vault_tls_cert_keyvault_secret_id
  vault_tls_privkey_keyvault_secret_id   = var.vault_tls_privkey_keyvault_secret_id
  vault_tls_ca_bundle_keyvault_secret_id = var.vault_tls_ca_bundle_keyvault_secret_id

  vault_seal_azurekeyvault_vault_name      = var.vault_seal_azurekeyvault_vault_name
  vault_seal_azurekeyvault_unseal_key_name = var.vault_seal_azurekeyvault_unseal_key_name

  #------------------------------------------------------------------------------
  # Compute
  #------------------------------------------------------------------------------
  enable_vault_cluster_port_listener          = var.enable_vault_cluster_port_listener
  vm_ssh_public_key                           = var.vm_ssh_public_key
  vmss_vm_count                               = var.vmss_vm_count
  vmss_automatic_instance_repair_enabled      = var.vmss_automatic_instance_repair_enabled
  vmss_automatic_instance_repair_grace_period = var.vmss_automatic_instance_repair_grace_period
  vm_sku                                      = var.vm_sku
  vm_os_image                                 = var.vm_os_image

  #------------------------------------------------------------------------------
  # DNS
  #------------------------------------------------------------------------------
  create_vault_public_dns_record = var.create_vault_public_dns_record
  public_dns_zone_name           = var.public_dns_zone_name
  public_dns_zone_rg             = var.public_dns_zone_rg
}
