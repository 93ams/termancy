# The terminal component, for the site's gallery: zig build site-gifs records it.
Set FontSize 16
Set Width 760
Set Height 360
Env SHELL "sh"
Type "termancy ui demo terminal"
Enter
Sleep 1s
Type "echo $((6 * 7))"
Enter
Sleep 500ms
Type "printf '%s\\n' one two three"
Enter
Sleep 1500ms
Ctrl+]
Sleep 500ms
Tab
Sleep 700ms
Type "q"
Sleep 1s
