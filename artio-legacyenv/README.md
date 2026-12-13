# artio-legacyenv

Honours the environment variables this product had before it was called
Artio. Each `SNOOK_X` without an `ARTIO_X` beside it is copied to `ARTIO_X`
before anything reads the environment, with a one-line deprecation warning.

A command opts in with a blank import:

```go
import _ "github.com/xogtatech/artio-ingest/artio-legacyenv"
```

It depends on nothing beyond the Go standard library.

## Licence

Apache License 2.0; see [LICENSE](LICENSE) and [NOTICE](NOTICE). This module
is Apache-2.0 so that Apache-licensed modules such as `artio-decode` can
require it; the rest of this repository is under the Business Source License
1.1 (see the repository root).
