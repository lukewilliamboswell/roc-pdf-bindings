import pf.Abi
import pf.Wire
import pdf.Color
import pdf.Document
import pdf.Font
import pdf.Image
import pdf.Layout
import pdf.Pdf
import pdf.Scene
import pdf.Theme
import Decode

## The mapping from wire values to the `Pdf` facade.
##
## Every wire union is matched exhaustively, so a new variant does not
## compile until it is mapped here, and a new required facade field does not
## compile until the wire type carries it. An omitted wire field takes its
## default from the facade's own default value (`Pdf.Options.default`,
## `Theme.default`, or a facade record built with only its required fields),
## never from a copy of the default here.
##
## The mapping fails, with a JSON Pointer path, only where the wire names
## something the request must supply: a resource key, a registered font face,
## or one of the two placeholder shapes the wire format still carries
## (`page_break` and `keep_with_next`). Font registration and policy errors
## from the package are reported at the font they concern.
ToDocument := [].{
	## The document and options of a decoded request. Resources must be
	## unique by name and each must be referenced by the request.
	request : Wire.Request, List(Abi.Resource) -> Try({ document : Document, options : Pdf.Options }, Wire.Response)
	request = |wire, resources| {
		check_resources(resources, resource_keys(wire))?
		mapped = options_with_faces(wire.options, resources)?
		mapped_document = map_document(wire.document, { faces: mapped.faces, resources }, "/document")?
		Ok({ document: mapped_document, options: mapped.options })
	}

	## Every resource key the request names, in request order, with
	## repetitions.
	resource_keys : Wire.Request -> List(Str)
	resource_keys = |wire| {
		var $keys = []
		match wire.options.fonts {
			Set(fonts) =>
				for font in fonts {
					$keys = match font {
						File({ bytes, .. }) => $keys.append(bytes)
						BuiltIn(_) => $keys
					}
				}
			Unset => {}
		}
		match wire.document.associated_files {
			Set(files) =>
				for file in files {
					$keys = $keys.append(file.bytes)
				}
			Unset => {}
		}
		$keys = match wire.document.page_templates {
			Set(templates) => keys_page_templates($keys, templates)
			Unset => $keys
		}
		keys_blocks($keys, wire.document.contents)
	}

	## `Pdf.Options` from the wire options, with no caller fonts.
	options : Wire.Options, List(Abi.Resource) -> Try(Pdf.Options, Wire.Response)
	options = |wire, resources| options_with_faces(wire, resources).map_ok(|mapped| mapped.options)

	document : Wire.Document, List(Abi.Resource) -> Try(Document, Wire.Response)
	document = |wire, resources| map_document(wire, { faces: [], resources }, "/document")
}

# ---------------------------------------------------------------------------
# Context, rejections and small helpers
# ---------------------------------------------------------------------------

## A registered face and the name its `Font` entry gave it.
NamedFace : { face : Font.FaceId, name : Str }

## What a fallible mapping consults: the registered faces and the resource
## table.
Context : { faces : List(NamedFace), resources : List(Abi.Resource) }

rejection : Wire.ErrorKind, Str, Str, Str -> Wire.Response
rejection = |kind, feature, path, message| {
	code = match kind {
		InvalidResource => "invalid_resource"
		InvalidDocument => "invalid_document"
		InvalidRequest => "invalid_request"
		LimitExceeded => "limit_exceeded"
		UnsupportedFeature => "unsupported_feature"
	}
	{ diagnostics: [{ code, details: [], feature: Set(feature), message, path: Set(path) }], error: kind, truncated: False }
}

## The value of an optional wire field, or the facade's default.
pick : [Set(a), Unset], a -> a
pick = |wire, default| match wire {
	Set(value) => value
	Unset => default
}

## An optional wire field mapped, or the facade's default.
pick_map : [Set(a), Unset], b, (a -> b) -> b
pick_map = |wire, default, map| match wire {
	Set(value) => map(value)
	Unset => default
}

check_resources : List(Abi.Resource), List(Str) -> Try({}, Wire.Response)
check_resources = |resources, keys| {
	var $seen = List.with_capacity(resources.len())
	for resource in resources {
		if $seen.contains(resource.name) {
			return Err(rejection(InvalidResource, "wire.duplicate_resource", "", "resource \"${resource.name}\" is supplied more than once"))
		}
		if !keys.contains(resource.name) {
			return Err({ diagnostics: [{ code: "invalid_resource", details: [], feature: Set("wire.unreferenced_resource"), message: "resource \"${resource.name}\" is not referenced by the request", path: Unset }], error: InvalidResource, truncated: False })
		}
		$seen = $seen.append(resource.name)
	}
	Ok({})
}

resource_bytes : Context, Str, Str -> Try(List(U8), Wire.Response)
resource_bytes = |context, key, path| {
	for resource in context.resources {
		if resource.name == key {
			return Ok(resource.bytes)
		}
	}
	Err(rejection(InvalidResource, "wire.missing_resource", path, "resource \"${key}\" is not in the resource table"))
}

face_id : List(NamedFace), Str, Str -> Try(Font.FaceId, Wire.Response)
face_id = |faces, name, path| {
	for named in faces {
		if named.name == name {
			return Ok(named.face)
		}
	}
	Err(rejection(InvalidRequest, "wire.unknown_face", path, "no font in options.fonts is named \"${name}\""))
}

length : Wire.Length -> Layout.Unit
length = |wire| match wire {
	Millipoints(value) => Layout.Unit.millipoints(value)
	Points(value) => Layout.Unit.points(value.to_i64())
}

point : Wire.Point -> Layout.Point
point = |wire| { x: length(wire.x), y: length(wire.y) }

size : Wire.Size -> Layout.Size
size = |wire| { height: length(wire.height), width: length(wire.width) }

rect : Wire.Rect -> Layout.Rect
rect = |wire| { origin: { x: length(wire.x), y: length(wire.y) }, size: { height: length(wire.height), width: length(wire.width) } }

color : Wire.Color -> Color.SourceValue
color = |wire| match wire {
	Gray16({ level }) => Color.gray16(level)
	Gray8({ level }) => Color.gray8(level)
	Srgb16({ blue, green, red }) => Color.srgb16({ blue, green, red })
	Srgb8({ blue, green, red }) => Color.srgb8({ blue, green, red })
}

align : Wire.Align -> Pdf.Align
align = |wire| match wire {
	Center => Center
	End => End
	Start => Start
}

# ---------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------

## The caller font registry while options are mapped, if there is one.
Fonts : [BuiltInFonts, Registry({ faces : List(NamedFace), registry : Font.Registry })]

options_with_faces : Wire.Options, List(Abi.Resource) -> Try({ faces : List(NamedFace), options : Pdf.Options }, Wire.Response)
options_with_faces = |wire, resources| {
	d = Pdf.Options.default
	registered = match wire.fonts {
		Set(fonts) => font_registry(fonts, resources, "/options/fonts")?
		Unset => BuiltInFonts
	}
	themed = match wire.theme {
		Set(theme_wire) => theme_with_fonts(theme_wire, registered, "/options/theme")?
		Unset => { fonts: registered, theme: d.theme }
	}
	{ faces, fonts } = match themed.fonts {
		Registry(state) => { faces: state.faces, fonts: Registered(state.registry) }
		BuiltInFonts => { faces: [], fonts: BuiltIn }
	}
	Ok({
		faces,
		options: {
			artifact_text_budgets: pick_map(wire.artifact_text_budgets, d.artifact_text_budgets, artifact_text_budgets),
			attachment_budgets: pick_map(wire.attachment_budgets, d.attachment_budgets, attachment_budgets),
			budgets: pick_map(wire.budgets, d.budgets, budgets),
			chunk_retention: d.chunk_retention,
			compression: pick_map(wire.compression, d.compression, compression),
			fonts,
			form_budgets: pick_map(wire.form_budgets, d.form_budgets, form_budgets),
			image_budgets: pick_map(wire.image_budgets, d.image_budgets, image_budgets),
			max_pages: pick(wire.max_pages, d.max_pages),
			metadata_budgets: pick_map(wire.metadata_budgets, d.metadata_budgets, metadata_budgets),
			page_size: pick_map(wire.page_size, d.page_size, page_size),
			profile: pick_map(wire.profile, d.profile, profile),
			source_budgets: pick_map(wire.source_budgets, d.source_budgets, source_budgets),
			theme: themed.theme,
			wtpdf: pick_map(wire.wtpdf, d.wtpdf, wtpdf),
		},
	})
}

