terraform {
  required_version = ">= 1.3.0" # see https://releases.hashicorp.com/terraform/
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 4.55.0" # see https://github.com/terraform-providers/terraform-provider-google/releases
    }
    google-beta = {
      source  = "hashicorp/google-beta"
      version = ">= 7.12.0" # secret_sync_config support was added in v7.12.0
    }
  }
}

locals {
  cluster_name          = format("%s-%s", var.cluster_name, var.name_suffix)
  cluster_firewall_name = format("%s-%s", var.firewall_name, var.name_suffix)
  default_network_tags  = [format("gke-%s-np-tf-%s", local.cluster_name, random_string.network_tag_substring.result)]
  oauth_scopes          = ["cloud-platform"] # FULL ACCESS to all GCloud services. Limit them by IAM roles in 'gke_service_account' - see https://cloud.google.com/compute/docs/access/service-accounts#accesscopesiam
  pre_defined_sa_roles = [
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
    "roles/stackdriver.resourceMetadata.writer"
    # see https://cloud.google.com/monitoring/kubernetes-engine/observing#troubleshooting
    # see https://www.terraform.io/docs/providers/google/r/container_cluster.html#service_account-1
  ]
  region = data.google_client_config.google_client.region
  gke_location = (
    var.location_type == "REGIONAL" ? local.region : (
      var.location_type == "ZONAL" ? "${local.region}-${var.locations.0}" : (
        "bad location_type" # will force an error
  )))
  node_locations = (
    var.location_type == "REGIONAL" ? formatlist("${local.region}-%s", var.locations) : (
      var.location_type == "ZONAL" ? formatlist("${local.region}-%s", tolist(setsubtract(var.locations, [var.locations.0]))) : (
        ["bad location_type"] # will force an error
  )))

  predefined_node_resource_labels = { tf-used-for = "gke", tf-used-by = google_container_cluster.k8s_cluster.name }

  k8s_secrets = flatten([
    for namespace_obj in var.namespaces : [
      for secret_name, secret_data in namespace_obj.secrets : {
        namespace_name = namespace_obj.name
        secret_name    = secret_name
        secret_data    = secret_data
  }]])

  istio_ports = length(distinct(var.istio_ip_names)) == 0 ? [] : [
    "10250", "443", "15017", # for istio - see https://istio.io/latest/docs/setup/platform-setup/gke/
    "8080", "15000",         # for kiali - see https://kiali.io/documentation/latest/installation-guide/#_google_cloud_private_cluster_requirements
  ]
  nginx_ports = length(distinct(var.nginx_ip_names)) == 0 ? [] : [
    "8443" # see https://kubernetes.github.io/ingress-nginx/deploy/#gce-gke
  ]
  firewall_ingress_ports    = distinct(concat(var.firewall_ingress_ports, local.istio_ports, local.nginx_ports))
  enable_security_bulletins = var.security_bulletins_topic == null ? false : true
}

resource "random_string" "network_tag_substring" {
  length  = 6
  special = false
  upper   = false
}

resource "google_project_service" "gcr_api" {
  service            = "containerregistry.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "container_api" {
  service            = "container.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "networking_api" {
  service            = "servicenetworking.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "compute_api" {
  service            = "compute.googleapis.com"
  disable_on_destroy = false
}

module "gke_service_account" {
  source       = "airasia/service_account/google"
  version      = "2.2.0"
  name_suffix  = var.name_suffix
  name         = var.sa_name
  display_name = var.sa_name
  description  = "Its IAM role(s) will specify the access-levels that the GKE node(s) may have"
  roles        = distinct(concat(local.pre_defined_sa_roles, var.sa_roles))
  depends_on   = [google_project_service.container_api]
}

