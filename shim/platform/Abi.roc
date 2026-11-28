## The values that cross the WebAssembly host boundary. They are not part of
## the wire format: wrappers never see them, only the Zig host does, through
## the generated `shim/host/roc_platform_abi.zig`.
Abi := [].{
	## One entry of the request's resource table, keyed by name.
	Resource := { bytes : List(U8), name : Str }

	## The shim's limits, from the arguments of `rp_render`. `0` selects the
	## module default, which `shim/app/Limits.roc` defines. The host enforces
	## the sixth limit, `max_memory_bytes`, itself.
	Limits := {
		max_json_bytes : U32,
		max_json_depth : U32,
		max_json_items : U32,
		max_resource_bytes : U32,
		max_resource_count : U32,
	}

	## PDF bytes, or the diagnostics response JSON (a `Wire.Response`).
	Outcome := [Pdf(List(U8)), Rejected(List(U8))]
}
