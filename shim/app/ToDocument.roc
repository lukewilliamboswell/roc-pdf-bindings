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
## or the one block `keep_with_next.contents` must hold. Font registration
## and policy errors from the package are reported at the font they concern.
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
		$keys = match wire.document.templates {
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
		Internal => "internal_invariant"
		InvalidResource => "invalid_resource"
		InvalidDocument => "invalid_document"
		InvalidRequest => "invalid_request"
		LimitExceeded => "limit_exceeded"
		UnsupportedFeature => "unsupported_feature"
	}
	{ diagnostics: [{ clause_references: [], code, details: [], feature: Set(feature), message, offset: Unset, path: Set(path), requirement_ids: [], stage: Unset }], error: kind, truncated: False }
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
			return Err({ diagnostics: [{ clause_references: [], code: "invalid_resource", details: [], feature: Set("wire.unreferenced_resource"), message: "resource \"${resource.name}\" is not referenced by the request", offset: Unset, path: Unset, requirement_ids: [], stage: Unset }], error: InvalidResource, truncated: False })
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
		page_templates: match wire.templates {
			Set(templates) => page_templates(templates, context, Decode.child(path, "templates"))?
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
			FurnitureImage({ drawing: found }) => Pdf.furniture_image(drawing(found, context, Decode.child(Decode.index(path, $position), "drawing"))?)
			FurnitureText({ inlines }) => Pdf.furniture_text(inlines.map(inline))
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
		PageBreak => Ok(Pdf.page_break)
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
	Code({ text }) => Pdf.code(text)
	Emphasis({ inlines }) => Pdf.emphasis(inlines.map(inline))
	Expansion({ expanded, text }) => Pdf.expansion({ expanded, text })
	FlowPageReference({ destination, numbering }) => {
		d : Pdf.FlowPageReferenceProps
		d = { destination: destination }
		Pdf.flow_page_reference({ destination, numbering: pick_map(numbering, d.numbering, page_reference_numbering) })
	}
	FootnoteMarker({ id, text }) => Pdf.footnote_marker({ id, text })
	InLanguage({ inlines, tag }) => Pdf.in_language(tag, inlines.map(inline))
	InlineInternalLink({ destination, inlines }) => Pdf.inline_internal_link(inlines.map(inline), destination)
	InlineLink({ inlines, uri }) => Pdf.inline_link(inlines.map(inline), uri)
	LineBreak => Pdf.line_break
	PageLabel => Pdf.page_label
	PageNumber({ style }) => Pdf.page_number(number_style(style))
	PageReference(props) => Pdf.page_reference(page_reference(props))
	Quote({ inlines }) => Pdf.quote(inlines.map(inline))
	ReservedWidth({ align: alignment, inlines, width }) => Pdf.reserved_width({ align: align(alignment), contents: inlines.map(inline), width: length(width) })
	RunningLabel => Pdf.running_label
	Strong({ inlines }) => Pdf.strong(inlines.map(inline))
	Text({ text }) => Pdf.text(text)
	TotalPages({ style }) => Pdf.total_pages(number_style(style))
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
	Bibliography(_) | Bullets(_) | ContentsEntry(_) | DestinationHeading(_) | DestinationParagraph(_) | FootnoteDefinition(_) | GeneratedContents(_) | Heading(_) | Index(_) | InternalLink(_) | Link(_) | PageBreak | Paragraph(_) | RichParagraph(_) | SourceBlock(_) | Spacer(_) | Table(_) | Title(_) => keys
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
							FurnitureImage({ drawing: found_drawing }) => keys_drawing($keys, found_drawing)
							FurnitureText(_) => $keys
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

# ---------------------------------------------------------------------------
# Tests
#
# A mapping to an opaque facade value (a block, cell, drawing or template)
# is tested by rendering the mapped document and the same document built
# directly through the facade, and comparing the PDF bytes.
# ---------------------------------------------------------------------------

## The value of a successful mapping, comparable without the response.
value : Try(a, Wire.Response) -> [Failed, Value(a)]
value = |result| match result {
	Ok(found) => Value(found)
	Err(_) => Failed
}

## A 1×1 sRGB pixel and an 8-bit alpha plane for it.
test_resources : List(Abi.Resource)
test_resources = [{ bytes: [200, 30, 40], name: "pixel" }, { bytes: [128], name: "alpha" }]

test_context : Context
test_context = { faces: [], resources: test_resources }

test_options : Pdf.Options
test_options = { profile: Standard }

flow : List(Document.Block) -> Document
flow = |contents| Pdf.document({ contents, language: "en", title: "t" })

## Both documents render, to the same bytes. (To see why a test fails, `dbg`
## the rejection here locally; an optimized build warns on `dbg`.)
same_pdf : Document, Document, Pdf.Options -> Bool
same_pdf = |mapped, expected, chosen| match (Pdf.to_bytes_with(mapped, chosen), Pdf.to_bytes_with(expected, chosen)) {
	(Ok(a), Ok(b)) => a == b
	_ => False
}

## The mapped blocks render exactly as the expected ones.
renders_as : Try(List(Document.Block), Wire.Response), List(Document.Block) -> Bool
renders_as = |mapped, expected| match mapped {
	Ok(found) => same_pdf(flow(found), flow(expected), test_options)
	Err(_) => False
}

one : Wire.Block -> Try(List(Document.Block), Wire.Response)
one = |wire| block(wire, test_context, "/b").map_ok(|found| [found])

## The first diagnostic's feature and path.
failure : Try(a, Wire.Response) -> [Failure(Str, Str), Succeeded]
failure = |result| match result {
	Ok(_) => Succeeded
	Err(response) => match response.diagnostics {
		[first, ..] => Failure(pick(first.feature, ""), pick(first.path, ""))
		[] => Failure("", "")
	}
}

pt : I32 -> Wire.Length
pt = |points| Points(points)

black : Wire.Color
black = Srgb8({ blue: 0, green: 0, red: 0 })

wire_rect : I32, I32, I32, I32 -> Wire.Rect
wire_rect = |x, y, width, height| { height: pt(height), width: pt(width), x: pt(x), y: pt(y) }

box_drawing : Wire.Drawing
box_drawing = { commands: [Rectangle({ bounds: wire_rect(0, 0, 40, 20), color: black })] }

box : Scene.Drawing
box = Scene.Drawing.empty.rectangle({ bounds: Layout.rect({ x: 0, y: 0, width: 40, height: 20 }), color: Color.srgb8({ blue: 0, green: 0, red: 0 }) })

text_cell : Str -> Wire.Cell
text_cell = |text| Data({ inlines: [Text({ text: text })], layout: Unset })

column_header : Str -> Wire.Cell
column_header = |text| Header({ inlines: [Text({ text: text })], layout: Unset, scope: Column })

small_table : List(Wire.Cell) -> Wire.Table
small_table = |cells| {
	body_rows: [{ cells: cells }],
	caption: NoCaption,
	columns: cells.map(|_| { align: Start, width: Share(1) }),
	footer_rows: Unset,
	header_rows: Set([{ cells: cells.map(|_| column_header("H")) }]),
	row_split: Unset,
}

direct_table : List(Pdf.Cell) -> Document.Block
direct_table = |cells| Pdf.table({
	body_rows: [Pdf.row(cells)],
	caption: Pdf.no_caption,
	columns: cells.map(|_| { align: Start, width: Share(1) }),
	header_rows: [Pdf.row(cells.map(|_| Pdf.header_cell(Column, [Pdf.text("H")])))],
})

no_options : Wire.Options
no_options = {
	artifact_text_budgets: Unset,
	attachment_budgets: Unset,
	budgets: Unset,
	compression: Unset,
	fonts: Unset,
	form_budgets: Unset,
	image_budgets: Unset,
	max_pages: Unset,
	metadata_budgets: Unset,
	page_size: Unset,
	profile: Unset,
	source_budgets: Unset,
	theme: Unset,
	wtpdf: Unset,
}

no_theme : Wire.Theme
no_theme = {
	body: Unset,
	bullet_indent: Unset,
	face: Unset,
	family: Unset,
	font_selection: Unset,
	furniture: Unset,
	headings: Unset,
	inline: Unset,
	international_text: Unset,
	latin_shaping: Unset,
	link: Unset,
	page_margin: Unset,
	paragraph_spacing: Unset,
	source_code: Unset,
	table: Unset,
	title: Unset,
}

no_style : Wire.TextStyle
no_style = { color: Unset, face: Unset, leading: Unset, size: Unset }

no_document : Wire.Document
no_document = {
	associated_files: Unset,
	contents: [Title({ text: "t" })],
	created: Unset,
	language: "en",
	modified: Unset,
	outline: Unset,
	page_labels: Unset,
	templates: Unset,
	title: "t",
}

built_in_face : List(Wire.Font)
built_in_face = [BuiltIn({ limits: Unset, name: "body" })]

registered_faces : List(NamedFace)
registered_faces = match font_registry(built_in_face, [], "/f") {
	Ok(Registry(state)) => state.faces
	_ => []
}

no_region : Wire.Region
no_region = { backdrop: Unset, center: Unset, end: Unset, height: pt(24), slot_inset: Unset, start: Unset }

# Request, resources and lookups

expect {
	wire = { document: { ..no_document, contents: [RichParagraph({ inlines: [Strong({ inlines: [Text({ text: "a" })] }), Text({ text: " b" })] })] }, options: { ..no_options, profile: Set(Standard) }, schema: 1 }
	match ToDocument.request(wire, []) {
		Ok(mapped) => same_pdf(mapped.document, flow([Pdf.rich_paragraph([Pdf.strong([Pdf.text("a")]), Pdf.text(" b")])]), mapped.options)
		Err(_) => False
	}
}
expect failure(ToDocument.request({ document: no_document, options: no_options, schema: 1 }, [{ bytes: [], name: "spare" }])) == Failure("wire.unreferenced_resource", "")
expect {
	wire = { document: { ..no_document, associated_files: Set([{ bytes: "data.xml", description: "d", filename: "data.xml", media_type: "application/xml", modified: "2026-01-01T00:00:00Z", necessity: Supplemental, relationship: Data }]) }, options: no_options, schema: 1 }
	ToDocument.resource_keys(wire) == ["data.xml"]
}
expect {
	figure = Figure({ alt: "a", caption: NoCaption, drawing: { commands: [Image({ image: Rgb8({ alpha: Set({ bytes: "alpha", row_stride: 1 }), dimensions: { height: 1, width: 1 }, pixels: "pixel", row_stride: 3 }), placement: wire_rect(0, 0, 10, 10) })] }, fit: Unset })
	wire = { document: { ..no_document, contents: [Section({ contents: [figure] })] }, options: { ..no_options, fonts: Set([File({ bytes: "font", limits: Unset, name: "f", provision: BuiltIn, scripts: ["Latn"] })]) }, schema: 1 }
	ToDocument.resource_keys(wire) == ["font", "pixel", "alpha"]
}
expect check_resources([{ bytes: [], name: "a" }, { bytes: [], name: "a" }], ["a"]).is_err()
expect value(check_resources([{ bytes: [], name: "a" }], ["a", "a"])) == Value({})
expect value(resource_bytes(test_context, "pixel", "/p")) == Value([200, 30, 40])
expect failure(resource_bytes(test_context, "nope", "/p")) == Failure("wire.missing_resource", "/p")
expect value(face_id(registered_faces, "body", "/x")) == Value(Font.FaceId.from_index(0))
expect failure(face_id(registered_faces, "other", "/x")) == Failure("wire.unknown_face", "/x")

# Geometry and color

expect length(Points(12)) == Layout.Unit.millipoints(12000)
expect length(Millipoints(-500)) == Layout.Unit.millipoints(-500)
expect point({ x: pt(1), y: Millipoints(2) }) == { x: Layout.Unit.points(1), y: Layout.Unit.millipoints(2) }
expect size({ height: pt(3), width: pt(4) }) == { height: Layout.Unit.points(3), width: Layout.Unit.points(4) }
expect rect(wire_rect(1, 2, 3, 4)) == Layout.rect({ x: 1, y: 2, width: 3, height: 4 })
expect color(Srgb8({ blue: 3, green: 2, red: 1 })) == Color.srgb8({ blue: 3, green: 2, red: 1 })
expect color(Srgb16({ blue: 3, green: 2, red: 1 })) == Color.srgb16({ blue: 3, green: 2, red: 1 })
expect color(Gray8({ level: 7 })) == Color.gray8(7)
expect color(Gray16({ level: 7 })) == Color.gray16(7)
expect align(End) == End

# Options

expect {
	mapped = ToDocument.options(no_options, [])
	match mapped {
		Ok(found) => found.profile == AccessibleArchive and found.max_pages == 1024 and found.page_size == A4 and found.compression == Balanced
		Err(_) => False
	}
}
expect {
	wire = { ..no_options, compression: Set(Smallest), max_pages: Set(7), page_size: Set(Custom({ height: pt(300), width: pt(200) })), profile: Set(Archive), wtpdf: Set(DeclareAccessibility) }
	match options_with_faces(wire, []) {
		Ok({ options: found, .. }) => found.compression == Smallest and found.max_pages == 7 and found.page_size == Custom({ height: Layout.Unit.points(300), width: Layout.Unit.points(200) }) and found.profile == Archive and found.wtpdf == DeclareAccessibility
		Err(_) => False
	}
}
expect {
	wire = { ..no_options, fonts: Set(built_in_face), theme: Set({ ..no_theme, face: Set("body") }) }
	match options_with_faces(wire, []) {
		Ok(found) => found.faces.len() == 1
		Err(_) => False
	}
}
expect profile(AccessibleArchiveWithFiles) == AccessibleArchiveWithFiles
expect wtpdf(NoWtpdfDeclaration) == NoWtpdfDeclaration
expect compression(Fastest) == Fastest
expect page_size(LetterLandscape) == LetterLandscape
expect {
	none = { max_annotations: Unset, max_bibliography_target_bytes: Unset, max_container_depth: Unset, max_content_bytes: Unset, max_content_items: Unset, max_contents_entries: Unset, max_contents_requests: Unset, max_contents_scan_blocks: Unset, max_contents_title_overrides: Unset, max_destination_name_bytes: Unset, max_destinations: Unset, max_drawing_group_depth: Unset, max_flow_reference_layout_work: Unset, max_flow_reference_passes: Unset, max_flow_reference_state_units: Unset, max_font_glyphs: Unset, max_font_mapping_scalars: Unset, max_font_mappings: Unset, max_font_to_unicode_bytes: Unset, max_index_entries: Unset, max_index_locations: Unset, max_index_targets_per_term: Unset, max_index_term_bytes: Unset, max_inline_depth: Unset, max_link_quads: Unset, max_list_depth: Unset, max_objects: Unset, max_outline_depth: Unset, max_outline_entries: Unset, max_outline_title_bytes: Unset, max_page_label_prefix_bytes: Unset, max_page_label_ranges: Unset, max_paint_items: Unset, max_payload_bytes: Unset, max_reference_page_label_bytes: Unset, max_semantic_depth: Unset, max_source_script_runs: Unset, max_table_grid_work: Unset, max_table_key_bytes: Unset, max_text_units: Unset, max_uri_bytes: Unset }
	mapped = budgets({ ..none, max_objects: Set(9), max_uri_bytes: Set(10) })
	mapped.max_objects == 9 and mapped.max_uri_bytes == 10 and mapped.max_content_items == Pdf.Budgets.default.max_content_items and mapped.max_index_term_bytes == 256
}
expect {
	mapped = metadata_budgets({ max_language_bytes: Set(5), max_title_bytes: Unset, max_xmp_bytes: Unset })
	mapped.max_language_bytes == 5 and mapped.max_title_bytes == 2048 and mapped.max_xmp_bytes == 16384
}
expect {
	mapped = attachment_budgets({ max_description_bytes: Unset, max_file_bytes: Set(1), max_files: Unset, max_media_type_bytes: Unset, max_total_bytes: Unset })
	mapped.max_file_bytes == 1 and mapped.max_files == 128 and mapped.max_total_bytes == 8388608
}
expect {
	mapped = form_budgets({ max_field_id_bytes: Unset, max_field_label_bytes: Unset, max_fields: Set(2) })
	mapped.max_fields == 2 and mapped.max_field_id_bytes == 64
}
expect {
	mapped = image_budgets({ max_decoded_bytes: Unset, max_encoded_bytes: Unset, max_height: Set(10), max_identity_comparison_bytes: Unset, max_identity_hash_bytes: Unset, max_markers: Unset, max_resources: Unset, max_width: Unset })
	mapped.max_height == 10 and mapped.max_width == 16384 and mapped.max_resources == 2048
}
expect {
	mapped = source_budgets({ max_foregrounds: Unset, max_input_bytes: Set(3), max_lines: Unset, max_output_bytes: Unset })
	mapped.max_input_bytes == 3 and mapped.max_lines == 1000000
}
expect {
	mapped = artifact_text_budgets({ max_attached_source_units: Unset, max_attached_sources: Unset, max_drawing_labels: Set(4), max_furniture_items: Unset, max_furniture_pieces: Unset, max_page_label_bytes: Unset, max_source_hash_probes: Unset, max_source_inputs: Unset, max_source_script_runs: Unset, max_source_table_slots: Unset, max_text_units: Unset })
	mapped.max_drawing_labels == 4 and mapped.max_furniture_items == 4096
}

# Fonts and theme

expect registered_faces.len() == 1
expect failure(font_registry([BuiltIn({ limits: Unset, name: "a" }), BuiltIn({ limits: Unset, name: "a" })], [], "/f")) == Failure("wire.duplicate_font_name", "/f/1/name")
expect failure(font_registry([File({ bytes: "junk", limits: Unset, name: "j", provision: BuiltIn, scripts: ["Latn"] })], [{ bytes: [0, 1, 2, 3], name: "junk" }], "/f")) == Failure("font.invalid_resource", "/f/0")
expect failure(font_registry([File({ bytes: "absent", limits: Unset, name: "j", provision: BuiltIn, scripts: ["Latn"] })], [], "/f")) == Failure("wire.missing_resource", "/f/0/bytes")
expect failure(font_registry([BuiltIn({ limits: Set({ max_bytes: 1, max_cmap_mappings: 1, max_glyphs: 1, max_tables: 1 }), name: "a" })], [], "/f")) == Failure("font.invalid_resource", "/f/0")
expect {
	_ = font_limits({ max_bytes: 1, max_cmap_mappings: 2, max_glyphs: 3, max_tables: 4 })
	True
}
expect shaping_provision(PackagedCoverageOnly) == PackagedCoverageOnly
expect font_family(Serif) == Serif
expect font_style(BoldItalic) == BoldItalic
expect value(family_faces({ bold: Set("body"), bold_italic: Unset, italic: Unset, regular: "body" }, registered_faces, "/r")) == Value({ bold: Available(Font.FaceId.from_index(0)), bold_italic: Unavailable, italic: Unavailable, regular: Font.FaceId.from_index(0) })
expect failure(family_faces({ bold: Set("missing"), bold_italic: Unset, italic: Unset, regular: "body" }, registered_faces, "/r")) == Failure("wire.unknown_face", "/r/bold")
expect failure(theme_with_fonts({ ..no_theme, font_selection: Set(Policy(["body"])) }, BuiltInFonts, "/t")) == Failure("wire.font_policy", "/t/font_selection")
expect {
	fonts = match font_registry(built_in_face, [], "/f") {
		Ok(found) => found
		Err(_) => BuiltInFonts
	}
	match theme_with_fonts({ ..no_theme, font_selection: Set(Policy(["body"])) }, fonts, "/t") {
		Ok(found) => found.theme.font_selection != StyleFaces
		Err(_) => False
	}
}
expect {
	wire = {
		..no_theme,
		body: Set({ ..no_style, size: Set(pt(10)) }),
		bullet_indent: Set(pt(20)),
		face: Set("body"),
		family: Set(BuiltIn(Serif)),
		furniture: Set(Own({ ..no_style, leading: Set(pt(9)) })),
		international_text: Set(HebrewLatin),
		latin_shaping: Set(InterLatin),
		paragraph_spacing: Set(pt(6)),
		source_code: Set(Face("body")),
		title: Set({ ..no_style, color: Set(black) }),
	}
	d = Theme.default
	match theme(wire, registered_faces, StyleFaces, "/t") {
		Ok(found) => found.body == { ..d.body, size: Layout.Unit.points(10) } and found.bullet_indent == Layout.Unit.points(20) and found.family == BuiltIn(Serif) and found.furniture == Own({ ..d.body, leading: Layout.Unit.points(9) }) and found.paragraph_spacing == Layout.Unit.points(6) and found.title == d.title and found.headings == d.headings
		Err(_) => False
	}
}
expect failure(theme({ ..no_theme, face: Set("missing") }, [], StyleFaces, "/t")) == Failure("wire.unknown_face", "/t/face")
expect value(text_style({ ..no_style, leading: Set(pt(30)) }, { color: Theme.black, face: ThemeFace, leading: Layout.Unit.points(1), size: Layout.Unit.points(2) }, [], "/s")) == Value({ color: Theme.black, face: ThemeFace, leading: Layout.Unit.points(30), size: Layout.Unit.points(2) })
expect value(face_choice(Face("body"), registered_faces, "/c")) == Value(Face(Font.FaceId.from_index(0)))
expect failure(face_choice(Face("x"), registered_faces, "/c")) == Failure("wire.unknown_face", "/c/face")
expect value(family_choice(FromOptions, [], "/c")) == Value(FromOptions)
expect failure(family_choice(Registered({ bold: Unset, bold_italic: Unset, italic: Unset, regular: "x" }), [], "/c")) == Failure("wire.unknown_face", "/c/registered/regular")
expect {
	wire = { all: Set({ ..no_style, size: Set(pt(16)) }), h1: Set({ ..no_style, size: Set(pt(20)) }), h2: Unset, h3: Unset, h4: Unset, h5: Unset, h6: Unset }
	d = Theme.default.headings.all
	value(headings(wire, [], "/h")) == Value({ all: { ..d, size: Layout.Unit.points(16) }, h1: Own({ ..d, size: Layout.Unit.points(20) }) })
}
expect {
	wire = { code: Set({ color: Unset, font: Unset, scale: Set(Percent(90)) }), emphasis: Unset, quote: Unset, strong: Unset, strong_emphasis: Set({ font: Set(Family(BuiltIn(Serif))) }) }
	value(inline_roles(wire, [], "/i")) == Value({ code: { scale: Percent(90) }, strong_emphasis: { font: Family(BuiltIn(Serif)) } })
}
expect value(inline_style({ color: Set(Themed(black)), font: Unset, scale: Unset }, {}, [], "/s")) == Value({ color: Themed(Color.srgb8({ blue: 0, green: 0, red: 0 })) })
expect inline_color(Inherited) == Inherited
expect failure(inline_font(Face("x"), [], "/f")) == Failure("wire.unknown_face", "/f/face")
expect value(inline_font(Family(Registered({ bold: Unset, bold_italic: Unset, italic: Unset, regular: "body" })), registered_faces, "/f")) == Value(Family(Registered({ regular: Font.FaceId.from_index(0) })))
expect inline_scale(Percent(80)) == Percent(80)
expect international_text(ThaiLatin({ revision: "r", words: ["w"] })) == ThaiLatin({ revision: "r", words: ["w"] })
expect latin_shaping(NominalGlyphs) == NominalGlyphs
expect link_style({ color: Unset, underline: Set(Underline({ offset: pt(1), thickness: Millipoints(500) })) }) == { underline: Underline({ offset: Layout.Unit.points(1), thickness: Layout.Unit.millipoints(500) }) }
expect page_margin({ bottom: Unset, left: Set(pt(10)), right: Unset, top: Unset }) == { left: Layout.Unit.points(10) }
expect value(source_default(BuiltIn({ family: Mono, style: Bold }), [], "/s")) == Value(BuiltIn({ family: Mono, style: Bold }))
expect {
	wire = { body_fills: Set({ even: Set(Fill(black)), odd: Unset }), body_rule: Unset, cell_padding: Set(pt(2)), column_rule: Set(NoRule), footer_fill: Unset, frame: Set(Rule({ color: black, width: pt(1) })), header_color: Unset, header_fill: Unset, row_gap: Unset, row_header_color: Unset, rule: Unset }
	table_style(wire) == { body_fills: { even: Fill(Color.srgb8({ blue: 0, green: 0, red: 0 })) }, cell_padding: Layout.Unit.points(2), frame: Rule({ color: Color.srgb8({ blue: 0, green: 0, red: 0 }), width: Layout.Unit.points(1) }) }
}
expect table_fill(NoFill) == NoFill
expect table_rule(NoRule) == NoRule
expect theme_scope({ code: Unset, emphasis: Unset, link: Unset, quote: Unset, strong: Set(Themed(black)), text: Unset }) == { strong: Themed(Color.srgb8({ blue: 0, green: 0, red: 0 })) }

# Document

expect {
	wire = {
		..no_document,
		contents: [DestinationHeading({ level: 1, name: "intro", text: "Intro" })],
		created: Set("2026-09-14T00:00:00Z"),
		outline: Set([{ depth: 0, destination: "intro", open: True, title: "Intro" }]),
		page_labels: Set([{ prefix: "p-", start_number: 1, start_page: 0, style: RomanLower }]),
	}
	expected = Pdf.document({
		contents: [Pdf.destination_heading({ level: 1, name: "intro", text: "Intro" })],
		created: Explicit("2026-09-14T00:00:00Z"),
		language: "en",
		outline: [{ depth: 0, destination: "intro", open: True, title: "Intro" }],
		page_labels: [{ prefix: "p-", start_number: 1, start_page: 0, style: RomanLower }],
		title: "t",
	})
	match ToDocument.document(wire, []) {
		Ok(found) => same_pdf(found, expected, test_options)
		Err(_) => False
	}
}
expect {
	file = { bytes: "pixel", description: "Raw pixel", filename: "pixel.bin", media_type: "application/octet-stream", modified: "2026-01-01T00:00:00Z", necessity: Supplemental, relationship: Data }
	expected = flow([Pdf.title("t")]).with_associated_files([{ bytes: [200, 30, 40], description: "Raw pixel", filename: "pixel.bin", media_type: "application/octet-stream", modified: "2026-01-01T00:00:00Z", necessity: Supplemental, relationship: Data }])
	match map_document({ ..no_document, associated_files: Set([file]) }, test_context, "/document") {
		Ok(found) => same_pdf(found, expected, { profile: ArchiveWithFiles })
		Err(_) => False
	}
}
expect failure(associated_file({ bytes: "absent", description: "d", filename: "f", media_type: "text/plain", modified: "2026-01-01T00:00:00Z", necessity: RequiredToUnderstand, relationship: Source }, test_context, "/a/0")) == Failure("wire.missing_resource", "/a/0/bytes")
expect outline_entry({ depth: 1, destination: "d", open: False, title: "T" }) == { depth: 1, destination: "d", open: False, title: "T" }
expect page_label_range({ prefix: "", start_number: 3, start_page: 2, style: LettersUpper }) == { prefix: "", start_number: 3, start_page: 2, style: LettersUpper }
expect {
	footer = { ..no_region, center: Set([FurnitureText({ inlines: [Text({ text: "Page " }), PageNumber({ style: Decimal }), Text({ text: " of " }), TotalPages({ style: Decimal })] })]) }
	header = { ..no_region, height: pt(60), backdrop: Set(box_drawing), end: Set([FurnitureImage({ drawing: box_drawing }), FurnitureText({ inlines: [ReservedWidth({ align: End, inlines: [PageLabel], width: pt(40) })] })]), slot_inset: Set(pt(2)) }
	wire = { continuation: { footer: Set(footer), gap: Set(pt(6)), header: Unset }, first: { footer: Set(footer), gap: Unset, header: Set(header), lead: Set({ contents: [Paragraph({ text: "Lead" })], height: pt(30) }) } }
	direct_footer = Pdf.region({ center: [Pdf.furniture_text([Pdf.text("Page "), Pdf.page_number(Decimal), Pdf.text(" of "), Pdf.total_pages(Decimal)])], height: 24 })
	direct_header = Pdf.region({ backdrop: Backdrop(box), end: [Pdf.furniture_image(box), Pdf.furniture_text([Pdf.reserved_width({ align: End, contents: [Pdf.page_label], width: 40 })])], height: 60, slot_inset: 2 })
	expected = Pdf.document({
		contents: [Pdf.title("t")],
		language: "en",
		page_templates: Templates({ continuation: Pdf.page_template({ footer: direct_footer, gap: 6 }), first: Pdf.first_page_template({ footer: direct_footer, header: direct_header, lead: Pdf.lead_region(30, [Pdf.paragraph("Lead")]) }) }),
		title: "t",
	})
	match map_document({ ..no_document, templates: Set(wire) }, test_context, "/document") {
		Ok(found) => same_pdf(found, expected, test_options)
		Err(_) => False
	}
}
expect failure(page_templates({ continuation: { footer: Unset, gap: Unset, header: Unset }, first: { footer: Unset, gap: Unset, header: Set({ ..no_region, backdrop: Set({ commands: [Image({ image: JpegSrgb({ bytes: "absent", orientation: RequireDisplayReady }), placement: wire_rect(0, 0, 1, 1) })] }) }), lead: Unset } }, test_context, "/p")) == Failure("wire.missing_resource", "/p/first/header/backdrop/commands/0/image/bytes")
expect first_page_template({ footer: Unset, gap: Unset, header: Unset, lead: Unset }, test_context, "/p").is_ok()
expect page_template({ footer: Set(no_region), gap: Unset, header: Unset }, test_context, "/p").is_ok()
expect optional_region(Unset, Pdf.no_region, test_context, "/r").is_ok()
expect failure(region({ ..no_region, start: Set([FurnitureImage({ drawing: { commands: [Image({ image: JpegSrgb({ bytes: "absent", orientation: RequireDisplayReady }), placement: wire_rect(0, 0, 1, 1) })] } })]) }, test_context, "/r")) == Failure("wire.missing_resource", "/r/start/0/drawing/commands/0/image/bytes")
expect value(furniture_list([FurnitureText({ inlines: [Text({ text: "x" })] }), FurnitureImage({ drawing: box_drawing })], test_context, "/f").map_ok(|items| items.len())) == Value(2)

# Blocks

expect renders_as(blocks([Title({ text: "A" }), Paragraph({ text: "B" })], test_context, "/c"), [Pdf.title("A"), Pdf.paragraph("B")])
expect renders_as(one(AnchoredFigure({ alt: "Box", anchor: [Text({ text: "See:" })], caption: "Figure 1", drawing: box_drawing })), [Pdf.anchored_figure([Pdf.text("See:")], { alt: "Box", caption: "Figure 1", drawing: box })])
expect renders_as(one(Bibliography({ entries: [{ target: "smith", text: "Smith 2020" }] })), [Pdf.bibliography([{ target: "smith", text: "Smith 2020" }])])
expect renders_as(one(BulletList({ items: [{ contents: [Paragraph({ text: "a" })] }] })), [Pdf.bullet_list([Pdf.list_item([Pdf.paragraph("a")])])])
expect renders_as(one(Bullets({ items: ["a", "b"] })), [Pdf.bullets(["a", "b"])])
expect renders_as(
	one(Callout({ contents: [Paragraph({ text: "Note" })], fragmentation: Set(Unsplittable), name: "Note", padding: Set(pt(6)), panel: Set({ border: NoBorder, fill: Fill(black) }) })),
	[Pdf.callout({ contents: [Pdf.paragraph("Note")], fragmentation: Unsplittable, name: "Note", padding: 6, panel: { border: NoBorder, fill: Fill(Color.srgb8({ blue: 0, green: 0, red: 0 })) } })],
)
expect renders_as(
	blocks([ContentsEntry({ gap: Unset, indent: Set(pt(4)), leader: Set(Dots), reference: { align: Unset, destination: "intro", numbering: Unset, width: pt(36) }, title: [Text({ text: "Intro" })] }), DestinationHeading({ level: 1, name: "intro", text: "Intro" })], test_context, "/c"),
	[Pdf.contents_entry({ indent: 4, leader: Dots, reference: { destination: "intro", width: 36 }, title: [Pdf.text("Intro")] }), Pdf.destination_heading({ level: 1, name: "intro", text: "Intro" })],
)
expect renders_as(
	blocks([Decoration({ above: Set(pt(2)), below: Unset, drawing: box_drawing, layer: Set(Behind) }), Paragraph({ text: "After" })], test_context, "/c"),
	[Pdf.decoration({ above: 2, drawing: box, layer: Behind }), Pdf.paragraph("After")],
)
expect renders_as(one(DestinationParagraph({ name: "p", text: "Para" })), [Pdf.destination_paragraph({ name: "p", text: "Para" })])
expect renders_as(one(Division({ contents: [Paragraph({ text: "a" })] })), [Pdf.division([Pdf.paragraph("a")])])
expect renders_as(one(Figure({ alt: "Box", caption: Caption("Fig"), drawing: box_drawing, fit: Set(ScaleToFit({ minimum_percent: 50 })) })), [Pdf.figure({ alt: "Box", caption: Pdf.caption("Fig"), drawing: box, fit: ScaleToFit({ minimum_percent: 50 }) })])
expect renders_as(
	blocks([RichParagraph({ inlines: [Text({ text: "Claim " }), FootnoteMarker({ id: "n1", text: "[1]" })] }), FootnoteDefinition({ body: "Source.", id: "n1", label: "[1]" })], test_context, "/c"),
	[Pdf.rich_paragraph([Pdf.text("Claim "), Pdf.footnote_marker({ id: "n1", text: "[1]" })]), Pdf.footnote_definition({ body: "Source.", id: "n1", label: "[1]" })],
)
expect renders_as(
	blocks([GeneratedContents({ depth: Set(2), gap: Unset, indent_step: Unset, leader: Set(Dots), numbering: Unset, overrides: Set([{ target: "intro", title: "Start" }]), page_width: Unset, scope: Unset }), DestinationHeading({ level: 1, name: "intro", text: "Intro" })], test_context, "/c"),
	[Pdf.generated_contents({ depth: 2, leader: Dots, overrides: [{ target: "intro", title: "Start" }] }), Pdf.destination_heading({ level: 1, name: "intro", text: "Intro" })],
)
expect renders_as(one(Heading({ level: 1, text: "H" })), [Pdf.heading(1, "H")])
expect renders_as(
	blocks([DestinationParagraph({ name: "p", text: "Para" }), Index({ entries: [{ destinations: ["p"], term: "para" }], numbering: Set(Physical), page_width: Unset })], test_context, "/c"),
	[Pdf.destination_paragraph({ name: "p", text: "Para" }), Pdf.index({ entries: [{ destinations: ["p"], term: "para" }], numbering: Physical })],
)
expect renders_as(
	blocks([DestinationParagraph({ name: "p", text: "Para" }), InternalLink({ destination: "p", text: "Back" })], test_context, "/c"),
	[Pdf.destination_paragraph({ name: "p", text: "Para" }), Pdf.internal_link({ destination: "p", text: "Back" })],
)
expect renders_as(one(KeepTogether({ contents: [Paragraph({ text: "a" }), Paragraph({ text: "b" })] })), [Pdf.keep_together([Pdf.paragraph("a"), Pdf.paragraph("b")])])
expect renders_as(
	blocks([KeepWithNext({ contents: [Paragraph({ text: "a" })], keep: Required }), Paragraph({ text: "b" })], test_context, "/c"),
	[Pdf.keep_with_next(Required, Pdf.paragraph("a")), Pdf.paragraph("b")],
)
expect failure(one(KeepWithNext({ contents: [], keep: Preferred }))) == Failure("wire.keep_with_next_contents", "/b/contents")
expect renders_as(one(Link({ text: "Site", uri: "https://example.org" })), [Pdf.link({ text: "Site", uri: "https://example.org" })])
expect renders_as(one(MultiColumn({ contents: [Paragraph({ text: "a" })], first: pt(200), gutter: pt(20), second: pt(200) })), [Pdf.multi_column({ contents: [Pdf.paragraph("a")], first: 200, gutter: 20, second: 200 })])
expect renders_as(one(NumberedList({ items: [{ contents: [Paragraph({ text: "a" })] }], start: Set(3), style: Set(LowerRoman) })), [Pdf.numbered_list({ start: 3, style: LowerRoman }, [Pdf.list_item([Pdf.paragraph("a")])])])
expect renders_as(blocks([Paragraph({ text: "a" }), PageBreak, Paragraph({ text: "b" })], test_context, "/c"), [Pdf.paragraph("a"), Pdf.page_break, Pdf.paragraph("b")])
expect renders_as(
	one(PageScope({ contents: [Paragraph({ text: "a" })], page_templates: Set({ continuation: { footer: Unset, gap: Set(pt(4)), header: Unset }, opening: { footer: Unset, gap: Unset, header: Unset } }), running_label: Set("Ch 1") })),
	[Pdf.page_scope({ page_templates: Templates({ continuation: Pdf.page_template({ gap: 4 }), opening: Pdf.page_template({}) }), running_label: Label("Ch 1") }, [Pdf.paragraph("a")])],
)
expect renders_as(one(Part({ contents: [Paragraph({ text: "a" })] })), [Pdf.part([Pdf.paragraph("a")])])
expect renders_as(one(Scoped({ contents: [Paragraph({ text: "a" })], scope: { code: Unset, emphasis: Unset, link: Unset, quote: Unset, strong: Unset, text: Set(Themed(black)) } })), [Pdf.scoped({ text: Themed(Color.srgb8({ blue: 0, green: 0, red: 0 })) }, [Pdf.paragraph("a")])])
expect renders_as(one(Section({ contents: [Paragraph({ text: "a" })] })), [Pdf.section([Pdf.paragraph("a")])])
expect renders_as(blocks([Paragraph({ text: "a" }), Spacer({ amount: pt(12) }), Paragraph({ text: "b" })], test_context, "/c"), [Pdf.paragraph("a"), Pdf.spacer(12), Pdf.paragraph("b")])
expect renders_as(one(Table(small_table([text_cell("x")]))), [direct_table([Pdf.cell([Pdf.text("x")])])])
expect renders_as(one(Title({ text: "T" })), [Pdf.title("T")])
expect renders_as(
	one(SourceBlock({ background: Set(Srgb8({ blue: 240, green: 240, red: 240 })), color: Unset, face: Set(BuiltIn({ family: Mono, style: Regular })), foregrounds: Set([{ color: black, end: 3, start: 0 }]), fragmentation: Unset, leading: Unset, padding: Set(pt(4)), size: Unset, tabs: Set(ExpandTo(2)), text: "let x = 1", wrap: Set(Wrap) })),
	[Pdf.source_block({ background: Background(Color.srgb8({ blue: 240, green: 240, red: 240 })), face: BuiltIn({ family: Mono, style: Regular }), foregrounds: [{ color: Color.srgb8({ blue: 0, green: 0, red: 0 }), end: 3, start: 0 }], padding: 4, tabs: ExpandTo(2), text: "let x = 1", wrap: Wrap })],
)
expect failure(block(SourceBlock({ background: Unset, color: Unset, face: Set(Face("x")), foregrounds: Unset, fragmentation: Unset, leading: Unset, padding: Unset, size: Unset, tabs: Unset, text: "x", wrap: Unset }), test_context, "/b")) == Failure("wire.unknown_face", "/b/face/face")
expect value(list_items([{ contents: [Paragraph({ text: "a" })] }], test_context, "/i").map_ok(|items| items.len())) == Value(1)
expect number_style(UpperAlpha) == UpperAlpha
expect keep(Preferred) == Preferred
expect fragmentation(Lines) == Lines
expect callout_panel({ border: Border({ color: black, width: pt(1) }), fill: NoFill }) == { border: Border({ color: Color.srgb8({ blue: 0, green: 0, red: 0 }), width: Layout.Unit.points(1) }), fill: NoFill }
expect leader(NoLeader) == NoLeader
expect renders_as(one(Figure({ alt: "Box", caption: NoCaption, drawing: box_drawing, fit: Unset })), [Pdf.figure({ alt: "Box", caption: caption(NoCaption), drawing: box })])
expect figure_fit(Exact) == Exact
expect {
	mapped = generated_contents({ depth: Unset, gap: Set(pt(3)), indent_step: Unset, leader: Unset, numbering: Set(PageLabel), overrides: Unset, page_width: Unset, scope: Set(Under("intro")) })
	mapped.gap == Layout.Unit.points(3) and mapped.numbering == PageLabel and mapped.depth == 6 and mapped.scope == Under("intro")
}
expect value(source_block({ background: Unset, color: Unset, face: Unset, foregrounds: Unset, fragmentation: Set(Unsplittable), leading: Unset, padding: Unset, size: Set(pt(8)), tabs: Unset, text: "x", wrap: Unset }, [], "/s").map_ok(|props| props.size == Layout.Unit.points(8) and props.fragmentation == Unsplittable and props.leading == Layout.Unit.points(12))) == Value(True)

# Inline content

expect {
	wire = [
		Text({ text: "a " }),
		Emphasis({ inlines: [Text({ text: "em" })] }),
		Text({ text: " " }),
		Code({ text: "x" }),
		Text({ text: " " }),
		Quote({ inlines: [Text({ text: "q" })] }),
		LineBreak,
		InLanguage({ inlines: [Text({ text: "bonjour" })], tag: "fr" }),
		Text({ text: " " }),
		Expansion({ expanded: "Goods and Services Tax", text: "GST" }),
		Text({ text: " " }),
		InlineLink({ inlines: [Text({ text: "site" })], uri: "https://example.org" }),
		Text({ text: " " }),
		InlineInternalLink({ inlines: [Text({ text: "back" })], destination: "p" }),
		Text({ text: " " }),
		Citation({ target: "smith", text: "[S]" }),
		Text({ text: " " }),
		PageReference({ align: Unset, destination: "p", numbering: Unset, width: pt(30) }),
		Text({ text: " " }),
		FlowPageReference({ destination: "p", numbering: Set(Physical) }),
	]
	expected = [
		Pdf.text("a "),
		Pdf.emphasis([Pdf.text("em")]),
		Pdf.text(" "),
		Pdf.code("x"),
		Pdf.text(" "),
		Pdf.quote([Pdf.text("q")]),
		Pdf.line_break,
		Pdf.in_language("fr", [Pdf.text("bonjour")]),
		Pdf.text(" "),
		Pdf.expansion({ expanded: "Goods and Services Tax", text: "GST" }),
		Pdf.text(" "),
		Pdf.inline_link([Pdf.text("site")], "https://example.org"),
		Pdf.text(" "),
		Pdf.inline_internal_link([Pdf.text("back")], "p"),
		Pdf.text(" "),
		Pdf.citation({ target: "smith", text: "[S]" }),
		Pdf.text(" "),
		Pdf.page_reference({ destination: "p", width: 30 }),
		Pdf.text(" "),
		Pdf.flow_page_reference({ destination: "p", numbering: Physical }),
	]
	renders_as(
		blocks([DestinationParagraph({ name: "p", text: "Para" }), RichParagraph({ inlines: wire }), Bibliography({ entries: [{ target: "smith", text: "Smith 2020" }] })], test_context, "/c"),
		[Pdf.destination_paragraph({ name: "p", text: "Para" }), Pdf.rich_paragraph(expected), Pdf.bibliography([{ target: "smith", text: "Smith 2020" }])],
	)
}
expect renders_as(one(RichParagraph({ inlines: [Strong({ inlines: [Text({ text: "s" })] }), Text({ text: " t" })] })), [Pdf.rich_paragraph([inline(Strong({ inlines: [Text({ text: "s" })] })), Pdf.text(" t")])])
expect {
	region_wire = { ..no_region, start: Set([FurnitureText({ inlines: [RunningLabel, Text({ text: " " }), PageLabel] })]) }
	page_wire = { footer: Unset, gap: Unset, header: Set(region_wire) }
	direct = Pdf.page_template({ header: Pdf.region({ height: 24, start: [Pdf.furniture_text([Pdf.running_label, Pdf.text(" "), Pdf.page_label])] }) })
	expected = Pdf.document({ contents: [Pdf.page_scope({ running_label: Label("One") }, [Pdf.paragraph("a")])], language: "en", page_templates: Templates({ continuation: direct, first: Pdf.first_page_template({}) }), title: "t" })
	wire = { ..no_document, contents: [PageScope({ contents: [Paragraph({ text: "a" })], page_templates: Unset, running_label: Set("One") })], templates: Set({ continuation: page_wire, first: { footer: Unset, gap: Unset, header: Unset, lead: Unset } }) }
	match map_document(wire, test_context, "/document") {
		Ok(found) => same_pdf(found, expected, test_options)
		Err(_) => False
	}
}
expect page_reference_numbering(PageLabel) == PageLabel
expect {
	mapped = page_reference({ align: Set(Start), destination: "d", numbering: Set(PageLabel), width: Millipoints(36500) })
	mapped.align == Start and mapped.destination == "d" and mapped.numbering == PageLabel and mapped.width == Layout.Unit.millipoints(36500)
}

# Tables

expect {
	wire = {
		body_rows: [{ cells: [Header({ inlines: [Text({ text: "Row" })], layout: Set({ align: Set(Aligned(End)), column_span: Unset, fill: Set(black), headers: Unset, key: Set("r1"), row_span: Unset }), scope: Row }), Data({ inlines: [Text({ text: "1" })], layout: Set({ align: Unset, column_span: Unset, fill: Unset, headers: Set(["c1", "r1"]), key: Unset, row_span: Unset }) })] }],
		caption: Caption("Cap"),
		columns: [{ align: Start, width: Content }, { align: End, width: Fixed(pt(60)) }],
		footer_rows: Set([{ cells: [text_cell("f"), text_cell("g")] }]),
		header_rows: Set([{ cells: [Header({ inlines: [], layout: Unset, scope: Both }), Header({ inlines: [Text({ text: "Col" })], layout: Set({ align: Unset, column_span: Unset, fill: Unset, headers: Unset, key: Set("c1"), row_span: Unset }), scope: Column })] }]),
		row_split: Set(SplitRows),
	}
	direct = Pdf.table({
		body_rows: [Pdf.row([Pdf.header_cell_with([Pdf.text("Row")], { layout: { align: Aligned(End), fill: CellFill(Color.srgb8({ blue: 0, green: 0, red: 0 })), key: Named("r1") }, scope: Row }), Pdf.cell_with([Pdf.text("1")], { headers: Explicit(["c1", "r1"]) })])],
		caption: Pdf.caption("Cap"),
		columns: [{ align: Start, width: Content }, { align: End, width: Fixed(60) }],
		footer_rows: [Pdf.row([Pdf.cell([Pdf.text("f")]), Pdf.cell([Pdf.text("g")])])],
		header_rows: [Pdf.row([Pdf.header_cell(Both, []), Pdf.header_cell_with([Pdf.text("Col")], { layout: { key: Named("c1") }, scope: Column })])],
		row_split: SplitRows,
	})
	renders_as(one(Table(wire)), [direct])
}
expect {
	mapped = table(small_table([text_cell("x")]))
	mapped.row_split == KeepRows and mapped.footer_rows.len() == 0 and mapped.columns.len() == 1
}
expect column({ align: Center, width: Fixed(pt(5)) }) == { align: Center, width: Fixed(Layout.Unit.points(5)) }
expect renders_as(one(Table({ ..small_table([text_cell("a"), text_cell("b")]), body_rows: [{ cells: [text_cell("a"), text_cell("b")] }] })), [direct_table([Pdf.cell([Pdf.text("a")]), Pdf.cell([Pdf.text("b")])])])
expect renders_as(one(Table(small_table([column_header("h")]))), [direct_table([cell(column_header("h"))])])
expect {
	_ = row({ cells: [text_cell("a")] })
	True
}
expect scope(Both) == Both
expect {
	mapped = cell_props({ align: Set(FirstColumn), column_span: Set(2), fill: Unset, headers: Unset, key: Unset, row_span: Set(3) })
	mapped.align == FirstColumn and mapped.column_span == 2 and mapped.row_span == 3 and mapped.headers == FromScopes and mapped.key == Unnamed
}

# Drawings and images

expect {
	segments = [MoveTo({ x: pt(2), y: pt(2) }), LineTo({ x: pt(30), y: pt(2) }), CubicTo({ control_1: { x: pt(30), y: pt(10) }, control_2: { x: pt(20), y: pt(20) }, end: { x: pt(10), y: pt(20) } }), Close, Rectangle(wire_rect(2, 2, 5, 5))]
	label_wire = { align: Set(Center), color: Unset, origin: { x: pt(20), y: pt(5) }, size: pt(8), text: "L" }
	wire = {
		commands: [
			Path({ path: segments, style: { fill: Set(black), stroke: Set({ color: black, width: pt(1) }) } }),
			Group({ drawing: box_drawing, offset: { x: pt(2), y: pt(2) } }),
			Image({ image: Rgb8({ alpha: Set({ bytes: "alpha", row_stride: 1 }), dimensions: { height: 1, width: 1 }, pixels: "pixel", row_stride: 3 }), placement: wire_rect(0, 0, 10, 10) }),
			Text({ label: label_wire, role: Unset }),
			Text({ label: label_wire, role: Set(Strong) }),
		],
	}
	ink = Color.srgb8({ blue: 0, green: 0, red: 0 })
	path_value = Scene.PathBuilder.start.move_to(Layout.point({ x: 2, y: 2 })).line_to(Layout.point({ x: 30, y: 2 })).cubic_to({ control_1: Layout.point({ x: 30, y: 10 }), control_2: Layout.point({ x: 20, y: 20 }), end: Layout.point({ x: 10, y: 20 }) }).close().rectangle(Layout.rect({ x: 2, y: 2, width: 5, height: 5 })).finish()
	label_value : Scene.Label
	label_value = { align: Center, origin: Layout.point({ x: 20, y: 5 }), size: 8, text: "L" }
	image = Image.Source.rgb8({ alpha: PackedAlpha({ bytes: [128], row_stride: 1 }), dimensions: { height: 1, width: 1 }, pixels: [200, 30, 40], row_stride: 3 })
	expected = Scene.Drawing.empty
		.path({ path: path_value, style: { fill: AuthorSolidFill(ink), stroke: AuthorSolidStroke({ color: ink, width: 1 }) } })
		.group({ drawing: box, offset: Layout.point({ x: 2, y: 2 }) })
		.image({ image, placement: Layout.rect({ x: 0, y: 0, width: 10, height: 10 }) })
		.text(label_value)
		.text_in({ label: label_value, role: Strong })
	match drawing(wire, test_context, "/d") {
		Ok(found) => same_pdf(flow([Pdf.figure({ alt: "Chart", caption: Pdf.no_caption, drawing: found })]), flow([Pdf.figure({ alt: "Chart", caption: Pdf.no_caption, drawing: expected })]), test_options)
		Err(_) => False
	}
}
expect failure(drawing({ commands: [Group({ drawing: { commands: [Image({ image: Gray8({ alpha: Unset, dimensions: { height: 1, width: 1 }, pixels: "absent", row_stride: 1 }), placement: wire_rect(0, 0, 1, 1) })] }, offset: { x: pt(0), y: pt(0) } })] }, test_context, "/d")) == Failure("wire.missing_resource", "/d/commands/0/drawing/commands/0/image/pixels")
expect {
	style = path_style({ fill: Unset, stroke: Unset })
	style.fill == AuthorNoFill and style.stroke == AuthorNoStroke
}
expect path_segment(LineTo({ x: pt(1), y: pt(2) })) == LineTo(Layout.point({ x: 1, y: 2 }))
expect {
	mapped = label({ align: Unset, color: Unset, origin: { x: pt(1), y: pt(2) }, size: pt(9), text: "x" })
	mapped.align == Start and mapped.color == Color.srgb8({ blue: 0, green: 0, red: 0 }) and mapped.origin == Layout.point({ x: 1, y: 2 }) and mapped.size == Layout.Unit.points(9) and mapped.text == "x"
}
expect inline_role(Code) == Code
expect failure(image_source(Rgb8({ alpha: Set({ bytes: "absent", row_stride: 1 }), dimensions: { height: 1, width: 1 }, pixels: "pixel", row_stride: 3 }), test_context, "/i")) == Failure("wire.missing_resource", "/i/alpha/bytes")
expect {
	mapped = value(image_source(JpegSrgb({ bytes: "pixel", orientation: ApplyBeforePlacement }), test_context, "/i"))
	match mapped {
		Value(source) => Image.Source.inspect(source) == JpegSrgbView({ bytes: [200, 30, 40], orientation: ApplyBeforePlacement })
		Failed => False
	}
}

# Resource keys

expect keys_blocks([], [Paragraph({ text: "a" }), Figure({ alt: "a", caption: NoCaption, drawing: { commands: [Image({ image: JpegSrgb({ bytes: "j", orientation: RequireDisplayReady }), placement: wire_rect(0, 0, 1, 1) })] }, fit: Unset })]) == ["j"]
expect keys_block(["x"], BulletList({ items: [{ contents: [Decoration({ above: Unset, below: Unset, drawing: { commands: [Image({ image: Gray8({ alpha: Unset, dimensions: { height: 1, width: 1 }, pixels: "g", row_stride: 1 }), placement: wire_rect(0, 0, 1, 1) })] }, layer: Unset })] }] })) == ["x", "g"]
expect keys_items([], [{ contents: [AnchoredFigure({ alt: "a", anchor: [], caption: "c", drawing: { commands: [Image({ image: JpegSrgb({ bytes: "k", orientation: RequireDisplayReady }), placement: wire_rect(0, 0, 1, 1) })] } })] }]) == ["k"]
expect {
	backdrop = { commands: [Image({ image: JpegSrgb({ bytes: "b", orientation: RequireDisplayReady }), placement: wire_rect(0, 0, 1, 1) })] }
	furniture = { commands: [Image({ image: JpegSrgb({ bytes: "f", orientation: RequireDisplayReady }), placement: wire_rect(0, 0, 1, 1) })] }
	header = { ..no_region, backdrop: Set(backdrop), end: Set([FurnitureText({ inlines: [] }), FurnitureImage({ drawing: furniture })]) }
	lead = { contents: [Figure({ alt: "a", caption: NoCaption, drawing: furniture, fit: Unset })], height: pt(10) }
	keys_page_templates([], { continuation: { footer: Set(header), gap: Unset, header: Unset }, first: { footer: Unset, gap: Unset, header: Set(header), lead: Set(lead) } }) == ["b", "f", "f", "b", "f"]
}
expect keys_page_template([], { footer: Unset, gap: Unset, header: Unset }) == []
expect keys_optional_region([], Set({ ..no_region, center: Set([FurnitureImage({ drawing: box_drawing })]) })) == []
expect keys_drawing([], { commands: [Group({ drawing: { commands: [Image({ image: Rgb8({ alpha: Set({ bytes: "a", row_stride: 1 }), dimensions: { height: 1, width: 1 }, pixels: "p", row_stride: 3 }), placement: wire_rect(0, 0, 1, 1) })] }, offset: { x: pt(0), y: pt(0) } })] }) == ["p", "a"]
expect keys_block([], PageScope({ contents: [], page_templates: Set({ continuation: { footer: Unset, gap: Unset, header: Set({ ..no_region, backdrop: Set({ commands: [Image({ image: JpegSrgb({ bytes: "s", orientation: RequireDisplayReady }), placement: wire_rect(0, 0, 1, 1) })] }) }) }, opening: { footer: Unset, gap: Unset, header: Unset } }), running_label: Unset })) == ["s"]
expect pick_map(Set(2), 0, |n| n + 1) == 3
expect pick(Unset, 4) == 4
expect {
	response = rejection(LimitExceeded, "f", "/p", "m")
	match response.error {
		LimitExceeded => response.diagnostics.map(|d| d.code) == ["limit_exceeded"]
		_ => False
	}
}