resource "google_container_cluster" "k8s_cluster" {
  # see https://cloud.google.com/nat/docs/gke-example#step_2_create_a_private_cluster
  provider                  = google-beta
  name                      = local.cluster_name
  description               = var.cluster_description
  resource_labels           = var.cluster_labels
  location                  = local.gke_location
  node_locations            = local.node_locations
  network                   = var.vpc_network
  subnetwork                = var.vpc_subnetwork
  min_master_version        = var.min_master_version
  logging_service           = var.cluster_logging_service
  monitoring_service        = var.cluster_monitoring_service
  enable_shielded_nodes     = var.enable_shielded_nodes
  default_max_pods_per_node = var.default_max_pods_per_node
  initial_node_count        = 1    # create just 1 node in the default_node_pool before removing it - see https://www.terraform.io/docs/providers/google/r/container_cluster.html#initial_node_count
  remove_default_node_pool  = true # remove the default_node_pool immediately as we will use a custom node_pool - see https://www.terraform.io/docs/providers/google/r/container_cluster.html#remove_default_node_pool
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = !var.enable_public_endpoint # see https://stackoverflow.com/a/57814380/636762
    master_ipv4_cidr_block  = var.master_private_ip_cidr
  }
  dynamic "authenticator_groups_config" {
    for_each = var.security_group_name == null ? [] : [0]
    content {
      security_group = var.security_group_name
    }
  }
  workload_identity_config {
    workload_pool = var.enable_workload_identity ? "${data.google_client_config.google_client.project}.svc.id.goog" : null
  }
  dynamic "secret_sync_config" {
    for_each = var.enable_secret_sync ? [1] : []
    content {
      enabled = true
      dynamic "rotation_config" {
        for_each = var.enable_secret_sync_rotation ? [1] : []
        content {
          enabled           = true
          rotation_interval = var.secret_sync_rotation_interval
        }
      }
    }
  }
  ip_allocation_policy {
    cluster_secondary_range_name  = var.pods_ip_range_name
    services_secondary_range_name = var.services_ip_range_name
  } # enables VPC-native which is required for private clusters - see https://cloud.google.com/kubernetes-engine/docs/how-to/private-clusters#req_res_lim
  master_authorized_networks_config {
    dynamic "cidr_blocks" {
      for_each = var.master_authorized_networks
      iterator = authorized_network
      content {
        cidr_block   = authorized_network.value.cidr_block
        display_name = authorized_network.value.display_name
      }
    }
  }
  vertical_pod_autoscaling {
    enabled = var.enable_vertical_pod_autoscaling
  }
  addons_config {
    http_load_balancing {
      disabled = !var.enable_addon_http_load_balancing
    }
    horizontal_pod_autoscaling {
      disabled = !var.enable_addon_horizontal_pod_autoscaling
    }
    dns_cache_config { #see: https://cloud.google.com/kubernetes-engine/docs/how-to/nodelocal-dns-cache
      enabled = var.enable_addon_dns_cache_config
    }
  }
  maintenance_policy {
    # see https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/container_cluster#recurring_window
    recurring_window {
      start_time = "2021-01-01T${var.maintenance_window.start_time_utc}:00Z"  # disregard the dates
      end_time   = "2021-01-01T${var.maintenance_window.end_time_utc}:00Z"    # disregard the dates
      recurrence = "FREQ=WEEKLY;BYDAY=${var.maintenance_window.days_of_week}" # remains unchanged by timezone conversion
    }
    dynamic "maintenance_exclusion" {
      for_each = var.maintenance_exclusions
      iterator = maintenance_exclusion
      content {
        exclusion_name = maintenance_exclusion.value.exclusion_name
        start_time     = maintenance_exclusion.value.start_time
        end_time       = maintenance_exclusion.value.end_time
        exclusion_options {
          scope = maintenance_exclusion.value.scope
        }
      }
    }
  }
  notification_config {
    pubsub {
      enabled = local.enable_security_bulletins
      topic   = var.security_bulletins_topic
      dynamic "filter" {
        for_each = local.enable_security_bulletins ? [0] : []
        content {
          event_type = ["SECURITY_BULLETIN_EVENT"]
        }
      }
    }
  }
  dynamic "secret_manager_config" {
    for_each = var.secret_manager_config != null ? [var.secret_manager_config] : []
    content {
      enabled = secret_manager_config.value.enabled
    }
  }
  depends_on = [google_project_service.container_api]
  timeouts {
    create = var.cluster_timeout
    update = var.cluster_timeout
    delete = var.cluster_timeout
  }
}