profile : Wire.Profile -> Pdf.Profile
profile = |wire| match wire {
	AccessibleArchive => AccessibleArchive
	AccessibleArchiveWithFiles => AccessibleArchiveWithFiles
	AccessibleForm => AccessibleForm
	Archive => Archive
	ArchiveWithFiles => ArchiveWithFiles
	Standard => Standard
}

wtpdf : Wire.WtpdfDeclaration -> Pdf.WtpdfDeclaration
wtpdf = |wire| match wire {
	DeclareAccessibility => DeclareAccessibility
	NoWtpdfDeclaration => NoWtpdfDeclaration
}

compression : Wire.Compression -> Pdf.Compression
compression = |wire| match wire {
	Balanced => Balanced
	Fastest => Fastest
	Smallest => Smallest
}

page_size : Wire.PageSize -> Pdf.PageSize
page_size = |wire| match wire {
	A4 => A4
	A4Landscape => A4Landscape
	Custom(sides) => Custom(size(sides))
	Letter => Letter
	LetterLandscape => LetterLandscape
}

budgets : Wire.Budgets -> Pdf.Budgets
budgets = |w| {
	d = Pdf.Budgets.default
	{
		max_annotations: pick(w.max_annotations, d.max_annotations),
		max_bibliography_target_bytes: pick(w.max_bibliography_target_bytes, d.max_bibliography_target_bytes),
		max_container_depth: pick(w.max_container_depth, d.max_container_depth),
		max_content_bytes: pick(w.max_content_bytes, d.max_content_bytes),
		max_content_items: pick(w.max_content_items, d.max_content_items),
		max_contents_entries: pick(w.max_contents_entries, d.max_contents_entries),
		max_contents_requests: pick(w.max_contents_requests, d.max_contents_requests),
		max_contents_scan_blocks: pick(w.max_contents_scan_blocks, d.max_contents_scan_blocks),
		max_contents_title_overrides: pick(w.max_contents_title_overrides, d.max_contents_title_overrides),
		max_destination_name_bytes: pick(w.max_destination_name_bytes, d.max_destination_name_bytes),
		max_destinations: pick(w.max_destinations, d.max_destinations),
		max_drawing_group_depth: pick(w.max_drawing_group_depth, d.max_drawing_group_depth),
		max_flow_reference_layout_work: pick(w.max_flow_reference_layout_work, d.max_flow_reference_layout_work),
		max_flow_reference_passes: pick(w.max_flow_reference_passes, d.max_flow_reference_passes),
		max_flow_reference_state_units: pick(w.max_flow_reference_state_units, d.max_flow_reference_state_units),
		max_font_glyphs: pick(w.max_font_glyphs, d.max_font_glyphs),
		max_font_mapping_scalars: pick(w.max_font_mapping_scalars, d.max_font_mapping_scalars),
		max_font_mappings: pick(w.max_font_mappings, d.max_font_mappings),
		max_font_to_unicode_bytes: pick(w.max_font_to_unicode_bytes, d.max_font_to_unicode_bytes),
		max_index_entries: pick(w.max_index_entries, d.max_index_entries),
		max_index_locations: pick(w.max_index_locations, d.max_index_locations),
		max_index_targets_per_term: pick(w.max_index_targets_per_term, d.max_index_targets_per_term),
		max_index_term_bytes: pick(w.max_index_term_bytes, d.max_index_term_bytes),
		max_inline_depth: pick(w.max_inline_depth, d.max_inline_depth),
		max_link_quads: pick(w.max_link_quads, d.max_link_quads),
		max_list_depth: pick(w.max_list_depth, d.max_list_depth),
		max_objects: pick(w.max_objects, d.max_objects),
		max_outline_depth: pick(w.max_outline_depth, d.max_outline_depth),
		max_outline_entries: pick(w.max_outline_entries, d.max_outline_entries),
		max_outline_title_bytes: pick(w.max_outline_title_bytes, d.max_outline_title_bytes),
		max_page_label_prefix_bytes: pick(w.max_page_label_prefix_bytes, d.max_page_label_prefix_bytes),
		max_page_label_ranges: pick(w.max_page_label_ranges, d.max_page_label_ranges),
		max_paint_items: pick(w.max_paint_items, d.max_paint_items),
		max_payload_bytes: pick(w.max_payload_bytes, d.max_payload_bytes),
		max_reference_page_label_bytes: pick(w.max_reference_page_label_bytes, d.max_reference_page_label_bytes),
		max_semantic_depth: pick(w.max_semantic_depth, d.max_semantic_depth),
		max_source_script_runs: pick(w.max_source_script_runs, d.max_source_script_runs),
		max_table_grid_work: pick(w.max_table_grid_work, d.max_table_grid_work),
		max_table_key_bytes: pick(w.max_table_key_bytes, d.max_table_key_bytes),
		max_text_units: pick(w.max_text_units, d.max_text_units),
		max_uri_bytes: pick(w.max_uri_bytes, d.max_uri_bytes),
	}
}

metadata_budgets : Wire.MetadataBudgets -> Pdf.MetadataBudgets
metadata_budgets = |w| {
	d = Pdf.MetadataBudgets.default
	{
		max_language_bytes: pick(w.max_language_bytes, d.max_language_bytes),
		max_title_bytes: pick(w.max_title_bytes, d.max_title_bytes),
		max_xmp_bytes: pick(w.max_xmp_bytes, d.max_xmp_bytes),
	}
}

attachment_budgets : Wire.AttachmentBudgets -> Pdf.AttachmentBudgets
attachment_budgets = |w| {
	d = Pdf.AttachmentBudgets.default
	{
		max_description_bytes: pick(w.max_description_bytes, d.max_description_bytes),
		max_file_bytes: pick(w.max_file_bytes, d.max_file_bytes),
		max_files: pick(w.max_files, d.max_files),
		max_media_type_bytes: pick(w.max_media_type_bytes, d.max_media_type_bytes),
		max_total_bytes: pick(w.max_total_bytes, d.max_total_bytes),
	}
}

form_budgets : Wire.FormBudgets -> Pdf.FormBudgets
form_budgets = |w| {
	d = Pdf.Options.default.form_budgets
	{
		max_field_id_bytes: pick(w.max_field_id_bytes, d.max_field_id_bytes),
		max_field_label_bytes: pick(w.max_field_label_bytes, d.max_field_label_bytes),
		max_fields: pick(w.max_fields, d.max_fields),
	}
}

image_budgets : Wire.ImageBudgets -> Image.Budgets
image_budgets = |w| {
	d = Image.Budgets.default
	{
		max_decoded_bytes: pick(w.max_decoded_bytes, d.max_decoded_bytes),
		max_encoded_bytes: pick(w.max_encoded_bytes, d.max_encoded_bytes),
		max_height: pick(w.max_height, d.max_height),
		max_identity_comparison_bytes: pick(w.max_identity_comparison_bytes, d.max_identity_comparison_bytes),
		max_identity_hash_bytes: pick(w.max_identity_hash_bytes, d.max_identity_hash_bytes),
		max_markers: pick(w.max_markers, d.max_markers),
		max_resources: pick(w.max_resources, d.max_resources),
		max_width: pick(w.max_width, d.max_width),
	}
}

source_budgets : Wire.SourceBudgets -> Pdf.SourceBudgets
source_budgets = |w| {
	d = Pdf.Options.default.source_budgets
	{
		max_foregrounds: pick(w.max_foregrounds, d.max_foregrounds),
		max_input_bytes: pick(w.max_input_bytes, d.max_input_bytes),
		max_lines: pick(w.max_lines, d.max_lines),
		max_output_bytes: pick(w.max_output_bytes, d.max_output_bytes),
	}
}

