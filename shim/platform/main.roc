platform ""
    requires {} { render : List(U8), List(Abi.Resource), Abi.Limits -> Abi.Outcome }
    exposes [Abi, Wire]
    packages {}
    provides { "roc_pdf_render": render_for_host }
    targets: {
        inputs_dir: "targets/",
        wasm32: {
            inputs: ["host.wasm", app],
            output: Shared,
            exports: ["rp_abi_version", "rp_alloc", "rp_add_resource", "rp_render", "rp_result_ptr", "rp_result_len", "rp_reset", "rp_last_trap", "rp_heap_stat"],
        },
    }

import Abi
import Wire

## The module's one entrypoint. The host passes the request JSON, the
## resource table and the shim's limits; the result is PDF bytes or the
## diagnostics JSON.
render_for_host : List(U8), List(Abi.Resource), Abi.Limits -> Abi.Outcome
render_for_host = |json, resources, limits| render(json, resources, limits)
