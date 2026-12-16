locals {
  # --- Scopes ---------------------------------------------------------------
  management_group_scope = var.management_group_id == null ? null : "/providers/Microsoft.Management/managementGroups/${var.management_group_id}"
  billing_account_scope  = "/providers/Microsoft.Billing/billingAccounts/${var.billing_account_id}"
  billing_scope          = var.billing_profile_id == null ? local.billing_account_scope : "${local.billing_account_scope}/billingProfiles/${var.billing_profile_id}"

  # EA billing accounts are enrollment numbers (digits only). MCA ones look like
  # <guid>:<guid>_2019-05-31.
  enterprise_agreement = can(regex("^[0-9]+$", var.billing_account_id))

  # Where Reader is granted. One entry per scope.
  #   management_group: a single assignment on the root management group.
  #   subscription:     one assignment per listed subscription. An empty list
  #                     assigns nothing (Atomity auto-discovers what it can read).
  subscription_scopes = {
    for s in var.subscription_ids : lower(trimspace(s)) => "/subscriptions/${lower(trimspace(s))}"
  }

  reader_scopes = (
    var.scope_mode == "management_group"
    ? { management_group = local.management_group_scope }
    : local.subscription_scopes
  )

  # What the wizard shows as "Inventory + metrics scope".
  inventory_scope_label = (
    var.scope_mode == "management_group"
    ? local.management_group_scope
    : (length(local.subscription_scopes) == 0 ? "Auto-discover" : join(", ", keys(local.subscription_scopes)))
  )

  # --- Storage account --------------------------------------------------------
  storage_account_id = (
    var.storage_account_id != null
    ? var.storage_account_id
    : data.azurerm_resources.storage[0].resources[0].id
  )

  # Cost Management Exports must be registered on the subscription that hosts
  # the destination storage account (not necessarily the export's own scope).
  storage_subscription_id = split("/", local.storage_account_id)[2]

  # Azure rejects an export with no root folder ("Invalid deliveryInfo destination
  # rootFolderPath; value cannot be empty or blank"), so unset, empty, blank or just slashes
  # all mean the default. The AWS export has the same default prefix.
  root_folder_cleaned = trim(trimspace(var.root_folder_path == null ? "" : var.root_folder_path), "/")
  root_folder_path    = coalesce(local.root_folder_cleaned, "atomity-exports")
}

# ---------------------------------------------------------------------------
# Step 1: tenant consent
#
# Creating the Service Principal for Atomity's multi-tenant app is what the
# admin consent link does in the portal. It grants no permissions by itself.
# use_existing adopts the Service Principal if the consent link was already used.
# ---------------------------------------------------------------------------

resource "azuread_service_principal" "atomity" {
  client_id    = var.atomity_client_id
  use_existing = true
}

# Cross-variable validation (variable blocks cannot reference each other
# before Terraform 1.9, and this module supports 1.5.7+).
resource "terraform_data" "validate_inputs" {
  lifecycle {
    precondition {
      condition     = var.scope_mode != "management_group" || var.management_group_id != null
      error_message = "management_group_id is required when scope_mode = \"management_group\"."
    }
    precondition {
      condition     = var.billing_profile_id == null || !local.enterprise_agreement
      error_message = "billing_profile_id is for Microsoft Customer Agreement billing accounts only. An Enterprise Agreement exports at billing account scope."
    }
  }
}

check "subscription_scope_has_targets" {
  assert {
    condition     = var.scope_mode != "subscription" || length(var.subscription_ids) > 0
    error_message = "scope_mode = subscription with an empty subscription_ids list assigns no Reader role. Atomity will only see subscriptions where Reader was already granted."
  }
}

# ---------------------------------------------------------------------------
# Step 2: read-only RBAC
# ---------------------------------------------------------------------------

resource "azurerm_role_assignment" "reader" {
  for_each = local.reader_scopes

  depends_on = [terraform_data.validate_inputs]

  scope                = each.value
  role_definition_name = "Reader"
  principal_id         = azuread_service_principal.atomity.object_id
  principal_type       = "ServicePrincipal"

  # The Service Principal was only just created, so Entra may not have
  # replicated it yet. Skipping the lookup avoids spurious "not found" errors.
  skip_service_principal_aad_check = true

  lifecycle {
    # Only used when the assignment is created. Azure never returns it, so an imported
    # assignment would show a change that this resource cannot apply ("doesn't support update").
    ignore_changes = [skip_service_principal_aad_check]
  }
}

