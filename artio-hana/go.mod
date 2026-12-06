module github.com/XogtaTech/artio-hana

go 1.26.11

require (
	github.com/SAP/go-hdb v1.18.4
	github.com/XogtaTech/artio-connect v0.0.0
)

require golang.org/x/text v0.42.0 // indirect

replace github.com/XogtaTech/artio-connect => ../artio-connect
