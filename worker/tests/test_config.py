from pathlib import Path
from ghostnotes_worker import config


def test_load_config(tmp_path: Path):
    p = tmp_path / "config.yaml"
    p.write_text(
        'vault_path: "/tmp/vault"\nmeetings_folder: "Meetings"\n'
        'my_name: "Alex"\nasr_model: "mlx-community/whisper-large-v3-turbo"\nknown_speakers: ["Omar"]\n'
    )
    cfg = config.load(p)
    assert cfg.meetings_dir == Path("/tmp/vault/Meetings")
    assert cfg.my_name == "Alex" and cfg.known_speakers == ["Omar"]


def test_language_optional(tmp_path: Path):
    base = 'vault_path: "/tmp/vault"\nmeetings_folder: "Meetings"\nasr_model: "m"\n'
    p = tmp_path / "config.yaml"
    p.write_text(base)
    assert config.load(p).language is None
    p.write_text(base + 'language: "hi"\n')
    assert config.load(p).language == "hi"


def test_summary_keys_default_on_with_qwen(tmp_path: Path):
    base = 'vault_path: "/tmp/vault"\nmeetings_folder: "Meetings"\nasr_model: "m"\n'
    p = tmp_path / "config.yaml"
    p.write_text(base)
    cfg = config.load(p)
    assert cfg.summary is True and cfg.summary_model == "mlx-community/Qwen3-4B-Instruct-2507-4bit"
    p.write_text(base + 'summary: false\nsummary_model: "other/model"\n')
    cfg = config.load(p)
    assert cfg.summary is False and cfg.summary_model == "other/model"


def test_people_folder_defaults_to_people(tmp_path: Path):
    base = 'vault_path: "/tmp/vault"\nmeetings_folder: "Meetings"\nasr_model: "m"\n'
    p = tmp_path / "config.yaml"
    p.write_text(base)
    assert config.load(p).people_folder == "People"
    p.write_text(base + 'people_folder: "people"\n')
    assert config.load(p).people_folder == "people"


def test_asr_model_has_a_default(tmp_path: Path):
    p = tmp_path / "config.yaml"
    p.write_text('vault_path: "/tmp/vault"\nmeetings_folder: "Meetings"\n')
    assert config.load(p).asr_model == config.DEFAULT_ASR_MODEL
