resource "vault_policy" "admin" {
  name = "admin"

  policy = <<-EOT
    path "kv/*" {
      capabilities = ["create", "read", "update", "delete", "list", "patch"]
    }
    path "auth/*" {
      capabilities = ["create", "read", "update", "delete", "list", "sudo"]
    }
    path "sys/policies/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "sys/mounts*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
    path "sys/auth*" {
      capabilities = ["create", "read", "update", "delete", "list", "sudo"]
    }
    path "sys/health" {
      capabilities = ["read"]
    }
    path "sys/audit*" {
      capabilities = ["read", "list", "sudo"]
    }
    path "sys/storage/raft/snapshot" {
      capabilities = ["read"]
    }
    path "identity/*" {
      capabilities = ["create", "read", "update", "delete", "list"]
    }
  EOT
}

resource "vault_policy" "fleet_host" {
  name = "fleet-host"

  policy = <<-EOT
    path "kv/data/shared/*" {
      capabilities = ["read"]
    }
    path "kv/data/{{identity.entity.aliases.${vault_auth_backend.cert.accessor}.name}}/*" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_policy" "secrets" {
  name = "secrets"

  policy = <<-EOT
    path "sys/storage/raft/snapshot" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_policy" "experimental_skin" {
  name = "experimental-skin"

  policy = <<-EOT
    path "kv/data/shared/*" {
      capabilities = ["read"]
    }
    path "kv/data/experimental-skin.home.t4t.net/*" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_policy" "iris" {
  name = "iris"

  # iris is untrusted and intentionally gets no access to kv/data/shared/*
  policy = <<-EOT
    path "kv/data/iris.sfo.t4t.net/*" {
      capabilities = ["read"]
    }
  EOT
}
