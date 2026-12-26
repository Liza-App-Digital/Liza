"""Проверка содержимого и перенос отношений для копии истории Liza."""

import re
from collections.abc import Mapping
from typing import Final
from urllib.parse import quote, unquote

from synapse.api.errors import Codes, SynapseError
from synapse.types import JsonDict

IMPORT_FIELD: Final = "ru.liza.history_import"
IMPORT_SERVICE: Final = "liza-history-import"
SUPPORTED_TYPES: Final = frozenset({"m.room.message", "m.reaction", "m.sticker"})
MEDIA_SLOTS: Final = frozenset(
    {
        "url",
        "info.thumbnail_url",
        "m.new_content.url",
        "m.new_content.info.thumbnail_url",
    }
)
ATTACHMENTS: Final = frozenset({"m.image", "m.video", "m.audio", "m.file"})
MESSAGE_TYPES: Final = ATTACHMENTS | {"m.text", "m.notice", "m.emote", "m.location"}
_RELATION_TYPES: Final = frozenset({"m.replace", "m.annotation", "m.thread"})
_MATRIX_LINK = re.compile(
    r"""(\bhref\s*=\s*["'])https://matrix\.to/#/([^/"'?]+)/([^/"'?]+)(?:\?[^"']*)?(?=["'])""",
    re.IGNORECASE,
)
_INFO_KEYS: Final = frozenset(
    {"size", "w", "h", "duration", "mimetype", "blurhash", "xyz.amorgan.blurhash"}
)
VOICE_FIELD: Final = "org.matrix.msc3245.voice"
AUDIO_FIELD: Final = "org.matrix.msc1767.audio"
_MAX_WAVEFORM_SAMPLES: Final = 1024
_MAX_WAVEFORM_VALUE: Final = 1024
MEGOLM: Final = "m.megolm.v1.aes-sha2"
_MEGOLM_KEYS: Final = frozenset(
    {"algorithm", "ciphertext", "device_id", "sender_key", "session_id"}
)
_BASE64 = re.compile(r"[a-zA-Z0-9+/]+={0,2}")
_KEY_BASE64 = re.compile(r"[a-zA-Z0-9+/]{43}")


def invalid_content() -> SynapseError:
    return SynapseError(400, "Invalid import event content", Codes.INVALID_PARAM)


def _mapping(value: object) -> Mapping:
    if not isinstance(value, Mapping):
        raise invalid_content()
    return value


def _message(content: Mapping, *, sticker: bool = False) -> JsonDict:
    body = content.get("body")
    if not isinstance(body, str):
        raise invalid_content()
    result: JsonDict = {"body": body}
    if not sticker:
        msgtype = content.get("msgtype")
        if not isinstance(msgtype, str) or msgtype not in MESSAGE_TYPES:
            raise invalid_content()
        result["msgtype"] = msgtype
    formatted = content.get("formatted_body")
    if (
        content.get("format") == "org.matrix.custom.html"
        and isinstance(formatted, str)
        # Встроенные HTML-медиа не проходят через загрузку вложений.
        and not re.search(
            r"<\s*(?:img|audio|video|source|object|embed|iframe)(?=[\s/>])",
            formatted,
            re.IGNORECASE,
        )
    ):
        result.update(format="org.matrix.custom.html", formatted_body=formatted)
    for key in ("filename", "geo_uri"):
        if isinstance(content.get(key), str):
            result[key] = content[key]
    if "info" in content:
        info = _mapping(content["info"])
        result["info"] = {
            key: value
            for key, value in info.items()
            if key in _INFO_KEYS
            and isinstance(value, (int, str))
            and not isinstance(value, bool)
        }
        if "thumbnail_info" in info:
            result["info"]["thumbnail_info"] = {
                key: value
                for key, value in _mapping(info["thumbnail_info"]).items()
                if key in _INFO_KEYS
                and isinstance(value, (int, str))
                and not isinstance(value, bool)
            }
    if not sticker and result.get("msgtype") == "m.audio":
        if isinstance(content.get(VOICE_FIELD), Mapping):
            result[VOICE_FIELD] = {}
        raw_audio = content.get(AUDIO_FIELD)
        if isinstance(raw_audio, Mapping):
            audio: JsonDict = {}
            duration = raw_audio.get("duration")
            if (
                isinstance(duration, int)
                and not isinstance(duration, bool)
                and duration >= 0
            ):
                audio["duration"] = duration
            raw_waveform = raw_audio.get("waveform")
            if (
                isinstance(raw_waveform, list)
                and 0 < len(raw_waveform) <= _MAX_WAVEFORM_SAMPLES
                and all(
                    isinstance(sample, int)
                    and not isinstance(sample, bool)
                    and sample >= 0
                    for sample in raw_waveform
                )
            ):
                audio["waveform"] = [
                    min(sample, _MAX_WAVEFORM_VALUE) for sample in raw_waveform
                ]
            if audio:
                result[AUDIO_FIELD] = audio
    return result


