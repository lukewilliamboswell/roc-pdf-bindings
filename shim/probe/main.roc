app [render] { pf: platform "../platform/main.roc" }

import pf.Abi

## A test app on the shipping platform, built by `scripts/build.py --probe`
## into `build/probe.wasm`. It exercises the host, not roc-pdf: what a Roc
## `crash`, `dbg` and a failed `expect` do, resource ownership, and the
## memory cap, without the two-minute build of the real module. The request
## "JSON" is a command word:
##
## - `crash`: a Roc `crash`.
## - `dbg`: a `dbg`, then the empty PDF.
## - `expect`: a failing `expect`, then the empty PDF.
## - `alloc`: a list of `max_json_nodes` bytes of 7, returned as the PDF.
## - `resources`: each resource as `name=bytes;`, returned as the PDF.
## - anything else: the request bytes, returned as the diagnostics.
render : List(U8), List(Abi.Resource), Abi.Limits -> Abi.Outcome
render = |json, resources, limits| {
	command = match Str.from_utf8(json) {
		Ok(text) => text
		Err(_) => ""
	}
	match command {
		"crash" => crash "probe: crash requested"
		"dbg" => {
			dbg command
			Pdf([])
		}
		"expect" => {
			expect command == "never"
			Pdf([])
		}
		"alloc" => Pdf(List.repeat(7, limits.max_json_nodes.to_u64()))
		"resources" => {
			var $out = []
			for resource in resources {
				for byte in resource.name.to_utf8() {
					$out = $out.append(byte)
				}
				$out = $out.append('=')
				for byte in resource.bytes {
					$out = $out.append(byte)
				}
				$out = $out.append(';')
			}
			Pdf($out)
		}
		_ => Rejected(json)
	}
}
