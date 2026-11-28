## The wire types: the single definition of the request and response format.
##
## Every JSON document a wrapper sends, and every generated type in the
## JavaScript and Python packages, is a mechanical image of the types below
## (see docs/contributing.md, "Wire types"). Change the format here, then run
## `scripts/regenerate.py`.
##
## This module imports nothing, holds only plain data, and declares every
## type as a nominal type inside `Wire` so the glue type table names it
## `Wire.<Name>`.
Wire := [].{
	## One render request. `schema` is the integer schema version.
	Request := { document : Document, options : Options, schema : U32 }

	## The rejection response body. A successful render returns PDF bytes,
	## which are not JSON and have no wire type.
	Response := { diagnostics : List(Diagnostic), error : ErrorKind, truncated : Bool }

	ErrorKind := [InvalidDocument, InvalidRequest, InvalidResource, LimitExceeded, UnsupportedFeature]

	Diagnostic := {
		code : Str,
		details : List(Str),
		feature : [Set(Str), Unset],
		message : Str,
		path : [Set(Str), Unset],
	}

	## The facade's options record. Omitted fields keep the facade defaults.
	Options := { profile : [Set(Profile), Unset] }

	Profile := [AccessibleArchive, AccessibleArchiveWithFiles, AccessibleForm, Archive, ArchiveWithFiles, Standard]

	Document := { contents : List(Block), language : Str, title : Str }

	Block := [
		Heading({ level : U8, text : Str }),
		Paragraph({ inlines : List(Inline) }),
		Table(Table),
		Title({ text : Str }),
	]

	Inline := [Strong(List(Inline)), Text(Str)]

	Table := {
		body_rows : List(Row),
		caption : Caption,
		columns : List(Column),
		footer_rows : [Set(List(Row)), Unset],
		header_rows : [Set(List(Row)), Unset],
	}

	Caption := [Caption(Str), NoCaption]

	## `Fixed` is a width in whole points.
	Column := { align : Align, width : ColumnWidth }

	ColumnWidth := [Content, Fixed(U32), Share(U16)]

	Align := [Center, End, Start]

	Row := { cells : List(Cell) }

	Cell := [Data({ inlines : List(Inline) }), Header({ inlines : List(Inline), scope : Scope })]

	Scope := [Both, Column, Row]
}
