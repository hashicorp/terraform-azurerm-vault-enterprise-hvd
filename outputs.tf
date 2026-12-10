# Copyright IBM Corp. 2024, 2026
# SPDX-License-Identifier: MPL-2.0

#------------------------------------------------------------------------------
# Resource Group Name
#------------------------------------------------------------------------------
output "resource_group_name" {
  value       = local.resource_group_name
  description = "Name of the Resource Group."
}

locals {
  vault_lb_ip = var.lb_is_internal ? azurerm_lb.vault[0].private_ip_address : azurerm_public_ip.vault_lb[0].ip_address
}

#------------------------------------------------------------------------------
# Vault
#------------------------------------------------------------------------------
output "load_balancer_ip" {
  value       = local.vault_lb_ip
  description = "IP address of load balancer's frontend configuration"
}

output "vault_cluster_load_balancer_rule_id" {
  description = "ID of the Vault cluster port (8201) load balancer rule."
  value       = var.create_lb && var.enable_vault_cluster_port_listener ? azurerm_lb_rule.vault_8201[0].id : null
}

output "vault_cluster_probe_id" {
  description = "ID of the dedicated Vault cluster port health probe."
  value       = var.create_lb && var.enable_vault_cluster_port_listener ? azurerm_lb_probe.vault_cluster[0].id : null
}

output "vault_server_private_ips" {
  description = "The Private IPs of the Vault servers that are spun up by VMSS"
  value       = data.azurerm_virtual_machine_scale_set.vault.instances.*.private_ip_address
}

output "vault_address" {
  description = "HTTPS address of the Vault cluster DNS name."
  value       = "https://${var.vault_fqdn}:8200"
}

output "vault_fqdn" {
  description = "FQDN of the Vault cluster (value for VAULT_TLS_SERVER_NAME)."
  value       = var.vault_fqdn
}

output "vault_cli_config" {
  description = "Environment variables to configure the Vault CLI"
  value       = <<-EOF
    %{if var.create_lb == true~}
    export VAULT_ADDR=https://${local.vault_lb_ip}:8200
    %{else~}
    # No load balancer created; set VAULT_ADDR to the IPV4 address of any Vault instance
    export VAULT_ADDR=https://${data.azurerm_virtual_machine_scale_set.vault.instances[0].private_ip_address}:8200
    %{endif~}
    export VAULT_TLS_SERVER_NAME=${var.vault_fqdn}
    %{if var.vault_tls_ca_bundle_keyvault_secret_id != null~}
    export VAULT_CACERT=<path/to/ca-certificate>
    %{endif~}
  EOF
}

output "crypto_inventory" {
  description = "Cryptographic settings and key/certificate references used by this deployment (no secret values)."
  value = {
    cloud         = "azure"
    vault_version = var.vault_version
    listener = {
      api_port                           = var.vault_port_api
      cluster_port                       = var.vault_port_cluster
      tls_min_version                    = var.vault_tls_min_version
      tls_cipher_suites                  = var.vault_tls_cipher_suites
      tls_disable_client_certs           = var.vault_tls_disable_client_certs
      tls_require_and_verify_client_cert = var.vault_tls_require_and_verify_client_cert
    }
    load_balancer = {
      type            = var.create_lb ? "standard" : null
      scheme          = var.create_lb ? (var.lb_is_internal ? "internal" : "external") : "none"
      tls_termination = var.create_lb ? "passthrough" : null
    }
    tls_material = {
      cert                   = var.vault_tls_cert_keyvault_secret_id
      key                    = var.vault_tls_privkey_keyvault_secret_id
      ca_bundle              = var.vault_tls_ca_bundle_keyvault_secret_id
      startup_check_enforced = var.vault_tls_enforce_strong_keys
    }
    seal = {
      type = var.vault_seal_type
      key  = var.vault_seal_type == "azurekeyvault" ? "${var.vault_seal_azurekeyvault_vault_name}/${var.vault_seal_azurekeyvault_unseal_key_name}" : null
    }
    disk_encryption = {
      key = var.vm_disk_encryption_set_name
    }
  }
}