# Reservations and savings plans are tenant-level resources with their own read roles, which
# can only be assigned at their resource provider's scope. With commitment_read_roles, Atomity
# reads its commitment inventory with them.
resource "azurerm_role_assignment" "commitment_reader" {
  for_each = var.commitment_read_roles ? {
    reservations  = { scope = "/providers/Microsoft.Capacity", role = "582fc458-8989-419f-a480-75249bc5db7e" }        # Reservations Reader
    savings_plans = { scope = "/providers/Microsoft.BillingBenefits", role = "d534ad90-4ac5-4815-a178-b2e47397baab" } # Savings plan Reader
  } : {}

  scope              = each.value.scope
  role_definition_id = "/providers/Microsoft.Authorization/roleDefinitions/${each.value.role}"
  principal_id       = azuread_service_principal.atomity.object_id
  principal_type     = "ServicePrincipal"

  skip_service_principal_aad_check = true

  lifecycle {
    # See the note on the Reader assignment above.
    ignore_changes = [skip_service_principal_aad_check]
  }
}

data "azurerm_resources" "storage" {
  count = var.storage_account_id == null ? 1 : 0

  name = var.storage_account_name
  type = "Microsoft.Storage/storageAccounts"

  lifecycle {
    postcondition {
      condition     = length(self.resources) == 1
      error_message = "Storage account '${var.storage_account_name}' was not found in the current subscription. Set subscription_id, or pass storage_account_id."
    }
  }
}

resource "azurerm_role_assignment" "storage_blob_reader" {
  scope                = local.storage_account_id
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azuread_service_principal.atomity.object_id
  principal_type       = "ServicePrincipal"

  skip_service_principal_aad_check = true

  lifecycle {
    # See the note on the Reader assignment above.
    ignore_changes = [skip_service_principal_aad_check]

    precondition {
      condition     = endswith(lower(local.storage_account_id), lower("/storageAccounts/${var.storage_account_name}"))
      error_message = "storage_account_id does not point at storage account '${var.storage_account_name}'."
    }
  }
}

# ---------------------------------------------------------------------------
# Step 3: FOCUS cost export
# ---------------------------------------------------------------------------

# POSTs to .../providers/Microsoft.CostManagementExports/register. Registration
# is idempotent. It is an action rather than azurerm_resource_provider_registration
# on purpose: that resource unregisters the provider on destroy, which could
# break other exports in the customer's subscription.
resource "azapi_resource_action" "register_exports_rp" {
  type        = "Microsoft.Resources/providers@2021-04-01"
  resource_id = "/subscriptions/${local.storage_subscription_id}/providers/Microsoft.CostManagementExports"
  action      = "register"
  method      = "POST"
}

# Registration is asynchronous.
resource "time_sleep" "after_rp_registration" {
  depends_on      = [azapi_resource_action.register_exports_rp]
  create_duration = "30s"
}

# Exports require recurrencePeriod.from to be in the future. time_static pins
# the timestamp at first apply so later plans show no diff.
resource "time_static" "export_start" {}

resource "azapi_resource" "focus_export" {
  type      = "Microsoft.CostManagement/exports@2025-03-01"
  name      = var.export_name
  parent_id = local.billing_scope

  # Provider schema can lag behind the API (FocusCost, Parquet, snappy).
  schema_validation_enabled = false

  body = {
    properties = {
      format                = "Parquet"
      compressionMode       = "snappy"
      partitionData         = true
      dataOverwriteBehavior = var.data_overwrite_behavior

      definition = {
        type      = "FocusCost"
        timeframe = "MonthToDate"
        dataSet = {
          granularity = "Daily"
          configuration = {
            dataVersion = var.focus_dataset_version
          }
        }
      }

      deliveryInfo = {
        destination = {
          type           = "AzureBlob"
          resourceId     = local.storage_account_id
          container      = var.container_name
          rootFolderPath = local.root_folder_path
        }
      }

      schedule = {
        status     = "Active"
        recurrence = "Daily"
        recurrencePeriod = {
          from = timeadd(time_static.export_start.rfc3339, "24h")
          to   = "2099-12-31T00:00:00Z"
        }
      }
    }
  }

  depends_on = [
    time_sleep.after_rp_registration,
    azurerm_role_assignment.storage_blob_reader,
  ]
}

