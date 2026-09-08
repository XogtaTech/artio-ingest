module github.com/XogtaTech/snook-run

go 1.26.8

require (
	github.com/XogtaTech/snook-obs v0.0.0
	github.com/XogtaTech/snook-secrets v0.0.0
	gopkg.in/yaml.v3 v3.0.1
)

require (
	github.com/kr/pretty v0.3.1 // indirect
	github.com/rogpeppe/go-internal v1.14.1 // indirect
	gopkg.in/check.v1 v1.0.0-20201130134442-10cb98267c6c // indirect
)

replace github.com/XogtaTech/snook-obs => ../snook-obs

replace github.com/XogtaTech/snook-secrets => ../snook-secrets
