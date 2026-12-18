"""Лимит загрузки должен читаться и на процессах без media repo.

Регрессия инцидента 03.12.2026: main Synapse в проде живёт с
`enable_media_repo=false` (медиа — на воркерах), но именно он отдаёт API
импорта истории. `handlers/liza_history_import.py` берёт
`hs.config.media.max_upload_size`, а `ContentRepositoryConfig.read_config`
до этой правки выходил раньше, чем присваивал атрибут, — при включении
app_service процесс падал в `AttributeError` и уходил в CrashLoopBackOff.
"""

from synapse.config.repository import ContentRepositoryConfig


def _read(config: dict) -> ContentRepositoryConfig:
    # read_config — единственный нужный метод; полный HomeServerConfig тянет
    # десятки разделов и к инциденту отношения не имеет.
    cfg = ContentRepositoryConfig.__new__(ContentRepositoryConfig)
    cfg.read_config(config)
    return cfg


def test_upload_limit_set_without_media_repo() -> None:
    cfg = _read({"enable_media_repo": False, "max_upload_size": "1G"})

    assert cfg.can_load_media_repo is False
    assert cfg.max_upload_size == 1024**3


def test_upload_limit_default_without_media_repo() -> None:
    cfg = _read({"enable_media_repo": False})

    assert cfg.max_upload_size == 50 * 1024 * 1024


def test_media_repo_process_still_reads_limit() -> None:
    cfg = _read({"enable_media_repo": True, "max_upload_size": "1G"})

    assert cfg.can_load_media_repo is True
    assert cfg.max_upload_size == 1024**3
