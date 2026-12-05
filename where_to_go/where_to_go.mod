return {
	run = function()
		fassert(rawget(_G, "new_mod"), "`where_to_go` encountered an error loading the Darktide Mod Framework.")

		new_mod("where_to_go", {
			mod_script       = "where_to_go/scripts/mods/where_to_go/where_to_go",
			mod_data         = "where_to_go/scripts/mods/where_to_go/where_to_go_data",
			mod_localization = "where_to_go/scripts/mods/where_to_go/where_to_go_localization",
		})
	end,
	packages = {},
}
