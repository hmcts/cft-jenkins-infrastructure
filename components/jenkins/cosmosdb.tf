locals {
  suffix = var.env == "ptlsbox" ? "sandbox" : "prod"
  prefix = var.env == "ptlsbox" ? "sandbox-" : ""
  cosmos_containers = length(var.cosmos_databases) == 0 ? {} : merge(
    [
      for db_key, db in var.cosmos_databases :
      {
        for container_name, container in db.containers :
        "${db_key}-${container_name}" => {
          name               = container_name
          database_key       = db_key
          partition_key_path = container.partition_key_path
          default_ttl        = container.default_ttl
        }
      }
    ]...
  )
}

moved {
  from = azurerm_cosmosdb_sql_database.sqlapidb
  to   = azurerm_cosmosdb_sql_database.databases["jenkins"]
}

moved {
  from = azurerm_cosmosdb_sql_container.cve-reports
  to   = azurerm_cosmosdb_sql_container.containers["jenkins-cve-reports"]
}

moved {
  from = azurerm_cosmosdb_sql_container.container["performance-metrics"]
  to   = azurerm_cosmosdb_sql_container.containers["jenkins-performance-metrics"]
}

moved {
  from = azurerm_cosmosdb_sql_container.container["pipeline-metrics"]
  to   = azurerm_cosmosdb_sql_container.containers["jenkins-pipeline-metrics"]
}

resource "azurerm_resource_group" "rg" {
  provider = azurerm.cosmosdb

  name     = "pipelinemetrics-database-${local.suffix}"
  location = var.location
  tags     = local.common_tags
}

resource "azurerm_user_assigned_identity" "usermi" {
  resource_group_name = var.mi_rg
  location            = var.location
  name                = "jenkins-${var.key_vault_name}-mi"
  tags                = local.common_tags
}

resource "azurerm_cosmosdb_account" "cosmosdb" {
  provider = azurerm.cosmosdb

  name                       = "${local.prefix}pipeline-metrics"
  location                   = var.location
  resource_group_name        = azurerm_resource_group.rg.name
  offer_type                 = "Standard"
  kind                       = "GlobalDocumentDB"
  tags                       = local.common_tags
  automatic_failover_enabled = true
  consistency_policy {
    consistency_level = "Session"
  }

  geo_location {
    location          = var.location
    failover_priority = 0
  }

  geo_location {
    location          = "UK West"
    failover_priority = 1
  }
}

resource "azurerm_cosmosdb_sql_database" "databases" {
  provider = azurerm.cosmosdb
  for_each = var.cosmos_databases

  name                = each.value.name
  resource_group_name = azurerm_resource_group.rg.name
  account_name        = azurerm_cosmosdb_account.cosmosdb.name
}

resource "azurerm_cosmosdb_sql_container" "containers" {
  provider = azurerm.cosmosdb
  for_each = { for key, container in local.cosmos_containers : key => container if container.default_ttl == null }

  name                  = each.value.name
  resource_group_name   = azurerm_resource_group.rg.name
  account_name          = azurerm_cosmosdb_account.cosmosdb.name
  database_name         = azurerm_cosmosdb_sql_database.databases[each.value.database_key].name
  partition_key_paths   = [each.value.partition_key_path]
  partition_key_version = 2

  autoscale_settings {
    max_throughput = var.max_throughput
  }

  indexing_policy {
    indexing_mode = "consistent"
    included_path {
      path = "/*"
    }
  }

  lifecycle {
    ignore_changes = [default_ttl]
  }
}

# Existing containers ignore TTL drift. Switching an existing container's policy requires a state move.
resource "azurerm_cosmosdb_sql_container" "ttl_managed" {
  provider = azurerm.cosmosdb
  for_each = { for key, container in local.cosmos_containers : key => container if container.default_ttl != null }

  name                  = each.value.name
  resource_group_name   = azurerm_resource_group.rg.name
  account_name          = azurerm_cosmosdb_account.cosmosdb.name
  database_name         = azurerm_cosmosdb_sql_database.databases[each.value.database_key].name
  partition_key_paths   = [each.value.partition_key_path]
  partition_key_version = 2
  default_ttl           = each.value.default_ttl

  autoscale_settings {
    max_throughput = var.max_throughput
  }

  indexing_policy {
    indexing_mode = "consistent"
    included_path {
      path = "/*"
    }
  }
}

resource "azurerm_cosmosdb_sql_role_assignment" "monitoring_mi_assignment" {
  provider = azurerm.cosmosdb

  resource_group_name = azurerm_cosmosdb_account.cosmosdb.resource_group_name
  account_name        = azurerm_cosmosdb_account.cosmosdb.name
  # Cosmos DB Built-in Data Contributor
  role_definition_id = "${azurerm_cosmosdb_account.cosmosdb.id}/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002"
  principal_id       = data.azurerm_user_assigned_identity.monitoring_mi.principal_id
  scope              = azurerm_cosmosdb_account.cosmosdb.id
}



resource "azurerm_cosmosdb_sql_role_assignment" "this" {
  provider = azurerm.cosmosdb

  resource_group_name = azurerm_cosmosdb_account.cosmosdb.resource_group_name
  account_name        = azurerm_cosmosdb_account.cosmosdb.name
  # Cosmos DB Built-in Data Contributor
  role_definition_id = "${azurerm_cosmosdb_account.cosmosdb.id}/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002"
  principal_id       = azurerm_user_assigned_identity.usermi.principal_id
  scope              = azurerm_cosmosdb_account.cosmosdb.id
}

data "azuread_service_principals" "pipeline" {
  display_names = [
    "DTS Bootstrap (sub:dcd-cftapps-sbox)",
    "DTS Bootstrap (sub:dcd-cftapps-dev)",
    "DTS Bootstrap (sub:dcd-cftapps-ithc)",
    "DTS Bootstrap (sub:dcd-cftapps-demo)",
    "DTS Bootstrap (sub:dcd-cftapps-stg)",
    "DTS Bootstrap (sub:dcd-cftapps-test)",
    "DTS Bootstrap (sub:dcd-cftapps-prod)",
    "DTS Bootstrap (sub:dts-cftsbox-intsvc)",
    "DTS Bootstrap (sub:dts-cftptl-intsvc)"
  ]
}

resource "azurerm_role_assignment" "rbac_admin" {
  provider             = azurerm.cosmosdb
  for_each             = { for sp in data.azuread_service_principals.pipeline.service_principals : sp.object_id => sp }
  role_definition_name = "DocumentDB Account Contributor"
  principal_id         = each.value.object_id
  scope                = azurerm_cosmosdb_account.cosmosdb.id
}
