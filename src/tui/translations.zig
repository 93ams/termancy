//! `tui.Messages` in other languages, for `RunOptions.languages` or `useMessages`. Only the
//! tables a program names are compiled in.

const std = @import("std");
const Messages = @import("Messages.zig");

/// German.
pub const german: Messages = .{
    .number = "Nummer",
    .numbers = "Nummern",
    .up_to = "bis zu {0}",
    .enter_for = "Eingabe für {0}",
    .enter_for_none = "Eingabe für keine",
    .choose_again = "Die Nummern von Einträgen der Liste eingeben.",
    .yes_words = "j|ja|y|yes",
    .no_words = "n|nein|no",
    .default_yes = "J/n",
    .default_no = "j/N",
    .answer_yes_no = "Mit ja oder nein antworten.",
    .text_how = "Den Text eingeben; zweimal eine leere Zeile oder Strg-D beendet ihn.",
    .text_kept = "Ohne Eingabe bleibt er:",
    .confirm_prompt = "Sind Sie sicher?",
    .yes = "Ja",
    .no = "Nein",
    .answered_yes = "ja",
    .answered_no = "nein",
    .chosen_count = "{0} gewählt",
    .chosen_of = "{0}/{1} gewählt",
    .filter_placeholder = "Filtern...",
    .filter_label = "Filter",
    .no_match = "Kein Treffer.",
    .loading = "Lädt...",
    .text_label = "Text",
    .path_label = "Pfad",
    .path_again = "Den Pfad von etwas Wählbarem eingeben.",
    .empty_directory = "(leer)",
    .palette_placeholder = "Befehl eingeben...",
    .done = "fertig",
    .eta = "noch",
    .pager_out_of_memory = "Kein Speicher mehr",
    .pager_not_a_pattern = "Kein regulärer Ausdruck: der Text wird gesucht",
    .pager_not_found = "Nicht gefunden",
    .search_replace_all = "{0} Treffer ersetzen? (y/n)",
    .required = "Dieses Feld ist Pflicht",
    .too_few = "Mehr wählen",
    .required_label = "{0} (Pflicht)",
    .none = "keine",
    .invalid_answer = "Keine gültige Antwort",
    .month_names = "Januar|Februar|März|April|Mai|Juni|Juli|August|September|Oktober|" ++
        "November|Dezember",
    .weekday_names = "Mo|Di|Mi|Do|Fr|Sa|So",
    .date_label = "Datum",
    .date_again = "Ein Datum als JJJJ-MM-TT eingeben.",
    .date_between = "Ein Datum von {0} bis {1} wählen.",
    .color_label = "Farbe",
    .color_again = "Eine Farbe als #rrggbb, als Zahl von 0 bis 255 oder mit Namen eingeben.",
    .color_modes = "16 Farben|256 Farben|RGB",
    .no_differences = "Keine Unterschiede.",
    .image_label = "Bild: {0}",
    .not_a_number = "Keine Zahl",
    .not_a_choice = "Keine der Möglichkeiten",
    .edit_column = "Eine Spalte ändern:",
    .lines_of = "{0} von {1} Zeilen",
    .following = "folgt",
    .chat_roles = "Sie|Assistent|System",
    .chat_placeholder = "Nachricht schreiben...",
    .terminal_exited = "[beendet mit Status {0}]",
    .form_keys = "Tab weiter • Umschalt+Tab zurück • ←/→ wählen • Eingabe absenden • " ++
        "Esc abbrechen",
    .form_keys_select = "↑/↓ bewegen • / filtern • Eingabe weiter • Esc abbrechen",
    .form_keys_multi_select = "↑/↓ bewegen • Leertaste umschalten • Eingabe weiter • " ++
        "Esc abbrechen",
    .form_keys_text = "Alt+Eingabe neue Zeile • Eingabe weiter • Esc abbrechen",
    .form_keys_confirm = "←/→ ja oder nein • Eingabe weiter • Esc abbrechen",
    .form_keys_file = "↑/↓ bewegen • Eingabe öffnen • ← zurück • Esc abbrechen",
};

/// Every table here, by language, for `RunOptions.languages`.
pub const all = [_]Messages.Language{
    .{ "de", &german },
};

test "every translated template uses only arguments the English one has" {
    @setEvalBranchQuota(100_000);
    inline for (all) |entry| {
        inline for (@typeInfo(Messages).@"struct".field_names) |name| {
            const english = @field(Messages.english, name);
            const translated = @field(entry[1].*, name);
            for (0..4) |n| {
                const tag: [3]u8 = .{ '{', '0' + @as(u8, @intCast(n)), '}' };
                const used = std.mem.indexOf(u8, translated, &tag) != null;
                const allowed = std.mem.indexOf(u8, english, &tag) != null;
                if (used and !allowed) {
                    std.debug.print("{s}.{s} uses {s}\n", .{ entry[0], name, &tag });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "every table translates every sentence" {
    @setEvalBranchQuota(100_000);
    inline for (all) |entry| {
        inline for (@typeInfo(Messages).@"struct".field_names) |name| {
            // The same word in both languages.
            const skip = comptime std.mem.eql(u8, name, "filter_label") or
                std.mem.eql(u8, name, "text_label");
            const english = @field(Messages.english, name);
            if (!skip and std.mem.eql(u8, english, @field(entry[1].*, name))) {
                std.debug.print("{s}.{s} is English\n", .{ entry[0], name });
                return error.TestUnexpectedResult;
            }
        }
    }
}
