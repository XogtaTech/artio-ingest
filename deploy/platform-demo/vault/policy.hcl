# What the demo's runs may read: the platform's secrets and nothing else.
path "secret/data/artio/*"     { capabilities = ["read"] }
path "secret/metadata/artio/*" { capabilities = ["read", "list"] }
