## A glue-only platform, never built into a module. Its one provided
## function mentions `Wire.Request` and `Wire.Response`, which makes every
## wire type reachable in the type table `roc glue` hands to
## `glue/BindingsGlue.roc`. It lives beside `Wire.roc` because a platform
## can only expose modules from its own directory.
platform ""
    requires {} { seed : {} -> {} }
    exposes [Wire]
    packages {}
    provides { "schema_root": schema_root_for_host }
    targets: {}

import Wire

schema_root_for_host : Wire.Request -> Wire.Response
schema_root_for_host = |_| { diagnostics: [], error: InvalidRequest, truncated: False }