artifact_text_budgets : Wire.ArtifactTextBudgets -> Pdf.ArtifactTextBudgets
artifact_text_budgets = |w| {
	d = Pdf.Options.default.artifact_text_budgets
	{
		max_attached_source_units: pick(w.max_attached_source_units, d.max_attached_source_units),
		max_attached_sources: pick(w.max_attached_sources, d.max_attached_sources),
		max_drawing_labels: pick(w.max_drawing_labels, d.max_drawing_labels),
		max_furniture_items: pick(w.max_furniture_items, d.max_furniture_items),
		max_furniture_pieces: pick(w.max_furniture_pieces, d.max_furniture_pieces),
		max_page_label_bytes: pick(w.max_page_label_bytes, d.max_page_label_bytes),
		max_source_hash_probes: pick(w.max_source_hash_probes, d.max_source_hash_probes),
		max_source_inputs: pick(w.max_source_inputs, d.max_source_inputs),
		max_source_script_runs: pick(w.max_source_script_runs, d.max_source_script_runs),
		max_source_table_slots: pick(w.max_source_table_slots, d.max_source_table_slots),
		max_text_units: pick(w.max_text_units, d.max_text_units),
	}
}

# ---------------------------------------------------------------------------
# Fonts and theme
# ---------------------------------------------------------------------------

## Registers the fonts in order. Each name must be unique.
font_registry : List(Wire.Font), List(Abi.Resource), Str -> Try(Fonts, Wire.Response)
font_registry = |fonts, resources, path| {
	var $registry = Font.Registry.empty
	var $faces = List.with_capacity(fonts.len())
	var $position = 0
	for font in fonts {
		font_path = Decode.index(path, $position)
		name = match font {
			BuiltIn(built_in) => built_in.name
			File(file) => file.name
		}
		for named in $faces {
			if named.name == name {
				return Err(rejection(InvalidRequest, "wire.duplicate_font_name", Decode.child(font_path, "name"), "font name \"${name}\" is used more than once"))
			}
		}
		registered = match font {
			BuiltIn(built_in) => $registry.register_built_in(pick_map(built_in.limits, Font.ValidationLimits.default, font_limits))
			File(file) => {
				bytes = resource_bytes({ faces: [], resources }, file.bytes, Decode.child(font_path, "bytes"))?
				registration = { provision: shaping_provision(file.provision), scripts: file.scripts.map(Font.Script.from_iso15924) }
				$registry.register({ bytes, registration, limits: pick_map(file.limits, Font.ValidationLimits.default, font_limits) })
			}
		}
		done = match registered {
			Ok(value) => value
			Err(problem) => return Err(rejection(InvalidResource, "font.invalid_resource", font_path, "font \"${name}\" was not registered: ${Str.inspect(problem)}"))
		}
		$registry = done.registry
		$faces = $faces.append({ face: done.face, name })
		$position = $position + 1
	}
	Ok(Registry({ faces: $faces, registry: $registry }))
}

font_limits : Wire.FontLimits -> Font.ValidationLimits
font_limits = |wire| Font.ValidationLimits.make({ max_bytes: wire.max_bytes, max_cmap_mappings: wire.max_cmap_mappings, max_glyphs: wire.max_glyphs, max_tables: wire.max_tables })

shaping_provision : Wire.ShapingProvision -> Font.ShapingProvision
shaping_provision = |wire| match wire {
	AdvancedRunsRequired => AdvancedRunsRequired
	BuiltIn => BuiltIn
	PackagedCoverageOnly => PackagedCoverageOnly
}

font_family : Wire.FontFamily -> Font.Family
font_family = |wire| match wire {
	Mono => Mono
	Sans => Sans
	Serif => Serif
}

font_style : Wire.FontStyle -> Font.Style
font_style = |wire| match wire {
	Bold => Bold
	BoldItalic => BoldItalic
	Italic => Italic
	Regular => Regular
}

family_faces : Wire.FamilyFaces, List(NamedFace), Str -> Try(Font.FamilyFaces, Wire.Response)
family_faces = |wire, faces, path| {
	style = |wire_face, field| match wire_face {
		Set(name) => face_id(faces, name, Decode.child(path, field)).map_ok(|found| Available(found))
		Unset => Ok(Unavailable)
	}
	Ok({
		bold: style(wire.bold, "bold")?,
		bold_italic: style(wire.bold_italic, "bold_italic")?,
		italic: style(wire.italic, "italic")?,
		regular: face_id(faces, wire.regular, Decode.child(path, "regular"))?,
	})
}

## The theme, after building any font policy it selects into the registry.
theme_with_fonts : Wire.Theme, Fonts, Str -> Try({ fonts : Fonts, theme : Theme }, Wire.Response)
theme_with_fonts = |wire, fonts, path| {
	selection_path = Decode.child(path, "font_selection")
	{ selection, updated } = match wire.font_selection {
		Unset => { selection: Theme.default.font_selection, updated: fonts }
		Set(StyleFaces) => { selection: StyleFaces, updated: fonts }
		Set(Policy(names)) => match fonts {
			BuiltInFonts => return Err(rejection(InvalidRequest, "wire.font_policy", selection_path, "a font policy selects registered faces, but options.fonts is absent"))
			Registry(state) => {
				var $ids = List.with_capacity(names.len())
				var $position = 0
				for name in names {
					$ids = $ids.append(face_id(state.faces, name, Decode.index(Decode.child(selection_path, "policy"), $position))?)
					$position = $position + 1
				}
				built = match state.registry.with_policy($ids) {
					Ok(value) => value
					Err(problem) => return Err(rejection(InvalidResource, "font.invalid_policy", selection_path, "the font policy was not built: ${Str.inspect(problem)}"))
				}
				{ selection: Policy(built.policy), updated: Registry({ faces: state.faces, registry: built.registry }) }
			}
		}
	}
	faces = match updated {
		Registry(state) => state.faces
		BuiltInFonts => []
	}
	mapped = theme(wire, faces, selection, path)?
	Ok({ fonts: updated, theme: mapped })
}

theme : Wire.Theme, List(NamedFace), Theme.FontSelection, Str -> Try(Theme, Wire.Response)
theme = |wire, faces, selection, path| {
	d = Theme.default
	body = match wire.body {
		Set(style) => {
			s = text_style(style, { color: d.body.color, face: d.body.face, leading: d.body.leading, size: d.body.size }, faces, Decode.child(path, "body"))?
			{ color: s.color, face: s.face, leading: s.leading, size: s.size }
		}
		Unset => d.body
	}
	title = match wire.title {
		Set(style) => {
			s = text_style(style, { color: d.title.color, face: d.title.face, leading: d.title.leading, size: d.title.size }, faces, Decode.child(path, "title"))?
			{ color: s.color, face: s.face, leading: s.leading, size: s.size }
		}
		Unset => d.title
	}
	furniture = match wire.furniture {
		Set(BodyStyle) => BodyStyle
		Set(Own(style)) => {
			s = text_style(style, { color: d.body.color, face: d.body.face, leading: d.body.leading, size: d.body.size }, faces, Decode.child(Decode.child(path, "furniture"), "own"))?
			Own({ color: s.color, face: s.face, leading: s.leading, size: s.size })
		}
		Unset => d.furniture
	}
	Ok({
		body,
		bullet_indent: pick_map(wire.bullet_indent, d.bullet_indent, length),
		face: match wire.face {
			Set(name) => face_id(faces, name, Decode.child(path, "face"))?
			Unset => d.face
		},
		family: match wire.family {
			Set(choice) => family_choice(choice, faces, Decode.child(path, "family"))?
			Unset => d.family
		},
		font_selection: selection,
		furniture,
		headings: match wire.headings {
			Set(headings_wire) => headings(headings_wire, faces, Decode.child(path, "headings"))?
			Unset => d.headings
		},
		inline: match wire.inline {
			Set(roles) => inline_roles(roles, faces, Decode.child(path, "inline"))?
			Unset => d.inline
		},
		international_text: pick_map(wire.international_text, d.international_text, international_text),
		latin_shaping: pick_map(wire.latin_shaping, d.latin_shaping, latin_shaping),
		link: pick_map(wire.link, d.link, link_style),
		page_margin: pick_map(wire.page_margin, d.page_margin, page_margin),
		paragraph_spacing: pick_map(wire.paragraph_spacing, d.paragraph_spacing, length),
		source_code: match wire.source_code {
			Set(source) => source_default(source, faces, Decode.child(path, "source_code"))?
			Unset => d.source_code
		},
		table: pick_map(wire.table, d.table, table_style),
		title,
	})
}