resource "google_container_node_pool" "node_pools" {
  for_each           = { for obj in var.node_pools : obj.node_pool_name => obj }
  provider           = google-beta
  name               = each.value.node_pool_name
  location           = local.gke_location
  node_locations     = contains(keys(var.node_pool_locations), each.value.node_pool_name) ? formatlist("${local.region}-%s", var.node_pool_locations[each.value.node_pool_name]) : (each.value.node_locations != null ? formatlist("${local.region}-%s", each.value.node_locations) : null)
  cluster            = google_container_cluster.k8s_cluster.name
  initial_node_count = each.value.node_count_min_per_zone
  max_pods_per_node  = each.value.max_pods_per_node
  dynamic "autoscaling" {
    for_each = each.value.node_count_max_per_zone > 0 ? [1] : []
    content {
      min_node_count  = each.value.node_count_min_per_zone
      max_node_count  = each.value.node_count_max_per_zone
      location_policy = var.location_policy
    }
  }
  management {
    auto_repair  = true
    auto_upgrade = true # keeps the node version up-to-date with the cluster master version
  }
  upgrade_settings {
    max_surge       = each.value.max_surge
    max_unavailable = each.value.max_unavailable
  }
  dynamic "network_config" {
    for_each = each.value.network_config == null ? [] : [each.value.network_config]
    iterator = network_config
    content {
      create_pod_range = false
      pod_range        = network_config.value.pod_range
    }
  }
  node_config {
    machine_type = each.value.machine_type
    disk_type    = each.value.disk_type
    disk_size_gb = each.value.disk_size_gb
    preemptible  = each.value.preemptible
    spot         = each.value.spot
    # Kubernetes node labels that can be used in node selectors to control how workloads are scheduled to nodes
    # Predefined kubernetes labels are set to address a bug in provider when removing all labels. Bug fixed in Google provider 6.18.1.
    # https://github.com/hashicorp/terraform-provider-google/issues/15848#issuecomment-2669370077
    labels = merge(local.predefined_node_resource_labels, each.value.node_labels)
    # Resource labels are used to manage resources in GCP organization and to breakdown resources.
    # GKE automatically adds several resource labels to node pools. They should not be modified or deleted.
    # see https://cloud.google.com/kubernetes-engine/docs/how-to/creating-managing-labels#automatically-applied-labels
    resource_labels = merge(
      local.predefined_node_resource_labels,
      { goog-gke-node-pool-provisioning-model = each.value.spot ? "spot" : "on-demand" },
      try(each.value.node_resource_labels, {})
    )
    service_account = module.gke_service_account.email
    oauth_scopes    = each.value.oauth_scopes == null ? local.oauth_scopes : each.value.oauth_scopes
    tags            = distinct(concat(local.default_network_tags, each.value.network_tags))
    dynamic "taint" {
      for_each = each.value.node_taints
      iterator = node_taint
      content {
        key    = node_taint.value.key
        value  = node_taint.value.value
        effect = node_taint.value.effect
      }
    }
    metadata = each.value.node_metadatas #see: https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/container_cluster#metadata
    dynamic "guest_accelerator" {
      for_each = each.value.gpu_type == null ? [] : [each.value.gpu_type]
      content {
        type  = guest_accelerator.value.type
        count = guest_accelerator.value.count
      }
    }
    shielded_instance_config {
      # set default values as per the defaults stated in google provider
      # see https://registry.terraform.io/providers/hashicorp/google/3.65.0/docs/resources/container_cluster
      enable_secure_boot          = coalesce(each.value.enable_node_integrity, false)
      enable_integrity_monitoring = coalesce(each.value.enable_node_integrity, true)
    }
    workload_metadata_config {
      mode = each.value.enable_gke_metadata_server && var.enable_workload_identity ? "GKE_METADATA" : "GCE_METADATA"
    }
    dynamic "kubelet_config" {
      # Kubelet configuration supported attributes available in provider 4.85.0
      # See https://registry.terraform.io/providers/hashicorp/google/4.85.0/docs/resources/container_cluster#nested_kubelet_config
      # See https://cloud.google.com/kubernetes-engine/docs/how-to/node-system-config#kubelet-options
      for_each = each.value.kubelet_config == null ? [] : [each.value.kubelet_config]
      iterator = kubelet_config
      content {
        # cpu_manager_policy must be set when kubelet_config is, but causes permadrift unless set to undocumented empty value. Bug fixed in Google provider v6.4.0.
        cpu_manager_policy   = lookup(kubelet_config.value, "cpu_manager_policy") != null ? lookup(kubelet_config.value, "cpu_manager_policy") : ""
        cpu_cfs_quota        = lookup(kubelet_config.value, "cpu_cfs_quota", null)
        cpu_cfs_quota_period = lookup(kubelet_config.value, "cpu_cfs_quota_period", null)
        pod_pids_limit       = lookup(kubelet_config.value, "pod_pids_limit", null)
      }
    }
  }
  lifecycle {
    ignore_changes = [
      initial_node_count # changes to this field triggers destruction/recreation. See https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/container_node_pool#initial_node_count
    ]
  }
  depends_on = [google_project_service.container_api]
  timeouts {
    create = var.node_pool_timeout
    update = var.node_pool_timeout
    delete = var.node_pool_timeout
  }
}

