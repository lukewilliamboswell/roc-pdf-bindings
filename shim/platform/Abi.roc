## The values that cross the WebAssembly host boundary. They are not part of
## the wire format: wrappers never see them, only the Zig host does, through
## the generated `shim/host/roc_platform_abi.zig`.
Abi := [].{
	## One entry of the request's resource table, keyed by name.
	Resource := { bytes : List(U8), name : Str }

	## PDF bytes, or the diagnostics response JSON (a `Wire.Response`).
	Outcome := [Pdf(List(U8)), Rejected(List(U8))]
}