## The four fields shared by `Theme.BodyStyle`, `Theme.TitleStyle` and
## `Theme.HeadingStyle`; each caller supplies its own style's defaults.
StyleFields : { color : Color.SourceValue, face : Theme.FaceChoice, leading : Layout.Unit, size : Layout.Unit }

text_style : Wire.TextStyle, StyleFields, List(NamedFace), Str -> Try(StyleFields, Wire.Response)
text_style = |wire, defaults, faces, path| Ok({
	color: pick_map(wire.color, defaults.color, color),
	face: match wire.face {
		Set(choice) => face_choice(choice, faces, Decode.child(path, "face"))?
		Unset => defaults.face
	},
	leading: pick_map(wire.leading, defaults.leading, length),
	size: pick_map(wire.size, defaults.size, length),
})

face_choice : Wire.FaceChoice, List(NamedFace), Str -> Try(Theme.FaceChoice, Wire.Response)
face_choice = |wire, faces, path| match wire {
	Face(name) => face_id(faces, name, Decode.child(path, "face")).map_ok(|found| Face(found))
	ThemeFace => Ok(ThemeFace)
}

family_choice : Wire.FamilyChoice, List(NamedFace), Str -> Try(Theme.FamilyChoice, Wire.Response)
family_choice = |wire, faces, path| match wire {
	BuiltIn(family) => Ok(BuiltIn(font_family(family)))
	FromOptions => Ok(FromOptions)
	Registered(mapping) => family_faces(mapping, faces, Decode.child(path, "registered")).map_ok(|found| Registered(found))
}

headings : Wire.Headings, List(NamedFace), Str -> Try(Theme.Headings, Wire.Response)
headings = |wire, faces, path| {
	d = Theme.default.headings.all
	defaults = { color: d.color, face: d.face, leading: d.leading, size: d.size }
	level = |wire_level, field| match wire_level {
		Set(style) => text_style(style, defaults, faces, Decode.child(path, field)).map_ok(|s| Own({ color: s.color, face: s.face, leading: s.leading, size: s.size }))
		Unset => Ok(SameAsAll)
	}
	all = match wire.all {
		Set(style) => {
			s = text_style(style, defaults, faces, Decode.child(path, "all"))?
			{ color: s.color, face: s.face, leading: s.leading, size: s.size }
		}
		Unset => d
	}
	Ok({
		all,
		h1: level(wire.h1, "h1")?,
		h2: level(wire.h2, "h2")?,
		h3: level(wire.h3, "h3")?,
		h4: level(wire.h4, "h4")?,
		h5: level(wire.h5, "h5")?,
		h6: level(wire.h6, "h6")?,
	})
}

inline_roles : Wire.InlineRoles, List(NamedFace), Str -> Try(Theme.InlineRoles, Wire.Response)
inline_roles = |wire, faces, path| {
	d = Theme.default.inline
	role = |wire_role, default, field| match wire_role {
		Set(style) => inline_style(style, default, faces, Decode.child(path, field))
		Unset => Ok(default)
	}
	Ok({
		code: role(wire.code, d.code, "code")?,
		emphasis: role(wire.emphasis, d.emphasis, "emphasis")?,
		quote: role(wire.quote, d.quote, "quote")?,
		strong: role(wire.strong, d.strong, "strong")?,
		strong_emphasis: match wire.strong_emphasis {
			Set(style) => {
				font = match style.font {
					Set(choice) => inline_font(choice, faces, Decode.child(Decode.child(path, "strong_emphasis"), "font"))?
					Unset => d.strong_emphasis.font
				}
				{ font: font }
			}
			Unset => d.strong_emphasis
		},
	})
}

inline_style : Wire.InlineStyle, Theme.InlineStyle, List(NamedFace), Str -> Try(Theme.InlineStyle, Wire.Response)
inline_style = |wire, defaults, faces, path| Ok({
	color: pick_map(wire.color, defaults.color, inline_color),
	font: match wire.font {
		Set(choice) => inline_font(choice, faces, Decode.child(path, "font"))?
		Unset => defaults.font
	},
	scale: pick_map(wire.scale, defaults.scale, inline_scale),
})

inline_color : Wire.InlineColor -> Theme.InlineColor
inline_color = |wire| match wire {
	Inherited => Inherited
	Themed(value) => Themed(color(value))
}

inline_font : Wire.InlineFont, List(NamedFace), Str -> Try(Theme.InlineFont, Wire.Response)
inline_font = |wire, faces, path| match wire {
	Face(name) => face_id(faces, name, Decode.child(path, "face")).map_ok(|found| Face(found))
	Family(BuiltIn(family)) => Ok(Family(BuiltIn(font_family(family))))
	Family(Registered(mapping)) => family_faces(mapping, faces, Decode.child(Decode.child(path, "family"), "registered")).map_ok(|mapped| Family(Registered(mapped)))
	Inherited => Ok(Inherited)
}

inline_scale : Wire.InlineScale -> Theme.InlineScale
inline_scale = |wire| match wire {
	Inherited => Inherited
	Percent(value) => Percent(value)
}

international_text : Wire.InternationalText -> [ArabicLatin, HebrewLatin, HindiLatin, OrdinaryText, ThaiLatin({ revision : Str, words : List(Str) })]
international_text = |wire| match wire {
	ArabicLatin => ArabicLatin
	HebrewLatin => HebrewLatin
	HindiLatin => HindiLatin
	OrdinaryText => OrdinaryText
	ThaiLatin({ revision, words }) => ThaiLatin({ revision, words })
}

latin_shaping : Wire.LatinShaping -> [InterLatin, NominalGlyphs]
latin_shaping = |wire| match wire {
	InterLatin => InterLatin
	NominalGlyphs => NominalGlyphs
}

link_style : Wire.LinkStyle -> Theme.LinkStyle
link_style = |wire| {
	d = Theme.default.link
	{
		color: pick_map(wire.color, d.color, inline_color),
		underline: pick_map(
			wire.underline,
			d.underline,
			|underline| match underline {
				NoUnderline => NoUnderline
				Underline({ offset, thickness }) => Underline({ offset: length(offset), thickness: length(thickness) })
			},
		),
	}
}

page_margin : Wire.PageMargin -> Theme.PageMargin
page_margin = |wire| {
	d = Theme.default.page_margin
	{
		bottom: pick_map(wire.bottom, d.bottom, length),
		left: pick_map(wire.left, d.left, length),
		right: pick_map(wire.right, d.right, length),
		top: pick_map(wire.top, d.top, length),
	}
}

source_default : Wire.SourceDefault, List(NamedFace), Str -> Try(Font.SourceDefault, Wire.Response)
source_default = |wire, faces, path| match wire {
	BuiltIn({ family, style }) => Ok(BuiltIn({ family: font_family(family), style: font_style(style) }))
	Face(name) => face_id(faces, name, Decode.child(path, "face")).map_ok(|found| Face(found))
}

table_style : Wire.TableStyle -> Theme.TableStyle
table_style = |wire| {
	d = Theme.default.table
	{
		body_fills: pick_map(wire.body_fills, d.body_fills, |fills| { even: pick_map(fills.even, d.body_fills.even, table_fill), odd: pick_map(fills.odd, d.body_fills.odd, table_fill) }),
		body_rule: pick_map(wire.body_rule, d.body_rule, table_rule),
		cell_padding: pick_map(wire.cell_padding, d.cell_padding, length),
		column_rule: pick_map(wire.column_rule, d.column_rule, table_rule),
		footer_fill: pick_map(wire.footer_fill, d.footer_fill, table_fill),
		frame: pick_map(wire.frame, d.frame, table_rule),
		header_color: pick_map(wire.header_color, d.header_color, inline_color),
		header_fill: pick_map(wire.header_fill, d.header_fill, table_fill),
		row_gap: pick_map(wire.row_gap, d.row_gap, length),
		row_header_color: pick_map(wire.row_header_color, d.row_header_color, inline_color),
		rule: pick_map(wire.rule, d.rule, table_rule),
	}
}

