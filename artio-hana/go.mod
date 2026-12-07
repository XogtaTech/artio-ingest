module github.com/xogtatech/artio-hana

go 1.26.0

require (
	github.com/SAP/go-hdb v1.18.4
	github.com/xogtatech/artio-connect v1.0.0
)

require golang.org/x/text v0.42.0 // indirect

// Development only: the in-tree copy of the contract. RELEASE.md says when
// this goes — after artio-connect v1.0.0 is tagged, and before this module is.
replace github.com/xogtatech/artio-connect => ../artio-connect
