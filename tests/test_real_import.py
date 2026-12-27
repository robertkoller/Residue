import json

from residue.real_import import build_prompt, expand_pastes, import_history, redact


def test_redacts_keys_and_keeps_business_context():
    text = (
        "set ANTHROPIC_API_KEY=sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123 and "
        "stripe sk_live_ABCDEFGHIJKLMNOPQRSTU, mail me at someone@example.com. "
        "Pro is $5.99 and pools live in Durable Objects"
    )
    redacted, counts = redact(text, [])
    assert "sk-ant" not in redacted
    assert "sk_live" not in redacted
    assert "someone@example.com" not in redacted
    assert "Pro is $5.99 and pools live in Durable Objects" in redacted
    assert counts["email"] == 1


def test_keeps_placeholders_and_public_contact():
    redacted, counts = redact("VITE_KEY=pk_live_... write to support@taidepool.com", [])
    assert "pk_live_..." in redacted
    assert "support@taidepool.com" in redacted
    assert not counts


def test_replaces_personal_names_case_insensitively():
    redacted, counts = redact("/Users/RobertKoller/x and Robert said", ["robertkoller", "Robert"])
    assert redacted == "/Users/USER/x and USER said"
    assert counts["personal_name"] == 2


def test_expand_pastes_inlines_text_only():
    pasted = {"1": {"type": "text", "content": "func Open() {}"}, "2": {"type": "image"}}
    expanded = expand_pastes("fix [Pasted text #1 +3 lines] and [Pasted text #2]", pasted)
    assert expanded == "fix func Open() {} and [Pasted text #2]"


def test_import_filters_project_and_skips_commands(tmp_path):
    history = tmp_path / "history.jsonl"
    rows = [
        {"display": "add a cache", "pastedContents": {}, "timestamp": 1000, "project": "/p/A", "sessionId": "s"},
        {"display": "/commit", "pastedContents": {}, "timestamp": 2000, "project": "/p/A", "sessionId": "s"},
        {"display": "other project", "pastedContents": {}, "timestamp": 3000, "project": "/p/B", "sessionId": "s"},
    ]
    history.write_text("\n".join(json.dumps(row) for row in rows))
    summary = import_history("/p/A", "real_a", tmp_path / "out", [], history_path=history)
    assert summary["prompts"] == 1
    assert summary["skipped_commands"] == 1
    record = json.loads((tmp_path / "out" / "prompts.jsonl").read_text())
    assert record["prompt"] == "add a cache"


def test_expand_pastes_reads_hashed_pastes_from_the_cache(tmp_path):
    (tmp_path / "abc123.txt").write_text("panic: boom")
    pasted = {"1": {"type": "text", "contentHash": "abc123"}, "2": {"type": "text", "contentHash": "pruned"}}
    expanded = expand_pastes("getting [Pasted text #1 +1 lines] and [Pasted text #2 +9 lines]", pasted, tmp_path)
    assert expanded == "getting panic: boom and [Pasted text #2 +9 lines]"


def test_build_prompt_marks_paste_spans_after_redaction(tmp_path):
    (tmp_path / "h1.txt").write_text("USER robert ran it")
    pasted = {"1": {"type": "text", "contentHash": "h1"}, "2": {"type": "text", "content": "panic: boom"}}
    text, spans, counts = build_prompt("robert says [Pasted text #1] then [Pasted text #2]", pasted, ["robert"], tmp_path)
    assert text == "USER says USER USER ran it then panic: boom"
    assert [text[start:end] for start, end in spans] == ["USER USER ran it", "panic: boom"]
    assert counts["personal_name"] == 2


def test_old_single_span_logs_still_load():
    from residue.schemas import PromptRecord
    record = PromptRecord.model_validate({"id": "x", "project_id": "p", "timestamp": "t", "prompt": "a: bc", "paste_span": [3, 5]})
    assert record.paste_spans == [[3, 5]] and record.typed() == "a:"