def _relation(content: Mapping) -> JsonDict | None:
    if "m.relates_to" not in content:
        return None
    original = _mapping(content["m.relates_to"])
    relation: JsonDict = {}
    if "event_id" in original or "rel_type" in original:
        rel_type = original.get("rel_type")
        if not isinstance(rel_type, str) or rel_type not in _RELATION_TYPES:
            raise invalid_content()
        relation.update(rel_type=rel_type, event_id=_event_id(original.get("event_id")))
        if rel_type == "m.annotation":
            key = original.get("key")
            if not isinstance(key, str):
                raise invalid_content()
            relation["key"] = key
        if original.get("is_falling_back") is True:
            relation["is_falling_back"] = True
    if "m.in_reply_to" in original:
        relation["m.in_reply_to"] = {
            "event_id": _event_id(_mapping(original["m.in_reply_to"]).get("event_id"))
        }
    if not relation:
        raise invalid_content()
    return relation


def _event_id(value: object) -> str:
    if not isinstance(value, str) or not value.startswith("$"):
        raise invalid_content()
    return value


def _targets(relation: JsonDict | None) -> list[JsonDict]:
    if not relation:
        return []
    entries = [relation] if "event_id" in relation else []
    if "m.in_reply_to" in relation:
        entries.append(relation["m.in_reply_to"])
    return entries


def relation_event_ids(content: Mapping) -> set[str]:
    entries = _targets(_relation(content))
    if "m.new_content" in content:
        entries.extend(_targets(_relation(_mapping(content["m.new_content"]))))
    return {entry["event_id"] for entry in entries}


def validate_encrypted_import(
    content: Mapping, device_id: str | None, event_type: str, fallback_reply: bool
) -> set[str]:
    if (
        set(content).difference(_MEGOLM_KEYS) - {"m.relates_to"}
        or content.get("algorithm") != MEGOLM
        or device_id is None
        or content.get("device_id") != device_id
    ):
        raise invalid_content()
    for field in ("sender_key", "session_id"):
        key = content.get(field)
        if not isinstance(key, str) or not _KEY_BASE64.fullmatch(key):
            raise invalid_content()
    ciphertext = content.get("ciphertext")
    if not isinstance(ciphertext, str) or not _BASE64.fullmatch(ciphertext):
        raise invalid_content()

    relation = _relation(content)
    if relation is not None and (
        relation != content["m.relates_to"]
        or fallback_reply
        or event_type == "m.reaction"
        or relation.get("rel_type") == "m.annotation"
    ):
        raise invalid_content()
    return {entry["event_id"] for entry in _targets(relation)}


def build_import_content(
    event_type: str,
    original: Mapping,
    mapped_ids: Mapping[str, str],
    source_room: str,
    target_room: str,
    media: Mapping[str, str],
    fallback_reply: bool,
) -> tuple[JsonDict, bool]:
    relation = _relation(original)
    nested = (
        _mapping(original["m.new_content"]) if "m.new_content" in original else None
    )
    nested_relation = _relation(nested) if nested is not None else None
    targets = _targets(relation) + _targets(nested_relation)
    if fallback_reply or any(entry["event_id"] not in mapped_ids for entry in targets):
        if (
            event_type != "m.room.message"
            or not relation
            or relation.get("rel_type") not in (None, "m.thread")
        ):
            raise invalid_content()
        body = _message(original)["body"]
        # В Matrix перед текстом ответа может стоять цитата недоступного сообщения.
        if body.startswith("> "):
            _, separator, reply = body.partition("\n\n")
            if separator:
                body = reply
        return {"msgtype": "m.text", "body": body}, True

    if event_type == "m.reaction":
        if (
            not relation
            or relation.get("rel_type") != "m.annotation"
            or nested is not None
            or media
        ):
            raise invalid_content()
        result: JsonDict = {}
    else:
        if relation and relation.get("rel_type") == "m.annotation":
            raise invalid_content()
        result = _message(original, sticker=event_type == "m.sticker")
    if nested is not None:
        if not relation or relation.get("rel_type") != "m.replace":
            raise invalid_content()
        result["m.new_content"] = _message(nested)
        if nested_relation:
            result["m.new_content"]["m.relates_to"] = nested_relation
    elif relation and relation.get("rel_type") == "m.replace":
        raise invalid_content()

    referenced = {part["event_id"] for part in targets}
    for part in targets:
        part["event_id"] = mapped_ids[part["event_id"]]
    if relation:
        result["m.relates_to"] = relation

    for message_key in ("", "m.new_content"):
        message = result if not message_key else result.get(message_key)
        if message is None or event_type == "m.reaction":
            continue
        prefix = message_key + "." if message_key else ""
        url = media.get(prefix + "url")
        thumbnail = media.get(prefix + "info.thumbnail_url")
        wants_media = message.get("msgtype") in ATTACHMENTS or event_type == "m.sticker"
        outer_edit = not message_key and nested is not None
        if wants_media and not url and not outer_edit:
            raise invalid_content()
        if url:
            if not wants_media:
                raise invalid_content()
            message["url"] = url
        if thumbnail:
            if not url:
                raise invalid_content()
            message.setdefault("info", {})["thumbnail_url"] = thumbnail
        if "formatted_body" in message:

            def rewrite(match: re.Match[str]) -> str:
                room, event_id = map(unquote, match.group(2, 3))
                if room != source_room or event_id not in referenced:
                    return match[0]
                return (
                    f"{match[1]}https://matrix.to/#/{quote(target_room, safe='')}"
                    f"/{quote(mapped_ids[event_id], safe='')}"
                )

            message["formatted_body"] = _MATRIX_LINK.sub(
                rewrite, message["formatted_body"]
            )
    return result, False
