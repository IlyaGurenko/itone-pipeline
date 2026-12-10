ui = true
disable_mlock = true

storage "file" {
  # /vault/file — штатный каталог образа hashicorp/vault (владелец vault:vault).
  # Каталога /vault/data в образе нет: при монтировании туда named volume
  # Docker создаёт его от root, и Vault падает с "permission denied".
  path = "/vault/file"
}

listener "tcp" {
  address     = "0.0.0.0:8200"
  tls_disable = true
}

api_addr = "http://vault:8200"
