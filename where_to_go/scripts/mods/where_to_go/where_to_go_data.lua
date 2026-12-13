local mod = get_mod("where_to_go")

local colour_options = {
	{ text = "colour_gold", value = "gold" },
	{ text = "colour_amber", value = "amber" },
	{ text = "colour_cyan", value = "cyan" },
	{ text = "colour_green", value = "green" },
	{ text = "colour_white", value = "white" },
	{ text = "colour_red", value = "red" },
	{ text = "colour_purple", value = "purple" },
}

return {
	name = mod:localize("mod_name"),
	description = mod:localize("mod_description"),
	is_togglable = true,
	options = {
		widgets = {
			{
				setting_id      = "toggle_key",
				type            = "keybind",
				default_value   = {},
				keybind_global  = false,
				keybind_trigger = "pressed",
				keybind_type    = "function_call",
				function_name   = "toggle_trail",
			},
			{
				setting_id    = "start_visible",
				type          = "checkbox",
				default_value = true,
			},
			{
				setting_id    = "follow_objectives",
				type          = "checkbox",
				default_value = true,
				tooltip       = "follow_objectives_tooltip",
			},
			{
				setting_id  = "your_trail",
				type        = "group",
				sub_widgets = {
					{
						setting_id      = "mark_key",
						type            = "keybind",
						default_value   = { "f7" },
						keybind_global  = false,
						keybind_trigger = "pressed",
						keybind_type    = "function_call",
						function_name   = "mark_point",
					},
					{
						setting_id      = "undo_key",
						type            = "keybind",
						default_value   = { "f8" },
						keybind_global  = false,
						keybind_trigger = "pressed",
						keybind_type    = "function_call",
						function_name   = "undo_point",
					},
					{
						setting_id    = "mine_colour",
						type          = "dropdown",
						default_value = "cyan",
						options       = table.clone(colour_options),
					},
					{
						setting_id    = "record_walk",
						type          = "checkbox",
						default_value = true,
						tooltip       = "record_walk_tooltip",
					},
				},
			},
			{
				setting_id  = "look",
				type        = "group",
				sub_widgets = {
					{
						setting_id    = "style",
						type          = "dropdown",
						default_value = "line",
						options       = {
							{ text = "style_line", value = "line" },
							{ text = "style_magic", value = "magic" },
							{ text = "style_arrows", value = "arrows" },
							{ text = "style_discs", value = "discs" },
						},
					},
					{
						setting_id      = "line_width",
						type            = "numeric",
						default_value   = 0.25,
						range           = { 0.1, 0.6 },
						decimals_number = 2,
					},
					{
						setting_id    = "sparkles",
						type          = "checkbox",
						default_value = true,
						tooltip       = "sparkles_tooltip",
					},
					{
						setting_id    = "pulse",
						type          = "checkbox",
						default_value = true,
						tooltip       = "pulse_tooltip",
					},
					{
						setting_id    = "colour",
						type          = "dropdown",
						default_value = "gold",
						options       = table.clone(colour_options),
					},
					{
						setting_id    = "direction_colours",
						type          = "checkbox",
						default_value = true,
						tooltip       = "direction_colours_tooltip",
					},
					{
						setting_id    = "hint_colour",
						type          = "dropdown",
						default_value = "white",
						options       = table.clone(colour_options),
					},
					{
						setting_id      = "trail_length",
						type            = "numeric",
						default_value   = 40,
						range           = { 10, 120 },
					},
					{
						setting_id      = "arrow_spacing",
						type            = "numeric",
						default_value   = 2.5,
						range           = { 1, 6 },
						decimals_number = 1,
					},
					{
						setting_id      = "arrow_size",
						type            = "numeric",
						default_value   = 0.9,
						range           = { 0.3, 2 },
						decimals_number = 1,
					},
					{
						setting_id    = "thickness",
						type          = "numeric",
						default_value = 4,
						range         = { 1, 8 },
					},
					{
						setting_id    = "animate",
						type          = "checkbox",
						default_value = false,
					},
					{
						setting_id    = "snap_to_floor",
						type          = "checkbox",
						default_value = true,
					},
					{
						setting_id    = "show_hints",
						type          = "checkbox",
						default_value = true,
						tooltip       = "show_hints_tooltip",
					},
				},
			},
		},
	},
}