resource "kubernetes_namespace" "namespaces" {
  for_each = { for obj in var.namespaces : obj.name => obj }
  metadata {
    name        = each.value.name
    labels      = each.value.labels
    annotations = each.value.annotations
  }
  timeouts { delete = var.namespace_timeout }
  depends_on = [google_container_node_pool.node_pools]
}

resource "kubernetes_secret" "secrets" {
  for_each = { for obj in local.k8s_secrets : "${obj.namespace_name}:${obj.secret_name}" => obj }
  metadata {
    namespace = each.value.namespace_name
    name      = each.value.secret_name
  }
  data       = each.value.secret_data
  depends_on = [kubernetes_namespace.namespaces]
}

resource "google_compute_global_address" "static_ingress_ip" {
  for_each   = toset(var.ingress_ip_names)
  name       = format("ingress-%s-%s", each.value, var.name_suffix)
  depends_on = [google_project_service.networking_api, google_project_service.compute_api]
  timeouts {
    create = var.ip_address_timeout
    delete = var.ip_address_timeout
  }
}

resource "google_compute_address" "static_istio_ip" {
  for_each   = toset(var.istio_ip_names)
  name       = format("istio-%s-%s", each.value, var.name_suffix)
  depends_on = [google_project_service.networking_api]
  timeouts {
    create = var.ip_address_timeout
    delete = var.ip_address_timeout
  }
}

resource "google_compute_address" "static_nginx_ip" {
  for_each   = toset(var.nginx_ip_names)
  name       = format("nginx-%s-%s", each.value, var.name_suffix)
  depends_on = [google_project_service.networking_api]
  timeouts {
    create = var.ip_address_timeout
    delete = var.ip_address_timeout
  }
}

resource "helm_release" "nginx_ingress_controller" {
  # see https://kubernetes.github.io/ingress-nginx/deploy/#using-helm
  count            = var.nginx_controller.enabled ? 1 : 0
  name             = "nginx-ingress"
  namespace        = "nginx-ingress"
  create_namespace = true
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  version          = "4.11.5"

  values = [
    # values.yaml file contents copied from official repo at https://github.com/kubernetes/ingress-nginx/releases/tag/helm-chart-4.11.5
    file("${path.module}/helm/nginx-ingress-values.yaml")
  ]

  set_sensitive {
    name  = "controller.service.loadBalancerIP"
    value = google_compute_address.static_nginx_ip[var.nginx_controller.ip_name].address
  }

  set {
    name  = "controller.replicaCount"
    value = var.nginx_controller.replica_count
  }
  set {
    name  = "controller.resources.requests.memory"
    value = var.nginx_controller.memory_request
  }
  set {
    name  = "controller.resources.limits.memory"
    value = var.nginx_controller.memory_limit
  }
  set {
    name  = "controller.extraArgs.update-status"
    value = var.nginx_controller.update_status
  }

  depends_on = [google_container_cluster.k8s_cluster, google_compute_address.static_nginx_ip]
}

resource "google_compute_firewall" "cluster_firewall" {
  count         = length(local.firewall_ingress_ports) > 0 ? 1 : 0
  name          = local.cluster_firewall_name
  network       = var.vpc_network
  source_ranges = [var.master_private_ip_cidr]
  target_tags   = local.default_network_tags
  depends_on    = [google_container_node_pool.node_pools, google_project_service.networking_api]
  allow {
    protocol = "tcp"
    ports    = local.firewall_ingress_ports
  }
}

data "google_client_config" "google_client" {}
