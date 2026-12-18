package main

import "core:fmt"
import "core:strings"

// Lists from the scores the scan keeps (0.19+): maps passed only with mods
// that make them easier, and maps without a full combo.

Less_Mod :: enum {
	EZ,
	HT,
	NF,
}
Less_Mods :: bit_set[Less_Mod]

// "EZ HT NF", or "EZ+NF" with sep '+'
less_mods_text :: proc(mods: Less_Mods, sep: byte = ' ') -> string {
	b := strings.builder_make(context.temp_allocator)
	for m in Less_Mod {
		if m in mods {
			if strings.builder_len(b) > 0 {
				strings.write_byte(&b, sep)
			}
			fmt.sbprintf(&b, "%v", m)
		}
	}
	return strings.to_string(b)
}
