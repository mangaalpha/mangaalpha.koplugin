-- Standard KOReader plugin global whitelist template (LuaJIT 2.1)
std = "luajit"
max_line_length = 140
unused_args = false
globals = {
    "G_reader_settings",
    "G_defaults",
    "DGENERIC_ICON_SIZE",
    "DEVICE_ID",
    "DEBUG",
    "jit",
    "bit",
}
read_globals = {
    "_",
    "C_",
    "N_",
    "NC_",
    "T",
    "G_reader_settings",
    "G_defaults",
}
files["**/*_spec.lua"] = {
    std = "luajit+busted",
}
files["spec/**/*.lua"] = {
    std = "luajit+busted",
}