table_fill : Wire.Fill -> Theme.TableFill
table_fill = |wire| match wire {
	Fill(value) => Fill(color(value))
	NoFill => NoFill
}

table_rule : Wire.TableRule -> Theme.TableRule
table_rule = |wire| match wire {
	NoRule => NoRule
	Rule(stroke) => Rule({ color: color(stroke.color), width: length(stroke.width) })
}

theme_scope : Wire.ThemeScope -> Theme.Scope
theme_scope = |wire| {
	d : Theme.Scope
	d = {}
	{
		code: pick_map(wire.code, d.code, inline_color),
		emphasis: pick_map(wire.emphasis, d.emphasis, inline_color),
		link: pick_map(wire.link, d.link, inline_color),
		quote: pick_map(wire.quote, d.quote, inline_color),
		strong: pick_map(wire.strong, d.strong, inline_color),
		text: pick_map(wire.text, d.text, inline_color),
	}
}

# ---------------------------------------------------------------------------
# Document
# ---------------------------------------------------------------------------

map_document : Wire.Document, Context, Str -> Try(Document, Wire.Response)
map_document = |wire, context, path| {
	d : Pdf.DocumentProps
	d = { contents: [], language: "", title: "" }
	mapped = Pdf.document({
		contents: blocks(wire.contents, context, Decode.child(path, "contents"))?,
		created: pick_map(wire.created, d.created, |stamp| Explicit(stamp)),
		language: wire.language,
		modified: pick_map(wire.modified, d.modified, |stamp| Explicit(stamp)),
		outline: pick_map(wire.outline, d.outline, |entries| entries.map(outline_entry)),
		page_labels: pick_map(wire.page_labels, d.page_labels, |ranges| ranges.map(page_label_range)),
		page_templates: match wire.page_templates {
			Set(templates) => page_templates(templates, context, Decode.child(path, "page_templates"))?
			Unset => d.page_templates
		},
		title: wire.title,
	})
	match wire.associated_files {
		Set(files) => {
			files_path = Decode.child(path, "associated_files")
			var $files = List.with_capacity(files.len())
			var $position = 0
			for file in files {
				$files = $files.append(associated_file(file, context, Decode.index(files_path, $position))?)
				$position = $position + 1
			}
			Ok(Pdf.with_associated_files(mapped, $files))
		}
		Unset => Ok(mapped)
	}
}

associated_file : Wire.AssociatedFile, Context, Str -> Try(Pdf.AssociatedFile, Wire.Response)
associated_file = |wire, context, path| Ok({
	bytes: resource_bytes(context, wire.bytes, Decode.child(path, "bytes"))?,
	description: wire.description,
	filename: wire.filename,
	media_type: wire.media_type,
	modified: wire.modified,
	necessity: match wire.necessity {
		RequiredToUnderstand => RequiredToUnderstand
		Supplemental => Supplemental
	},
	relationship: match wire.relationship {
		Alternative => Alternative
		Data => Data
		Source => Source
		Supplement => Supplement
	},
})

outline_entry : Wire.OutlineEntry -> Document.OutlineEntry
outline_entry = |wire| { depth: wire.depth, destination: wire.destination, open: wire.open, title: wire.title }

page_label_range : Wire.PageLabelRange -> Document.PageLabelRange
page_label_range = |wire| {
	prefix: wire.prefix,
	start_number: wire.start_number,
	start_page: wire.start_page,
	style: match wire.style {
		DecimalArabic => DecimalArabic
		LettersLower => LettersLower
		LettersUpper => LettersUpper
		NoNumber => NoNumber
		RomanLower => RomanLower
		RomanUpper => RomanUpper
	},
}

page_templates : Wire.PageTemplates, Context, Str -> Try(Pdf.PageTemplates, Wire.Response)
page_templates = |wire, context, path| Ok(
	Templates({
		continuation: page_template(wire.continuation, context, Decode.child(path, "continuation"))?,
		first: first_page_template(wire.first, context, Decode.child(path, "first"))?,
	}),
)

first_page_template : Wire.FirstPageTemplate, Context, Str -> Try(Pdf.FirstPageTemplate, Wire.Response)
first_page_template = |wire, context, path| {
	d : Pdf.FirstPageTemplateProps
	d = {}
	Ok(
		Pdf.first_page_template({
			footer: optional_region(wire.footer, d.footer, context, Decode.child(path, "footer"))?,
			gap: pick_map(wire.gap, d.gap, length),
			header: optional_region(wire.header, d.header, context, Decode.child(path, "header"))?,
			lead: match wire.lead {
				Set(lead) => Pdf.lead_region(length(lead.height), blocks(lead.contents, context, Decode.child(Decode.child(path, "lead"), "contents"))?)
				Unset => d.lead
			},
		}),
	)
}

page_template : Wire.PageTemplate, Context, Str -> Try(Pdf.PageTemplate, Wire.Response)
page_template = |wire, context, path| {
	d : Pdf.PageTemplateProps
	d = {}
	Ok(
		Pdf.page_template({
			footer: optional_region(wire.footer, d.footer, context, Decode.child(path, "footer"))?,
			gap: pick_map(wire.gap, d.gap, length),
			header: optional_region(wire.header, d.header, context, Decode.child(path, "header"))?,
		}),
	)
}

optional_region : [Set(Wire.Region), Unset], Pdf.Region, Context, Str -> Try(Pdf.Region, Wire.Response)
optional_region = |wire, default, context, path| match wire {
	Set(found) => region(found, context, path)
	Unset => Ok(default)
}

region : Wire.Region, Context, Str -> Try(Pdf.Region, Wire.Response)
region = |wire, context, path| {
	d : Pdf.RegionProps
	d = { height: Layout.Unit.points(0) }
	slot = |wire_slot, field| match wire_slot {
		Set(items) => furniture_list(items, context, Decode.child(path, field))
		Unset => Ok([])
	}
	Ok(
		Pdf.region({
			backdrop: match wire.backdrop {
				Set(found) => Backdrop(drawing(found, context, Decode.child(path, "backdrop"))?)
				Unset => d.backdrop
			},
			center: slot(wire.center, "center")?,
			end: slot(wire.end, "end")?,
			height: length(wire.height),
			slot_inset: pick_map(wire.slot_inset, d.slot_inset, length),
			start: slot(wire.start, "start")?,
		}),
	)
}

furniture_list : List(Wire.Furniture), Context, Str -> Try(List(Pdf.Furniture), Wire.Response)
furniture_list = |items, context, path| {
	var $mapped = List.with_capacity(items.len())
	var $position = 0
	for item in items {
		next = match item {
			Drawing(found) => Pdf.furniture_image(drawing(found, context, Decode.child(Decode.index(path, $position), "drawing"))?)
			Text(contents) => Pdf.furniture_text(contents.map(inline))
		}
		$mapped = $mapped.append(next)
		$position = $position + 1
	}
	Ok($mapped)
}

# ---------------------------------------------------------------------------
# Blocks
# ---------------------------------------------------------------------------

blocks : List(Wire.Block), Context, Str -> Try(List(Document.Block), Wire.Response)
blocks = |wires, context, path| {
	var $mapped = List.with_capacity(wires.len())
	var $position = 0
	for wire in wires {
		$mapped = $mapped.append(block(wire, context, Decode.index(path, $position))?)
		$position = $position + 1
	}
	Ok($mapped)
}

