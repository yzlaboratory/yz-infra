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
