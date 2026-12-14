-- Luacheck configuration for the Library Sync KOReader plugin.

max_line_length = 150

globals = {
    "G_reader_settings",
}

unused_args = false
redefined = false

exclude_files = {
    "spec/*",
}