# Optional: run once now so files appear sooner than the first schedule tick.
resource "azapi_resource_action" "run_export_now" {
  count = var.run_export_now ? 1 : 0

  type        = "Microsoft.CostManagement/exports@2025-03-01"
  resource_id = azapi_resource.focus_export.id
  action      = "run"
  method      = "POST"
}

# ---------------------------------------------------------------------------
# Step 4 (optional): billing read role
#
# Read-only access to billing, on the export's scope. Atomity uses it for
# Shared-scope reservation and savings plan recommendations. Billing roles are
# not Azure RBAC: EA assigns them with a PUT on the billing account, MCA with a
# POST to createBillingRoleAssignment, and both remove them with a DELETE on the
# assignment. Hence an action that grants and one that revokes on destroy.
# ---------------------------------------------------------------------------

locals {
  mca_reader_role_name = var.billing_profile_id == null ? "Billing account reader" : "Billing profile reader"
  billing_scope_type   = var.billing_profile_id == null ? "Microsoft.Billing/billingAccounts" : "Microsoft.Billing/billingAccounts/billingProfiles"

  billing_reader_principal = {
    principalId       = azuread_service_principal.atomity.object_id
    principalTenantId = var.tenant_id
  }

  billing_reader_grant = {
    ea = {
      type        = "Microsoft.Billing/billingAccounts/billingRoleAssignments@2024-04-01"
      resource_id = "${local.billing_account_scope}/billingRoleAssignments/${uuidv5("url", "${local.billing_account_scope}/${azuread_service_principal.atomity.object_id}")}"
      action      = ""
      method      = "PUT"
      body = {
        properties = merge(local.billing_reader_principal, {
          # EnrollmentReader, the API name of Enterprise Administrator (read only).
          # https://learn.microsoft.com/azure/cost-management-billing/manage/assign-roles-azure-service-principals
          roleDefinitionId = "${local.billing_account_scope}/billingRoleDefinitions/24f8edb6-1668-4659-b5e2-40bb5f3a7d7e"
        })
      }
    }
    mca = {
      type        = "${local.billing_scope_type}@2024-04-01"
      resource_id = local.billing_scope
      action      = "createBillingRoleAssignment"
      method      = "POST"
      body = merge(local.billing_reader_principal, {
        roleDefinitionId = one(flatten(data.azapi_resource_list.mca_billing_roles[*].output.value[*].id))
      })
    }
  }[local.enterprise_agreement ? "ea" : "mca"]
}

# MCA role definition IDs are not documented, so they are looked up by name.
data "azapi_resource_list" "mca_billing_roles" {
  count = var.billing_read_role && !local.enterprise_agreement ? 1 : 0

  type      = "${local.billing_scope_type}/billingRoleDefinitions@2024-04-01"
  parent_id = local.billing_scope

  response_export_values = {
    value = "value[?properties.roleName == '${local.mca_reader_role_name}'].{id: id}"
  }

  lifecycle {
    postcondition {
      condition     = length(self.output.value) == 1
      error_message = "Billing scope ${local.billing_scope} has no '${local.mca_reader_role_name}' role. Check billing_account_id and billing_profile_id."
    }
  }
}

resource "azapi_resource_action" "grant_billing_reader" {
  count = var.billing_read_role ? 1 : 0

  type        = local.billing_reader_grant.type
  resource_id = local.billing_reader_grant.resource_id
  action      = local.billing_reader_grant.action
  method      = local.billing_reader_grant.method
  body        = local.billing_reader_grant.body

  response_export_values = ["id"]
}

resource "azapi_resource_action" "revoke_billing_reader" {
  count = var.billing_read_role ? 1 : 0

  type        = "${local.billing_scope_type}/billingRoleAssignments@2024-04-01"
  resource_id = azapi_resource_action.grant_billing_reader[0].output.id
  method      = "DELETE"
  when        = "destroy"
}
