package ftindex

import "core:fmt"
import "core:math"
import "core:strings"
import ftq "../ftquery"

Geo_Point :: struct {
	lon, lat: f64,
}

geo_parse_point :: proc(value: string) -> (Geo_Point, string) {
	split := -1
	for ch, i in transmute([]u8)value {
		if ch == ',' || ch == ' ' {
			split = i
			break
		}
	}
	if split < 0 {
		return {}, "SEARCH_PARSE_ARGS Invalid geo string: missing separator"
	}
	parts := [2]string{value[:split], value[split+1:]}
	coordinates: [2]f64
	for component, i in parts {
		raw := strings.trim_space(component)
		n, ok := number_parse(raw)
		if math.is_inf(n) || strings.equal_fold(raw, "nan") {
			return {}, "SEARCH_PARSE_ARGS Geo coordinates must be finite"
		}
		if !ok {
			message := "cannot parse float from empty string" if raw == "" else "invalid float literal"
			return {}, fmt.tprintf("SEARCH_PARSE_ARGS Invalid geo string %q: %s", component, message)
		}
		coordinates[i] = n
	}
	lon, lat := coordinates[0], coordinates[1]
	if lon < -180 || lon > 180 || lat < -ftq.GEO_LAT_LIMIT || lat > ftq.GEO_LAT_LIMIT {
		return {}, fmt.tprintf("SEARCH_GEO_COORDINATES_INVALID Invalid geo coordinates: %.6f, %.6f", lon, lat)
	}
	return {lon, lat}, ""
}

GEO_UNIT_METRES := [ftq.Unit]f64{.M=1, .Km=1000, .Mi=1609.34, .Ft=0.3048}
