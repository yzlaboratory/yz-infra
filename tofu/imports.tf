# Pre-existing Porkbun records for svthalexweiler.de that OpenTofu now manages.
# Import before the first apply so the DNS cutover updates them in place.

import {
  to = porkbun_dns_record.gameday_a["apex"]
  id = "532299614_svthalexweiler.de_A"
}

import {
  to = porkbun_dns_record.gameday_a["www"]
  id = "532299655_svthalexweiler.de_A"
}

import {
  to = porkbun_dns_record.gameday_aaaa["apex"]
  id = "615398716_svthalexweiler.de_AAAA"
}

import {
  to = porkbun_dns_record.gameday_aaaa["www"]
  id = "615398728_svthalexweiler.de_AAAA"
}
