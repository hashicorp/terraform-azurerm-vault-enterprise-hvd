# Copyright IBM Corp. 2024, 2026
# SPDX-License-Identifier: MPL-2.0

mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "00000000-0000-0000-0000-000000000000"
    }
  }

  mock_data "azurerm_key_vault" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vault-prereqs-rg/providers/Microsoft.KeyVault/vaults/vault-prereqs-kv"
    }
  }
}

# Overridden at plan time: client_id is rendered into custom_data, and azurerm rejects mocked non-UUID IDs.
override_resource {
  target          = azurerm_user_assigned_identity.vault
  override_during = plan
  values = {
    client_id    = "00000000-0000-0000-0000-000000000001"
    principal_id = "00000000-0000-0000-0000-000000000002"
    id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vault-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/vault"
  }
}

variables {
  friendly_name_prefix                     = "pqctest"
  location                                 = "eastus"
  vault_fqdn                               = "vault.example.com"
  vnet_id                                  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vault-rg/providers/Microsoft.Network/virtualNetworks/vault-vnet"
  vault_subnet_id                          = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vault-rg/providers/Microsoft.Network/virtualNetworks/vault-vnet/subnets/vault"
  prereqs_keyvault_name                    = "vault-prereqs-kv"
  prereqs_keyvault_rg_name                 = "vault-prereqs-rg"
  vault_license_keyvault_secret_id         = "https://vault-prereqs-kv.vault.azure.net/secrets/vault-license"
  vault_tls_cert_keyvault_secret_id        = "https://vault-prereqs-kv.vault.azure.net/secrets/vault-cert"
  vault_tls_privkey_keyvault_secret_id     = "https://vault-prereqs-kv.vault.azure.net/secrets/vault-key"
  vault_tls_ca_bundle_keyvault_secret_id   = "https://vault-prereqs-kv.vault.azure.net/secrets/vault-ca"
  vault_seal_azurekeyvault_vault_name      = "vault-prereqs-kv"
  vault_seal_azurekeyvault_unseal_key_name = "vault-unseal"
}

run "tls_listener_settings_not_rendered_by_default" {
  command = plan

  assert {
    condition     = !strcontains(base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data), "tls_min_version") && !strcontains(base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data), "tls_cipher_suites")
    error_message = "tls_min_version and tls_cipher_suites must not be written to server.hcl when the variables are null."
  }

  assert {
    condition     = strcontains(base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data), "Set vault_tls_enforce_strong_keys = true to stop startup on these findings.") && !strcontains(base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data), "exit_script 8")
    error_message = "Certificate findings must only be logged as warnings when vault_tls_enforce_strong_keys is false."
  }

  assert {
    condition     = strcontains(base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data), "check_cert_algorithms \"$VAULT_DIR_TLS/ca.pem\" \"CA bundle\"") && strcontains(base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data), "export VAULT_CACERT=")
    error_message = "The CA bundle must be checked and exported to the Vault CLI when vault_tls_ca_bundle_keyvault_secret_id is set."
  }
}

run "tls_listener_settings_rendered_when_set" {
  command = plan

  variables {
    vault_tls_min_version         = "tls13"
    vault_tls_cipher_suites       = ["TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384", "TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384"]
    vault_tls_enforce_strong_keys = true
  }

  assert {
    condition     = can(regex("tls_min_version\\s+= \"tls13\"", base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data)))
    error_message = "tls_min_version must be rendered in the listener when vault_tls_min_version is set."
  }

  assert {
    condition     = can(regex("tls_cipher_suites\\s+= \"TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384\"", base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data)))
    error_message = "tls_cipher_suites must be rendered as a comma-separated string when vault_tls_cipher_suites is set."
  }

  assert {
    condition     = strcontains(base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data), "exit_script 8")
    error_message = "Certificate findings must stop the startup script when vault_tls_enforce_strong_keys is true."
  }
}

run "ca_bundle_checks_skipped_without_ca_bundle" {
  command = plan

  variables {
    vault_tls_ca_bundle_keyvault_secret_id = null
  }

  assert {
    condition     = !strcontains(base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data), "\"CA bundle\"") && !strcontains(base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data), "VAULT_CACERT")
    error_message = "The CA bundle check and VAULT_CACERT must be omitted when vault_tls_ca_bundle_keyvault_secret_id is null."
  }
}

run "invalid_tls_min_version_rejected" {
  command = plan

  variables {
    vault_tls_min_version = "tls11"
  }

  expect_failures = [
    var.vault_tls_min_version,
  ]
}

run "startup_script_shell_safety" {
  command = plan

  assert {
    condition     = strcontains(base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data), "set -Eeuo pipefail\ntrap 'log \"ERROR\" \"Command failed at line $LINENO (exit $?)\"' ERR\n")
    error_message = "The startup script must use set -Eeuo pipefail followed by the line-number ERR trap."
  }

  assert {
    condition     = !can(regex("set -[a-zA-Z]*x", base64decode(azurerm_linux_virtual_machine_scale_set.vault.custom_data)))
    error_message = "The startup script must not enable shell tracing."
  }
}