block : Wire.Block, Context, Str -> Try(Document.Block, Wire.Response)
block = |wire, context, path| {
	contents_of = |children| blocks(children, context, Decode.child(path, "contents"))
	match wire {
		AnchoredFigure({ alt, anchor, caption: text, drawing: found }) =>
			Ok(Pdf.anchored_figure(anchor.map(inline), { alt, caption: text, drawing: drawing(found, context, Decode.child(path, "drawing"))? }))
		Bibliography({ entries }) => Ok(Pdf.bibliography(entries.map(|entry| { target: entry.target, text: entry.text })))
		BulletList({ items }) => Ok(Pdf.bullet_list(list_items(items, context, Decode.child(path, "items"))?))
		Bullets({ items }) => Ok(Pdf.bullets(items))
		Callout(props) => {
			d : Pdf.Callout
			d = { contents: [], name: "" }
			Ok(
				Pdf.callout({
					contents: contents_of(props.contents)?,
					fragmentation: pick_map(props.fragmentation, d.fragmentation, fragmentation),
					name: props.name,
					padding: pick_map(props.padding, d.padding, length),
					panel: pick_map(props.panel, d.panel, callout_panel),
				}),
			)
		}
		ContentsEntry(props) => {
			reference = page_reference(props.reference)
			d : Pdf.ContentsEntryProps
			d = { reference, title: [] }
			Ok(
				Pdf.contents_entry({
					gap: pick_map(props.gap, d.gap, length),
					indent: pick_map(props.indent, d.indent, length),
					leader: pick_map(props.leader, d.leader, leader),
					reference,
					title: props.title.map(inline),
				}),
			)
		}
		Decoration(props) => {
			d : Pdf.DecorationProps
			d = { drawing: Scene.Drawing.empty }
			Ok(
				Pdf.decoration({
					above: pick_map(props.above, d.above, length),
					below: pick_map(props.below, d.below, length),
					drawing: drawing(props.drawing, context, Decode.child(path, "drawing"))?,
					layer: pick_map(
						props.layer,
						d.layer,
						|layer| match layer {
							Behind => Behind
							Front => Front
						},
					),
				}),
			)
		}
		DestinationHeading({ level, name, text }) => Ok(Pdf.destination_heading({ level, name, text }))
		DestinationParagraph({ name, text }) => Ok(Pdf.destination_paragraph({ name, text }))
		Division({ contents }) => Ok(Pdf.division(contents_of(contents)?))
		Figure(props) => {
			d : Pdf.FigureProps
			d = { alt: "", caption: Pdf.no_caption, drawing: Scene.Drawing.empty }
			Ok(
				Pdf.figure({
					alt: props.alt,
					caption: caption(props.caption),
					drawing: drawing(props.drawing, context, Decode.child(path, "drawing"))?,
					fit: pick_map(props.fit, d.fit, figure_fit),
				}),
			)
		}
		FootnoteDefinition({ body, id, label }) => Ok(Pdf.footnote_definition({ body, id, label }))
		GeneratedContents(props) => Ok(Pdf.generated_contents(generated_contents(props)))
		Heading({ level, text }) => Ok(Pdf.heading(level, text))
		Index(props) => {
			d : Pdf.IndexProps
			d = { entries: [] }
			Ok(
				Pdf.index({
					entries: props.entries.map(|entry| { destinations: entry.destinations, term: entry.term }),
					numbering: pick_map(props.numbering, d.numbering, page_reference_numbering),
					page_width: pick_map(props.page_width, d.page_width, length),
				}),
			)
		}
		InternalLink({ destination, text }) => Ok(Pdf.internal_link({ destination, text }))
		KeepTogether({ contents }) => Ok(Pdf.keep_together(contents_of(contents)?))
		KeepWithNext({ contents, keep: strength }) =>
			match contents {
				[only] => Ok(Pdf.keep_with_next(keep(strength), block(only, context, Decode.index(Decode.child(path, "contents"), 0))?))
				_ => Err(rejection(InvalidRequest, "wire.keep_with_next_contents", Decode.child(path, "contents"), "keep_with_next holds exactly one block, found ${contents.len().to_str()}"))
			}
		Link({ text, uri }) => Ok(Pdf.link({ text, uri }))
		MultiColumn({ contents, first, gutter, second }) =>
			Ok(Pdf.multi_column({ contents: contents_of(contents)?, first: length(first), gutter: length(gutter), second: length(second) }))
		NumberedList({ items, start, style }) => {
			d : Pdf.NumberedList
			d = {}
			Ok(Pdf.numbered_list({ start: pick(start, d.start), style: pick_map(style, d.style, number_style) }, list_items(items, context, Decode.child(path, "items"))?))
		}
		PageBreak({ page_break }) =>
			if page_break {
				Ok(Pdf.page_break)
			} else {
				Err(rejection(InvalidRequest, "wire.page_break_placeholder", Decode.child(path, "page_break"), "page_break must be true"))
			}
		PageScope(props) => {
			d : Pdf.PageScopeProps
			d = {}
			Ok(
				Pdf.page_scope(
					{
						page_templates: match props.page_templates {
							Set(templates) => {
								templates_path = Decode.child(path, "page_templates")
								Templates({
									continuation: page_template(templates.continuation, context, Decode.child(templates_path, "continuation"))?,
									opening: page_template(templates.opening, context, Decode.child(templates_path, "opening"))?,
								})
							}
							Unset => d.page_templates
						},
						running_label: pick_map(props.running_label, d.running_label, |text| Label(text)),
					},
					contents_of(props.contents)?,
				),
			)
		}
		Paragraph({ text }) => Ok(Pdf.paragraph(text))
		Part({ contents }) => Ok(Pdf.part(contents_of(contents)?))
		RichParagraph({ inlines }) => Ok(Pdf.rich_paragraph(inlines.map(inline)))
		Scoped({ contents, scope }) => Ok(Pdf.scoped(theme_scope(scope), contents_of(contents)?))
		Section({ contents }) => Ok(Pdf.section(contents_of(contents)?))
		SourceBlock(props) => Ok(Pdf.source_block(source_block(props, context.faces, path)?))
		Spacer({ amount }) => Ok(Pdf.spacer(length(amount)))
		Table(props) => Ok(Pdf.table(table(props)))
		Title({ text }) => Ok(Pdf.title(text))
	}
}

list_items : List(Wire.ListItem), Context, Str -> Try(List(Pdf.ListItem), Wire.Response)
list_items = |items, context, path| {
	var $mapped = List.with_capacity(items.len())
	var $position = 0
	for item in items {
		$mapped = $mapped.append(Pdf.list_item(blocks(item.contents, context, Decode.child(Decode.index(path, $position), "contents"))?))
		$position = $position + 1
	}
	Ok($mapped)
}

number_style : Wire.NumberStyle -> Pdf.NumberStyle
number_style = |wire| match wire {
	Decimal => Decimal
	LowerAlpha => LowerAlpha
	LowerRoman => LowerRoman
	UpperAlpha => UpperAlpha
	UpperRoman => UpperRoman
}

keep : Wire.Keep -> Pdf.Keep
keep = |wire| match wire {
	Preferred => Preferred
	Required => Required
}

fragmentation : Wire.Fragmentation -> [Lines, Unsplittable]
fragmentation = |wire| match wire {
	Lines => Lines
	Unsplittable => Unsplittable
}

callout_panel : Wire.CalloutPanel -> Pdf.CalloutPanel
callout_panel = |wire| {
	border: match wire.border {
		Border(stroke) => Border({ color: color(stroke.color), width: length(stroke.width) })
		NoBorder => NoBorder
	},
	fill: match wire.fill {
		Fill(value) => Fill(color(value))
		NoFill => NoFill
	},
}

leader : Wire.Leader -> [Dots, NoLeader]
leader = |wire| match wire {
	Dots => Dots
	NoLeader => NoLeader
}

caption : Wire.Caption -> Document.Caption
caption = |wire| match wire {
	Caption(text) => Pdf.caption(text)
	NoCaption => Pdf.no_caption
}

figure_fit : Wire.FigureFit -> Pdf.FigureFit
figure_fit = |wire| match wire {
	Exact => Exact
	ScaleToFit(fit) => ScaleToFit({ minimum_percent: fit.minimum_percent })
}

