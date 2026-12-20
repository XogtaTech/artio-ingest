"""Validate a artio evidence bundle with Artio Orchestra's own validator.

The point is to run Artio Orchestra's code rather than a restatement of it. Importing the
module outright pulls in its whole dependency chain (fastavro and friends), so
the two functions that matter are lifted out of the source by AST and executed
on their own — they are pure stdlib, and lifting them means the test fails when
Artio Orchestra changes its rules rather than when someone forgets to mirror a change.

    python3 validate_with_artio_orchestra.py <bundle.json> <path/to/artio-orchestra/governance.py>
"""
import ast
import json
import sys

bundle_path, governance_path = sys.argv[1], sys.argv[2]

source = open(governance_path, encoding="utf-8").read()
tree = ast.parse(source)

wanted_functions = {"_validate_bundle"}
wanted_constants = {"BUNDLE_SCHEMA_VERSION"}
lifted = []
for node in tree.body:
    if isinstance(node, ast.FunctionDef) and node.name in wanted_functions:
        lifted.append(node)
    elif isinstance(node, ast.Assign):
        for target in node.targets:
            if isinstance(target, ast.Name) and target.id in wanted_constants:
                lifted.append(node)

if not any(isinstance(n, ast.FunctionDef) for n in lifted):
    sys.exit("could not lift _validate_bundle from {}".format(governance_path))

namespace = {"re": __import__("re"), "json": json}
# nosemgrep: python.lang.security.audit.exec-detected.exec-detected -- test-only: compiles just _validate_bundle and BUNDLE_SCHEMA_VERSION, AST-lifted from artio-orchestra's governance.py (ARTIO_ORCHESTRA_SRC) for orchestracontract_test.go
exec(compile(ast.Module(body=lifted, type_ignores=[]), governance_path, "exec"), namespace)  # nosec B102 -- test-only: compiles just _validate_bundle and BUNDLE_SCHEMA_VERSION, AST-lifted from artio-orchestra's governance.py (ARTIO_ORCHESTRA_SRC) for orchestracontract_test.go

with open(bundle_path, encoding="utf-8") as stream:
    bundle = json.load(stream)

namespace["_validate_bundle"](bundle)
print("valid against Artio Orchestra schema_version " + namespace["BUNDLE_SCHEMA_VERSION"])
