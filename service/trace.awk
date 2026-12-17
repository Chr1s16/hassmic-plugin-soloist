# Reads `soloist ctl trace` (a line an event: "<ms> {json}") and keeps what the status needs in OUT (key=value
# lines, rewritten on a change, in one write).  RAW gets the first three lines of each event type, to check the parsing.
# Only the fields of Soloist's WebSocket API reference are read: auth_state, device_changed, playback_state,
# track_changed, playback_changed, volume_changed.
function jstr(s,    o, c, i, n) {
    o = ""; n = length(s)
    for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (c == "\"") break
        if (c == "\\") { i++; c = substr(s, i, 1)
            if (c == "n" || c == "t" || c == "r") c = " "
            else if (c == "u") { c = "?"; i += 4 } }
        o = o c
    }
    gsub(/[\r\n=]/, " ", o)
    return o
}
function jval(s, k,    r) {
    r = "\"" k "\"[ \t]*:[ \t]*"
    if (!match(s, r)) return ""
    s = substr(s, RSTART + RLENGTH)
    if (substr(s, 1, 1) == "\"") return jstr(substr(s, 2))
    if (match(s, /^[-+.0-9a-zA-Z]+/)) return substr(s, 1, RLENGTH)
    return ""
}
function item(s,    i, sub_, t, a, ci) {
    i = index(s, "\"item\""); if (!i) return
    sub_ = substr(s, i + 6)
    t = ""; a = ""
    ci = index(sub_, "\"identity\""); if (ci) t = jval(substr(sub_, ci), "name")
    ci = index(sub_, "\"creators\""); if (ci) a = jval(substr(sub_, ci), "name")
    st["title"] = t; st["artist"] = a
}
function save(    k, line) {
    line = ""
    for (k in st) line = line k "=" st[k] "\n"
    if (line == last) return
    last = line
    printf "%s", line > out; close(out)     # one small write (no system(): busybox's would want /bin/sh)
}
{
    j = index($0, "{"); if (!j) next
    s = substr($0, j)
    ty = jval(s, "type")
    if (seen[ty]++ < 3 && raw != "") { print substr(s, 1, 1500) >> raw; close(raw) }
    if (ty == "auth_state") { st["logged_in"] = jval(s, "logged_in"); st["is_active"] = jval(s, "is_active") }
    else if (ty == "device_changed") st["is_active"] = jval(s, "is_active")
    else if (ty == "playback_state") { st["status"] = jval(s, "status"); v = jval(s, "volume"); if (v != "") st["volume"] = v
        a = jval(s, "is_active"); if (a != "") st["is_active"] = a; item(s) }
    else if (ty == "track_changed") item(s)
    else if (ty == "playback_changed") st["status"] = jval(s, "status")
    else if (ty == "volume_changed") st["volume"] = jval(s, "volume")
    else next
    save()
}
