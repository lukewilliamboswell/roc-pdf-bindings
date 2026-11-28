import pf.Abi
import RequestJson

## The shim's own limits: the one definition of their defaults, and the
## selection of each from the `rp_render` arguments, where `0` keeps the
## default. See docs/limits.md for what each bounds and why its default is
## what it is. The host enforces the sixth limit, `max_memory_bytes`.
Limits := [].{
	Selected := { json : RequestJson.Limits, max_resource_bytes : U64, max_resource_count : U64 }.{
		is_eq : _
	}

	## 16 MiB of request JSON.
	default_json_bytes : U64
	default_json_bytes = 16_777_216

	## Room for every nesting the facade's default budgets allow (16
	## containers, 4 lists, 8 inline levels, a table), with margin.
	default_json_depth : U64
	default_json_depth = 128

	## The items of one array or members of one object: the facade's largest
	## default count budget, `max_text_units`.
	default_json_items : U64
	default_json_items = 1_000_000

	default_resource_count : U64
	default_resource_count = 1024

	## 256 MiB in total: four images at the facade's 64 MiB encoded-image
	## default.
	default_resource_bytes : U64
	default_resource_bytes = 268_435_456

	defaults : Selected
	defaults = Limits.select({ max_json_bytes: 0, max_json_depth: 0, max_json_items: 0, max_resource_bytes: 0, max_resource_count: 0 })

	select : Abi.Limits -> Selected
	select = |given| {
		json: {
			max_bytes: or_default(given.max_json_bytes, Limits.default_json_bytes),
			max_depth: or_default(given.max_json_depth, Limits.default_json_depth),
			max_items: or_default(given.max_json_items, Limits.default_json_items),
		},
		max_resource_bytes: or_default(given.max_resource_bytes, Limits.default_resource_bytes),
		max_resource_count: or_default(given.max_resource_count, Limits.default_resource_count),
	}
}

or_default : U32, U64 -> U64
or_default = |given, default| if given == 0 default else given.to_u64()

expect Limits.defaults.json.max_depth == 128
expect Limits.select({ max_json_bytes: 7, max_json_depth: 0, max_json_items: 4_294_967_295, max_resource_bytes: 1, max_resource_count: 0 }) == { json: { max_bytes: 7, max_depth: 128, max_items: 4_294_967_295 }, max_resource_bytes: 1, max_resource_count: 1024 }
