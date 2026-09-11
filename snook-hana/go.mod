module github.com/XogtaTech/snook-hana

go 1.26.8

require (
	github.com/SAP/go-hdb v1.18.4
	github.com/XogtaTech/snook-connect v0.0.0
)

require golang.org/x/text v0.42.0 // indirect

replace github.com/XogtaTech/snook-connect => ../snook-connect