generated_contents : { depth : [Set(U8), Unset], gap : [Set(Wire.Length), Unset], indent_step : [Set(Wire.Length), Unset], leader : [Set(Wire.Leader), Unset], numbering : [Set(Wire.PageReferenceNumbering), Unset], overrides : [Set(List(Wire.ContentsTitle)), Unset], page_width : [Set(Wire.Length), Unset], scope : [Set(Wire.ContentsScope), Unset] } -> Pdf.GeneratedContentsProps
generated_contents = |wire| {
	d : Pdf.GeneratedContentsProps
	d = {}
	{
		depth: pick(wire.depth, d.depth),
		gap: pick_map(wire.gap, d.gap, length),
		indent_step: pick_map(wire.indent_step, d.indent_step, length),
		leader: pick_map(wire.leader, d.leader, leader),
		numbering: pick_map(wire.numbering, d.numbering, page_reference_numbering),
		overrides: pick_map(wire.overrides, d.overrides, |overrides| overrides.map(|entry| { target: entry.target, title: entry.title })),
		page_width: pick_map(wire.page_width, d.page_width, length),
		scope: pick_map(
			wire.scope,
			d.scope,
			|scope| match scope {
				Under(name) => Under(name)
				WholeDocument => WholeDocument
			},
		),
	}
}

source_block : { background : [Set(Wire.Color), Unset], color : [Set(Wire.Color), Unset], face : [Set(Wire.SourceFace), Unset], foregrounds : [Set(List(Wire.SourceForeground)), Unset], fragmentation : [Set(Wire.Fragmentation), Unset], leading : [Set(Wire.Length), Unset], padding : [Set(Wire.Length), Unset], size : [Set(Wire.Length), Unset], tabs : [Set(Wire.SourceTabs), Unset], text : Str, wrap : [Set(Wire.SourceWrap), Unset] }, List(NamedFace), Str -> Try(Pdf.SourceBlockProps, Wire.Response)
source_block = |wire, faces, path| {
	d : Pdf.SourceBlockProps
	d = { text: "" }
	Ok({
		background: pick_map(wire.background, d.background, |value| Background(color(value))),
		color: pick_map(wire.color, d.color, color),
		face: match wire.face {
			Set(BuiltIn({ family, style })) => BuiltIn({ family: font_family(family), style: font_style(style) })
			Set(Face(name)) => Face(face_id(faces, name, Decode.child(Decode.child(path, "face"), "face"))?)
			Set(ThemeCode) => ThemeCode
			Unset => d.face
		},
		foregrounds: pick_map(wire.foregrounds, d.foregrounds, |ranges| ranges.map(|range| { color: color(range.color), end: range.end, start: range.start })),
		fragmentation: pick_map(wire.fragmentation, d.fragmentation, fragmentation),
		leading: pick_map(wire.leading, d.leading, length),
		padding: pick_map(wire.padding, d.padding, length),
		size: pick_map(wire.size, d.size, length),
		tabs: pick_map(
			wire.tabs,
			d.tabs,
			|tabs| match tabs {
				ExpandTo(stop) => ExpandTo(stop)
				RejectTabs => RejectTabs
			},
		),
		text: wire.text,
		wrap: pick_map(
			wire.wrap,
			d.wrap,
			|wrap| match wrap {
				RejectLongToken => RejectLongToken
				Wrap => Wrap
			},
		),
	})
}

# ---------------------------------------------------------------------------
# Inline content
# ---------------------------------------------------------------------------

inline : Wire.Inline -> Pdf.Inline
inline = |wire| match wire {
	Citation({ target, text }) => Pdf.citation({ target, text })
	Code(text) => Pdf.code(text)
	Emphasis(contents) => Pdf.emphasis(contents.map(inline))
	Expansion({ expanded, text }) => Pdf.expansion({ expanded, text })
	FlowPageReference({ destination, numbering }) => {
		d : Pdf.FlowPageReferenceProps
		d = { destination: destination }
		Pdf.flow_page_reference({ destination, numbering: pick_map(numbering, d.numbering, page_reference_numbering) })
	}
	FootnoteMarker({ id, text }) => Pdf.footnote_marker({ id, text })
	InLanguage({ contents, tag }) => Pdf.in_language(tag, contents.map(inline))
	InlineInternalLink({ contents, destination }) => Pdf.inline_internal_link(contents.map(inline), destination)
	InlineLink({ contents, uri }) => Pdf.inline_link(contents.map(inline), uri)
	LineBreak => Pdf.line_break
	PageLabel => Pdf.page_label
	PageNumber(style) => Pdf.page_number(number_style(style))
	PageReference(props) => Pdf.page_reference(page_reference(props))
	Quote(contents) => Pdf.quote(contents.map(inline))
	ReservedWidth({ align: alignment, contents, width }) => Pdf.reserved_width({ align: align(alignment), contents: contents.map(inline), width: length(width) })
	RunningLabel => Pdf.running_label
	Strong(contents) => Pdf.strong(contents.map(inline))
	Text(text) => Pdf.text(text)
	TotalPages(style) => Pdf.total_pages(number_style(style))
}

page_reference_numbering : Wire.PageReferenceNumbering -> Pdf.PageReferenceNumbering
page_reference_numbering = |wire| match wire {
	PageLabel => PageLabel
	Physical => Physical
}

page_reference : Wire.PageReference -> Pdf.PageReferenceProps
page_reference = |wire| {
	width = length(wire.width)
	d : Pdf.PageReferenceProps
	d = { destination: wire.destination, width }
	{
		align: pick_map(wire.align, d.align, align),
		destination: wire.destination,
		numbering: pick_map(wire.numbering, d.numbering, page_reference_numbering),
		width,
	}
}

# ---------------------------------------------------------------------------
# Tables
# ---------------------------------------------------------------------------

table : Wire.Table -> Pdf.TableProps
table = |wire| {
	d : Pdf.TableProps
	d = { body_rows: [], caption: Pdf.no_caption, columns: [] }
	{
		body_rows: wire.body_rows.map(row),
		caption: caption(wire.caption),
		columns: wire.columns.map(column),
		footer_rows: pick_map(wire.footer_rows, d.footer_rows, |rows| rows.map(row)),
		header_rows: pick_map(wire.header_rows, d.header_rows, |rows| rows.map(row)),
		row_split: pick_map(
			wire.row_split,
			d.row_split,
			|split| match split {
				KeepRows => KeepRows
				SplitRows => SplitRows
				SplitSpans => SplitSpans
			},
		),
	}
}

column : Wire.Column -> Pdf.Column
column = |wire| {
	align: align(wire.align),
	width: match wire.width {
		Content => Content
		Fixed(width) => Fixed(length(width))
		Share(shares) => Share(shares)
	},
}

row : Wire.Row -> Pdf.Row
row = |wire| Pdf.row(wire.cells.map(cell))

cell : Wire.Cell -> Pdf.Cell
cell = |wire| match wire {
	Data({ inlines, layout }) => match layout {
		Set(props) => Pdf.cell_with(inlines.map(inline), cell_props(props))
		Unset => Pdf.cell(inlines.map(inline))
	}
	Header({ inlines, layout, scope: header_scope }) => match layout {
		Set(props) => Pdf.header_cell_with(inlines.map(inline), { layout: cell_props(props), scope: scope(header_scope) })
		Unset => Pdf.header_cell(scope(header_scope), inlines.map(inline))
	}
}

scope : Wire.Scope -> Pdf.Scope
scope = |wire| match wire {
	Both => Both
	Column => Column
	Row => Row
}

cell_props : Wire.CellProps -> Pdf.CellProps
cell_props = |wire| {
	d : Pdf.CellProps
	d = {}
	{
		align: pick_map(
			wire.align,
			d.align,
			|choice| match choice {
				Aligned(alignment) => Aligned(align(alignment))
				FirstColumn => FirstColumn
			},
		),
		column_span: pick(wire.column_span, d.column_span),
		fill: pick_map(wire.fill, d.fill, |value| CellFill(color(value))),
		headers: pick_map(wire.headers, d.headers, |keys| Explicit(keys)),
		key: pick_map(wire.key, d.key, |name| Named(name)),
		row_span: pick(wire.row_span, d.row_span),
	}
}

