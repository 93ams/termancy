# Runs termancy's nushell completion the way nushell would: `nu complete.nu <termancy>`, with
# the words on standard input, one per line, completes the last word of `termancy <word>...`
# with the external completer the script installs, and prints its candidates, one per line,
# as `candidate<TAB>description`, or `<files>` when the completer leaves it to nushell's file
# completion. The words come on standard input because nushell drops an
# empty argument, the word after a space.
def main [termancy: string] {
    let words = $in | split row "\n"
    # The completion script calls `termancy` by name: put the binary under test first on the path.
    $env.PATH = [($termancy | path dirname)]
    # nushell sources files only, read as it parses: load the script in a second nushell.
    let dir = mktemp -d
    let script = $dir | path join 'termancy.nu'
    ^$termancy cli completion nushell | save $script
    let spans = ['termancy'] ++ $words | to nuon
    let complete = 'do $env.config.completions.external.completer (' + $spans + ')'
    let print = (' | if $in == null { print "<files>" } else { each {|c| print' +
        ' $"($c.value)\t($c.description? | default "")" } | ignore }')
    ^$nu.current-exe --no-config-file -c $"source '($script)'; ($complete)($print)"
    rm -r $dir
}
