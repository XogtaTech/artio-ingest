"""The chooser prompt reaches a script, so it must never be code."""
from artio_ingest_api import nativepick as n


def test_a_quote_cannot_close_the_applescript_string():
    # The payload ends the string and appends a shell call. Escaped, the whole
    # thing stays one literal: every quote inside is backslashed, so the only
    # unescaped quotes are the two the literal opens and closes with.
    literal = n._applescript_literal('x" & (do shell script "id") & "')
    assert literal.startswith('"') and literal.endswith('"')
    assert '\\"' in literal
    inner = literal[1:-1]
    assert '"' not in inner.replace('\\"', "")


def test_a_backslash_cannot_escape_the_closing_quote():
    literal = n._applescript_literal('trailing\\')
    assert literal == '"trailing\\\\"'


def test_control_characters_and_length_are_bounded():
    cleaned = n._clean_prompt("one\ntwo\r\x00three" + "z" * 500)
    assert "\n" not in cleaned and "\r" not in cleaned and "\x00" not in cleaned
    assert len(cleaned) <= n._PROMPT_MAX


def test_an_empty_prompt_still_gives_the_dialog_a_title():
    assert n._clean_prompt("") == "Choose"
    assert n._clean_prompt("\x00\x01") == "Choose"
