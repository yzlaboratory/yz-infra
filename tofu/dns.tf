resource "porkbun_dns_record" "auth_a" {
  domain    = var.dns_zone
  subdomain = var.app_subdomain
  type      = "A"
  content   = hcloud_server.this.ipv4_address
  ttl       = 600
}

resource "porkbun_dns_record" "auth_aaaa" {
  domain    = var.dns_zone
  subdomain = var.app_subdomain
  type      = "AAAA"
  content   = hcloud_server.this.ipv6_address
  ttl       = 600
}

# gameday (svthalexweiler.de) — apex and www point at the shared VPS.
# These records existed manually at Porkbun before this migration; import them
# before the first apply so Terraform adopts them instead of creating duplicates.
locals {
  gameday_dns_records = {
    apex = null
    www  = "www"
  }
}

resource "porkbun_dns_record" "gameday_a" {
  for_each = local.gameday_dns_records

  domain    = var.gameday_dns_zone
  subdomain = each.value
  type      = "A"
  content   = hcloud_server.this.ipv4_address
  ttl       = 600
}

resource "porkbun_dns_record" "gameday_aaaa" {
  for_each = local.gameday_dns_records

  domain    = var.gameday_dns_zone
  subdomain = each.value
  type      = "AAAA"
  content   = hcloud_server.this.ipv6_address
  ttl       = 600
}