# ---------------------------------------------------------------------------
# Drawings and images
# ---------------------------------------------------------------------------

drawing : Wire.Drawing, Context, Str -> Try(Scene.Drawing, Wire.Response)
drawing = |wire, context, path| {
	commands_path = Decode.child(path, "commands")
	var $drawing = Scene.Drawing.empty
	var $position = 0
	for command in wire.commands {
		command_path = Decode.index(commands_path, $position)
		$drawing = match command {
			Group({ drawing: child, offset }) => $drawing.group({ drawing: drawing(child, context, Decode.child(command_path, "drawing"))?, offset: point(offset) })
			Image({ image, placement }) => $drawing.image({ image: image_source(image, context, Decode.child(command_path, "image"))?, placement: rect(placement) })
			Path({ path: segments, style }) => $drawing.path({ path: segments.map(path_segment), style: path_style(style) })
			Rectangle({ bounds, color: fill }) => $drawing.rectangle({ bounds: rect(bounds), color: color(fill) })
			Text({ label: wire_label, role }) => match role {
				Set(chosen) => $drawing.text_in({ label: label(wire_label), role: inline_role(chosen) })
				Unset => $drawing.text(label(wire_label))
			}
		}
		$position = $position + 1
	}
	Ok($drawing)
}

path_style : Wire.PathStyle -> Scene.AuthorPathStyle
path_style = |wire| {
	fill: match wire.fill {
		Set(value) => AuthorSolidFill(color(value))
		Unset => AuthorNoFill
	},
	stroke: match wire.stroke {
		Set(stroke) => AuthorSolidStroke({ color: color(stroke.color), width: length(stroke.width) })
		Unset => AuthorNoStroke
	},
}

path_segment : Wire.PathSegment -> Scene.PathSegment
path_segment = |wire| match wire {
	Close => Close
	CubicTo({ control_1, control_2, end }) => CubicTo({ control_1: point(control_1), control_2: point(control_2), end: point(end) })
	LineTo(to) => LineTo(point(to))
	MoveTo(to) => MoveTo(point(to))
	Rectangle(bounds) => Rectangle(rect(bounds))
}

label : Wire.Label -> Scene.Label
label = |wire| {
	d : Scene.Label
	d = { origin: point(wire.origin), size: length(wire.size), text: wire.text }
	{
		align: pick_map(
			wire.align,
			d.align,
			|alignment| match alignment {
				Center => Center
				End => End
				Start => Start
			},
		),
		color: pick_map(wire.color, d.color, color),
		origin: d.origin,
		size: d.size,
		text: wire.text,
	}
}

inline_role : Wire.InlineRole -> [Code, Emphasis, Quote, Strong]
inline_role = |wire| match wire {
	Code => Code
	Emphasis => Emphasis
	Quote => Quote
	Strong => Strong
}

image_source : Wire.ImageSource, Context, Str -> Try(Image.Source, Wire.Response)
image_source = |wire, context, path| {
	alpha_plane = |wire_alpha| match wire_alpha {
		Set(plane) => resource_bytes(context, plane.bytes, Decode.child(Decode.child(path, "alpha"), "bytes")).map_ok(|bytes| PackedAlpha({ bytes, row_stride: plane.row_stride }))
		Unset => Ok(NoAlpha)
	}
	match wire {
		Gray8({ alpha, dimensions, pixels, row_stride }) =>
			Ok(Image.Source.gray8({ alpha: alpha_plane(alpha)?, dimensions: { height: dimensions.height, width: dimensions.width }, pixels: resource_bytes(context, pixels, Decode.child(path, "pixels"))?, row_stride }))
		JpegSrgb({ bytes, orientation }) =>
			Ok(
				Image.Source.jpeg_srgb(
					resource_bytes(context, bytes, Decode.child(path, "bytes"))?,
					match orientation {
						ApplyBeforePlacement => ApplyBeforePlacement
						RequireDisplayReady => RequireDisplayReady
					},
				),
			)
		Rgb8({ alpha, dimensions, pixels, row_stride }) =>
			Ok(Image.Source.rgb8({ alpha: alpha_plane(alpha)?, dimensions: { height: dimensions.height, width: dimensions.width }, pixels: resource_bytes(context, pixels, Decode.child(path, "pixels"))?, row_stride }))
	}
}

# ---------------------------------------------------------------------------
# Resource keys
# ---------------------------------------------------------------------------

keys_blocks : List(Str), List(Wire.Block) -> List(Str)
keys_blocks = |keys, wires| {
	var $keys = keys
	for wire in wires {
		$keys = keys_block($keys, wire)
	}
	$keys
}

keys_block : List(Str), Wire.Block -> List(Str)
keys_block = |keys, wire| match wire {
	AnchoredFigure({ drawing: found, .. }) => keys_drawing(keys, found)
	Callout({ contents, .. }) | Division({ contents }) | KeepTogether({ contents }) | KeepWithNext({ contents, .. }) | MultiColumn({ contents, .. }) | Part({ contents }) | Scoped({ contents, .. }) | Section({ contents }) => keys_blocks(keys, contents)
	BulletList({ items }) | NumberedList({ items, .. }) => keys_items(keys, items)
	Decoration({ drawing: found, .. }) | Figure({ drawing: found, .. }) => keys_drawing(keys, found)
	PageScope({ contents, page_templates: scope_templates, .. }) => {
		with_templates = match scope_templates {
			Set(templates) => keys_page_template(keys_page_template(keys, templates.opening), templates.continuation)
			Unset => keys
		}
		keys_blocks(with_templates, contents)
	}
	Bibliography(_) | Bullets(_) | ContentsEntry(_) | DestinationHeading(_) | DestinationParagraph(_) | FootnoteDefinition(_) | GeneratedContents(_) | Heading(_) | Index(_) | InternalLink(_) | Link(_) | PageBreak(_) | Paragraph(_) | RichParagraph(_) | SourceBlock(_) | Spacer(_) | Table(_) | Title(_) => keys
}

keys_items : List(Str), List(Wire.ListItem) -> List(Str)
keys_items = |keys, items| {
	var $keys = keys
	for item in items {
		$keys = keys_blocks($keys, item.contents)
	}
	$keys
}

keys_page_templates : List(Str), Wire.PageTemplates -> List(Str)
keys_page_templates = |keys, templates| {
	first = templates.first
	var $keys = keys_optional_region(keys, first.header)
	$keys = keys_optional_region($keys, first.footer)
	$keys = match first.lead {
		Set(lead) => keys_blocks($keys, lead.contents)
		Unset => $keys
	}
	keys_page_template($keys, templates.continuation)
}

keys_page_template : List(Str), Wire.PageTemplate -> List(Str)
keys_page_template = |keys, template| keys_optional_region(keys_optional_region(keys, template.header), template.footer)

keys_optional_region : List(Str), [Set(Wire.Region), Unset] -> List(Str)
keys_optional_region = |keys, wire| match wire {
	Set(found) => {
		var $keys = match found.backdrop {
			Set(backdrop) => keys_drawing(keys, backdrop)
			Unset => keys
		}
		for slot in [found.start, found.center, found.end] {
			match slot {
				Set(items) =>
					for item in items {
						$keys = match item {
							Drawing(found_drawing) => keys_drawing($keys, found_drawing)
							Text(_) => $keys
						}
					}
				Unset => {}
			}
		}
		$keys
	}
	Unset => keys
}

keys_drawing : List(Str), Wire.Drawing -> List(Str)
keys_drawing = |keys, wire| {
	var $keys = keys
	for command in wire.commands {
		$keys = match command {
			Group({ drawing: child, .. }) => keys_drawing($keys, child)
			Image({ image, .. }) => match image {
				Gray8({ alpha, pixels, .. }) | Rgb8({ alpha, pixels, .. }) => {
					with_pixels = $keys.append(pixels)
					match alpha {
						Set(plane) => with_pixels.append(plane.bytes)
						Unset => with_pixels
					}
				}
				JpegSrgb({ bytes, .. }) => $keys.append(bytes)
			}
			Path(_) | Rectangle(_) | Text(_) => $keys
		}
	}
	$keys
}
