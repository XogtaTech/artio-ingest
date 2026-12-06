package main

// The connectors this build reads through the published contract
// (artio-connect). Each registers itself by kind when imported; `artio-extract
// connect -kinds` lists them, and a contract names one as its source.kind.
import (
	_ "github.com/XogtaTech/artio-hana"
)
