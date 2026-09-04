# What the demo's runs may read: the platform's secrets and nothing else.
path "secret/data/snook/*"     { capabilities = ["read"] }
path "secret/metadata/snook/*" { capabilities = ["read", "list"] }
